import AVFoundation
import Combine
import CoreAudio
import CryptoKit
import Accelerate

enum MixerAudibility {
    static func allows(_ component: String, muted: Set<String>, soloed: Set<String>) -> Bool {
        !muted.contains(component) && (soloed.isEmpty || soloed.contains(component))
    }
}

@MainActor final class AuditionMeterDisplay: ObservableObject {
    @Published private(set) var peaks = [0.0, 0.0]
    @Published private(set) var heldPeaks = [0.0, 0.0]
    @Published private(set) var clips = [false, false]
    private var holdUntil = [0.0, 0.0]
    private var lastTime: Double?
    func update(peaks input: [Double], clips: [Bool], at now: Double) {
        let dt = max(0, now - (lastTime ?? now)); lastTime = now
        var next = peaks, held = heldPeaks
        for c in 0..<2 {
            let incoming = input.indices.contains(c) ? input[c] : 0
            next[c] = max(incoming, peaks[c] * pow(10, -18 * dt / 20))
            if next[c] < 0.001 { next[c] = 0 }
            if incoming >= held[c] && incoming > 0 { held[c] = incoming; holdUntil[c] = now + 1 }
            else if now > holdUntil[c] { held[c] = max(incoming, held[c] * pow(10, -12 * dt / 20)) }
            if held[c] < 0.001 { held[c] = 0 }
        }
        if next != peaks { peaks = next }
        if held != heldPeaks { heldPeaks = held }
        if self.clips != clips { self.clips = clips }
    }
    func clearLevels() { peaks = [0, 0]; heldPeaks = [0, 0]; lastTime = nil }
    func clearClips() { clips = [false, false] }
}

// Audio callbacks capture maxima between display ticks, independent of UI cadence.
final class AuditionMeterStore: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [String: [Double]] = [:]
    private var clipped = false
    private var channelClips = [false, false]
    func record(_ buffer: AVAudioPCMBuffer, id: String) {
        guard let channels = buffer.floatChannelData else { return }
        var peaks = [Double](repeating: 0, count: Int(buffer.format.channelCount))
        for channel in peaks.indices {
            var peak: Float = 0
            if buffer.frameLength > 0 { vDSP_maxmgv(channels[channel], 1, &peak, vDSP_Length(buffer.frameLength)) }
            peaks[channel] = Double(peak)
        }
        lock.lock()
        let prior = levels[id] ?? []
        levels[id] = peaks.enumerated().map { max($0.element, prior.indices.contains($0.offset) ? prior[$0.offset] : 0) }
        if id == "master" {
            for channel in 0..<min(2, peaks.count) where peaks[channel] >= 1 { channelClips[channel] = true }
            clipped = channelClips.contains(true)
        }
        lock.unlock()
    }
    func takeLevels() -> [String: [Double]] {
        lock.lock(); defer { lock.unlock() }; let result = levels; levels.removeAll(keepingCapacity: true); return result
    }
    func clips() -> [Bool] { lock.lock(); defer { lock.unlock() }; return channelClips }
    func snapshot() -> ([String: [Double]], Bool) {
        lock.lock(); defer { lock.unlock() }; return (levels, clipped)
    }
    func reset(clearClip: Bool = false) {
        lock.lock(); levels.removeAll(); if clearClip { clipped = false; channelClips = [false, false] }; lock.unlock()
    }
}

struct MacAuditionManifest: Decodable {
    struct Track: Decodable {
        let id: String; let kind: String; let part: String; let label: String
        let file: String; let sha256: String; let offsetSeconds: Double
    }
    let version: Int
    let phoneEligible: Bool
    let tracks: [Track]
}

@MainActor final class MacAuditionMixer: ObservableObject {
    @Published var enabled = false { didSet { preferences.set(enabled, forKey: "audition.speakersEnabled") } }
    @Published var mutedComponents: Set<String> = []
    @Published var soloedComponents: Set<String> = []
    func toggleMute(_ id: String) {
        if !mutedComponents.insert(id).inserted { mutedComponents.remove(id) }
        preferences.set(Array(mutedComponents), forKey: "audition.mutedComponents"); updateLevels()
    }
    func toggleSolo(_ id: String) {
        if !soloedComponents.insert(id).inserted { soloedComponents.remove(id) }
        preferences.set(Array(soloedComponents), forKey: "audition.soloedComponents"); updateLevels()
    }
    @Published var layered = true
    @Published var stringsEnabled = true
    @Published var cantamusLevel = 1.0 { didSet { preferences.set(cantamusLevel, forKey: "audition.cantamusLevel") } }
    @Published var vocalsEnabled = true
    @Published var metronomeEnabled = false
    @Published var concreteEnabled = true { didSet { preferences.set(concreteEnabled, forKey: "audition.concreteEnabled") } }
    @Published var primersEnabled = true
    @Published var dryPrimers = true
    @Published var shadowEnabled = true
    @Published var lightEnabled = true
    @Published var mutedVocalParts: Set<String> = []
    @Published var channelLevels: [String: Double] = [:] { didSet { preferences.set(channelLevels, forKey: "audition.channelLevels") } }
    @Published var referenceEnabled = true
    @Published var metronomeLevel: Double = 0.35 { didSet { preferences.set(metronomeLevel, forKey: "audition.metronomeLevel") } }
    @Published var seatPanning = true
    @Published var volume: Double = 0.5 { didSet { preferences.set(volume, forKey: "audition.masterLevel") } }
    @Published private(set) var ready = false
    @Published private(set) var status = "Mac audition audio is off."
    @Published private(set) var panSummary = ""
    private var tracks: [MacAuditionManifest.Track] = []
    private struct Voice { let node: AVAudioPlayerNode; let file: AVAudioFile }
    private var players: [String: Voice] = [:]
    private let engine = AVAudioEngine()
    private let meterStore = AuditionMeterStore()
    private var meterTimer: Timer?
    let meterDisplay = AuditionMeterDisplay()
    private var measuredLevels: [String: [Double]] = [:]
    func resetClip() { meterStore.reset(clearClip: true); meterDisplay.clearClips() }

    private var loading = false

    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        mutedComponents = Set(preferences.stringArray(forKey: "audition.mutedComponents") ?? [])
        soloedComponents = Set(preferences.stringArray(forKey: "audition.soloedComponents") ?? [])
        if preferences.object(forKey: "audition.cantamusLevel") != nil { cantamusLevel = preferences.double(forKey: "audition.cantamusLevel") }
        if preferences.object(forKey: "audition.concreteEnabled") != nil {
            concreteEnabled = preferences.bool(forKey: "audition.concreteEnabled")
        }
        enabled = preferences.bool(forKey: "audition.speakersEnabled")
        func level(_ value: Double, fallback: Double) -> Double {
            value.isFinite ? min(1, max(0, value)) : fallback
        }
        if let saved = preferences.dictionary(forKey: "audition.channelLevels") as? [String: Double] {
            channelLevels = saved.mapValues { level($0, fallback: 1) }
        }
        if preferences.object(forKey: "audition.masterLevel") != nil {
            volume = level(preferences.double(forKey: "audition.masterLevel"), fallback: 0.5)
        }
        if preferences.object(forKey: "audition.metronomeLevel") != nil {
            metronomeLevel = level(preferences.double(forKey: "audition.metronomeLevel"), fallback: 0.35)
        }
    }

    var hasPrimerStem: Bool { tracks.contains { $0.kind == "primers" } }
    var hasConcreteStem: Bool { tracks.contains { $0.kind == "concrete" } }
    static let vocalParts = ["soprano_shadow", "alto_shadow", "baritone_shadow", "soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"]

    func gain(kind: String, part: String) -> Double {
        let component = kind == "vocal" ? "cantamus" : kind == "concrete" ? "electronics" : kind
        guard MixerAudibility.allows(component, muted: mutedComponents, soloed: soloedComponents) else { return 0 }
        let id = kind == "vocal" ? part : kind
        let raw = channelLevels[id] ?? (id == "reference" && layered ? 0 : 1)
        let level = raw.isFinite ? min(1, max(0, raw)) : 0
        return baseGain(kind: kind, part: part) * level
    }

    private func baseGain(kind: String, part: String) -> Double {
        switch kind {
        case "reference": return !referenceEnabled ? 0 : 1
        case "metronome": return metronomeEnabled ? metronomeLevel : 0
        case "primers": return layered && primersEnabled ? 1 : 0
        case "strings": return layered && stringsEnabled ? 1 : 0
        case "concrete": return layered && concreteEnabled ? 1 : 0
        case "vocal":
            let groupEnabled = part.hasSuffix("_shadow") ? shadowEnabled : lightEnabled
            return layered && vocalsEnabled && groupEnabled && !mutedVocalParts.contains(part) ? cantamusLevel : 0
        default: return 0
        }
    }

    static func pan(for part: String, seats: [PremiereSeat]) -> Float {
        // Audience perspective overrides seat-column order for musical sound.
        if part.hasPrefix("soprano_") { return -1 }
        if part.hasPrefix("alto_") { return 1 }
        if part.hasPrefix("tenor_") || part.hasPrefix("bass_") || part.hasPrefix("baritone_") { return 0 }
        let columns = seats.filter { $0.part == part && (1...15).contains($0.column) }.map { Double($0.column) }
        guard !columns.isEmpty else { return 0 }
        return Float(min(1, max(-1, (columns.reduce(0, +) / Double(columns.count) - 8) / 7)))
    }

    /// Explicitly select built-in output per player, without changing system output.
    private func builtInSpeakerUID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { throw CocoaError(.featureUnsupported) }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { throw CocoaError(.featureUnsupported) }
        for device in devices {
            var transport: UInt32 = 0, transportSize = UInt32(MemoryLayout<UInt32>.size)
            var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &transportSize, &transport) == noErr, transport == kAudioDeviceTransportTypeBuiltIn else { continue }
            property.mSelector = kAudioDevicePropertyStreams; property.mScope = kAudioDevicePropertyScopeOutput
            var outputSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &outputSize) == noErr, outputSize > 0 else { continue }
            property.mSelector = kAudioDevicePropertyDeviceUID; property.mScope = kAudioObjectPropertyScopeGlobal
            var uid: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(device, &property, 0, nil, &uidSize, &uid) == noErr,
               let value = uid?.takeUnretainedValue() { _ = value; return device }
        }
        throw NSError(domain: "MacAudition", code: 1, userInfo: [NSLocalizedDescriptionKey: "No built-in Mac speaker output found."])
    }

    func load() async {
        guard !ready, !loading else { return }
        loading = true
        defer { loading = false }
        status = "Checking local audition audio…"
        do {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FlashlightsMacAudition")
            let manifest = try JSONDecoder().decode(MacAuditionManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
            let required = Set(Self.vocalParts + ["reference", "strings", "metronome"])
            let ids = Set(manifest.tracks.map(\.id))
            guard manifest.version == 1, !manifest.phoneEligible,
                  required.isSubset(of: ids), ids.count == manifest.tracks.count,
                  ids.isSubset(of: required.union(["concrete", "primers", "primers_normal"])),
                  manifest.tracks.allSatisfy({ $0.kind == (Self.vocalParts.contains($0.id) ? "vocal" : ($0.id == "primers_normal" ? "primers" : $0.id)) })
            else { throw CocoaError(.fileReadCorruptFile) }
            let uid = try builtInSpeakerUID()
            guard let unit = engine.outputNode.audioUnit else { throw CocoaError(.featureUnsupported) }
            var outputDevice = uid
            guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputDevice, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { throw CocoaError(.featureUnsupported) }
            var prepared: [String: Voice] = [:]
            for track in manifest.tracks {
                guard track.file == URL(fileURLWithPath: track.file).lastPathComponent,
                      track.offsetSeconds.isFinite, track.offsetSeconds >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                let url = directory.appendingPathComponent(track.file)
                let expected = track.sha256
                let valid = try await Task.detached(priority: .userInitiated) {
                    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expected
                }.value
                guard valid else { throw CocoaError(.fileReadCorruptFile) }
                let file = try AVAudioFile(forReading: url)
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
                node.volume = 0
                let meters = meterStore, id = track.id
                node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in meters.record(buffer, id: id) }
                prepared[track.id] = Voice(node: node, file: file)
            }
            let meters = meterStore
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in meters.record(buffer, id: "master") }
            engine.prepare()
            try engine.start()
            meterTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let levels = self.meterStore.takeLevels()
                    self.measuredLevels = levels
                    self.meterDisplay.update(peaks: levels["master"] ?? [0, 0], clips: self.meterStore.clips(), at: ProcessInfo.processInfo.systemUptime)
                }
            }
            if let meterTimer { RunLoop.main.add(meterTimer, forMode: .common) }
            tracks = manifest.tracks; players = prepared; ready = true
            status = "\(tracks.count) local tracks ready · built-in Mac speakers · phone audio unchanged"
        } catch {
            stop(); ready = false; enabled = false
            status = "Audition unavailable: \(error.localizedDescription)"
        }
    }

    @discardableResult func start(at seconds: Double, delay: Double = 0.08) -> Double {
        stop()
        guard enabled, ready, seconds.isFinite, seconds >= 0 else { return 0 }
        updateLevels()
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        for track in tracks {
            guard let voice = players[track.id] else { continue }
            let rate = voice.file.processingFormat.sampleRate
            let duration = Double(voice.file.length) / rate
            let selected = layered || track.kind == "metronome" || track.kind == "reference"
            guard selected, seconds < track.offsetSeconds + duration else { continue }
            let frame = AVAudioFramePosition(max(0, seconds - track.offsetSeconds) * rate)
            let remaining = voice.file.length - frame
            guard remaining > 0 else { continue }
            voice.node.scheduleSegment(voice.file, startingFrame: frame, frameCount: AVAudioFrameCount(remaining), at: nil)
            let future = max(0, track.offsetSeconds - seconds)
            let hostTime = AVAudioTime.hostTime(forSeconds: deadline + future)
            voice.node.play(at: AVAudioTime(hostTime: hostTime))
        }
        status = layered ? "STEM AUDITION · Independent local monitor channels" : "FULL REFERENCE · September 9 fixed mix, including embedded vocals / strings / historical primers"
        return delay
    }

    /// Muting or changing level never restarts a file or disturbs the playhead.
    func updateLevels() {
        let roster = PremiereRosterStore()
        let seats = (roster.approved ?? roster.draft).seats
        panSummary = "Audience perspective: sopranos left · men center · altos right. Local vocal stems only; physical phone placement requires approved assignments."
        engine.mainMixerNode.outputVolume = Float(min(1, max(0, volume)))
        for track in tracks {
            guard let voice = players[track.id] else { continue }
            let bankSelected = track.kind != "primers" || (dryPrimers ? track.id == "primers" : track.id == "primers_normal")
            voice.node.volume = bankSelected ? Float(gain(kind: track.kind, part: track.part)) : 0
            voice.node.pan = track.kind == "vocal" && seatPanning ? Self.pan(for: track.part, seats: seats) : 0
        }
    }

    func stop() {
        for voice in players.values { voice.node.stop() }
        meterStore.reset(); measuredLevels = [:]; meterDisplay.clearLevels()
    }

    /// Local channel activity only. Master meter measures the actual shared bus.
    func signalLevel(for id: String) -> Double {
        guard enabled, let voice = players[id], voice.node.isPlaying else { return 0 }
        return min(1, (measuredLevels[id]?.max() ?? 0) * Double(voice.node.volume) * volume)
    }

    func describeSelection() {
        guard ready else { return }
        status = !enabled ? "MacBook speakers disabled · phone audio unchanged" : layered
            ? "STEM AUDITION selected · Independent Cantamus, Demon Core, Primers, Liquid Strings and metronome"
            : "FULL REFERENCE selected · September 9 fixed mix with embedded vocals / strings / historical primers"
    }
}
