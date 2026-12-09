import AVFoundation
import Combine
import CoreAudio
import CryptoKit
import Accelerate
import OSLog

/// The timer invokes its private selector synchronously on the main run loop.
/// Its target outlives a weak owner only until the next firing.
final class MainRunLoopTimerTarget: NSObject {
    private let action: (Timer) -> Void

    private init(action: @escaping (Timer) -> Void) {
        self.action = action
    }

    @MainActor static func repeating<Owner: AnyObject>(
        every interval: TimeInterval, owner: Owner, action: @escaping @MainActor (Owner) -> Void
    ) -> Timer {
        let target = MainRunLoopTimerTarget { [weak owner] timer in
            guard let owner else { timer.invalidate(); return }
            action(owner)
        }
        let timer = Timer(timeInterval: interval, target: target, selector: #selector(fire(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    @objc private func fire(_ timer: Timer) {
        precondition(Thread.isMainThread, "A main run-loop timer must fire on the main thread")
        action(timer)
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

enum ConcertMacMix {
    static let filename = "concert-performance-mix"
    static let sha256 = "8258a1d49ba46da4261588d281f082f2f4d840840e239806dfb7e1482293cc98"
    static let sampleRate = 48_000.0
    static let fileLength: AVAudioFramePosition = 21_653_229
    // BWF cue delta at score m1, m2 and m30, relative to the unchanged V36 carrier.
    static let transportZeroFrame: AVAudioFramePosition = 444_695
    static func sourceFrame(seconds: Double, offset: Double, initialFrame: AVAudioFramePosition, rate: Double, length: AVAudioFramePosition) -> AVAudioFramePosition? {
        let advance = max(0, seconds - offset) * rate
        guard advance.isFinite, initialFrame >= 0, initialFrame < length, advance < Double(length - initialFrame) else { return nil }
        return initialFrame + AVAudioFramePosition(advance.rounded(.down))
    }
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
    @Published var layered = false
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
    private struct Voice { let node: AVAudioPlayerNode; let file: AVAudioFile; let initialFrame: AVAudioFramePosition }
    private var players: [String: Voice] = [:]
    private let engine = AVAudioEngine()
    private let concertEQ = ConcertOutputEQ()
    @Published private(set) var concertEQSettings = ConcertEQSettings()
    private static let concertEQPreference = "audition.concertEQ.fourBand.v1"

    func setConcertEQ(_ settings: ConcertEQSettings, persist: Bool = true) {
        concertEQSettings = settings.sanitized
        concertEQ.apply(concertEQSettings)
        if persist { saveConcertEQ() }
    }

    func saveConcertEQ() {
        if let data = try? JSONEncoder().encode(concertEQSettings) {
            preferences.set(data, forKey: Self.concertEQPreference)
        }
    }

    func concertEQResponse(at frequencies: [Double]) -> [Double]? {
        guard concertEQSettings.enabled, !concertEQSettings.isFlat else {
            return Array(repeating: 0, count: frequencies.count)
        }
        return concertEQ.response(at: frequencies)
    }

    private let meterStore = AuditionMeterStore()
    private var meterTimer: Timer?
    let meterDisplay = AuditionMeterDisplay()
    private var meterActive = false
    private var measuredLevels: [String: [Double]] = [:]
    func resetClip() { meterStore.reset(clearClip: true); meterDisplay.clearClips() }

    private var loading = false
    private let logger = Logger(subsystem: "KEEx.AI.FlashlightsInTheDark", category: "ConcertAudio")

    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        if let data = preferences.data(forKey: Self.concertEQPreference),
           let saved = try? JSONDecoder().decode(ConcertEQSettings.self, from: data) {
            concertEQSettings = saved.sanitized
        }
        concertEQ.apply(concertEQSettings)
        selectedOutputUID = preferences.string(forKey: "audition.concertOutputDeviceUID") ?? ""
        mutedComponents = Set(preferences.stringArray(forKey: "audition.mutedComponents") ?? [])
        soloedComponents = Set(preferences.stringArray(forKey: "audition.soloedComponents") ?? []).subtracting(["strings"])
        if preferences.object(forKey: "audition.cantamusLevel") != nil { cantamusLevel = preferences.double(forKey: "audition.cantamusLevel") }
        if preferences.object(forKey: "audition.concreteEnabled") != nil {
            concreteEnabled = preferences.bool(forKey: "audition.concreteEnabled")
        }
        enabled = preferences.object(forKey: "audition.speakersEnabled") == nil || preferences.bool(forKey: "audition.speakersEnabled")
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
        guard (kind == "concert") == !layered else { return 0 }
        let component = kind == "vocal" ? "cantamus" : kind == "concrete" ? "electronics" : kind
        // A previously soloed stem must not silence the independent concert bus.
        let activeSolos = layered ? soloedComponents.subtracting(["concert"]) : []
        guard MixerAudibility.allows(component, muted: mutedComponents, soloed: activeSolos) else { return 0 }
        let id = kind == "vocal" ? part : kind
        let raw = channelLevels[id] ?? 1
        let level = raw.isFinite ? min(1, max(0, raw)) : 0
        return baseGain(kind: kind, part: part) * level
    }

    private func baseGain(kind: String, part: String) -> Double {
        switch kind {
        case "concert": return referenceEnabled ? 1 : 0
        case "metronome": return metronomeEnabled ? metronomeLevel : 0
        case "primers": return layered && primersEnabled ? 1 : 0
        case "strings": return 0 // Already baked into Demon Core.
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

    struct OutputDevice: Identifiable {
        let id: String
        let deviceID: AudioDeviceID
        let name: String
    }
    @Published private(set) var outputDevices: [OutputDevice] = []
    @Published private(set) var selectedOutputUID = ""
    @Published private(set) var outputStatus = ""
    private var deviceListListener: AudioObjectPropertyListenerBlock?

    private func observeOutputDevices() {
        guard deviceListListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.outputDevicesChanged() }
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener) == noErr {
            deviceListListener = listener
        }
    }

    private func outputDevicesChanged() {
        refreshOutputs()
        if watchedDevice != 0, !outputDevices.contains(where: { $0.deviceID == watchedDevice && $0.id == selectedOutputUID }) {
            engine.mainMixerNode.outputVolume = 0
            stop(); engine.stop(); outputUnavailable = true
            outputStatus = "Output disconnected. Reconnect or select an output."
        }
        guard !loading, !meterActive, outputUnavailable || watchedDevice == 0 else { return }
        if let device = outputDevices.first(where: { $0.id == selectedOutputUID }) {
            selectOutput(device.id)
        } else if selectedOutputUID.isEmpty, let scarlett = preferredScarlett() {
            selectOutput(scarlett.id)
        }
    }

    private func preferredScarlett() -> OutputDevice? {
        outputDevices.first { $0.name.localizedCaseInsensitiveContains("Scarlett 18i20") }
    }
    private var outputAliveListener: AudioObjectPropertyListenerBlock?
    private var watchedDevice: AudioDeviceID = 0
    private var outputUnavailable = false

    func refreshOutputs() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return }
        outputDevices = ids.compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
            func string(_ selector: AudioObjectPropertySelector) -> String? {
                var property = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var value: Unmanaged<CFString>?
                var length = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                guard AudioObjectGetPropertyData(id, &property, 0, nil, &length, &value) == noErr else { return nil }
                return value?.takeUnretainedValue() as String?
            }
            guard let uid = string(kAudioDevicePropertyDeviceUID), let name = string(kAudioObjectPropertyName) else { return nil }
            return OutputDevice(id: uid, deviceID: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func routeOutput(_ device: OutputDevice) throws {
        stop()
        engine.stop()
        if let listener = outputAliveListener, watchedDevice != 0 {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &address, DispatchQueue.main, listener)
        }
        outputAliveListener = nil
        watchedDevice = 0
        guard let unit = engine.outputNode.audioUnit else { throw CocoaError(.featureUnsupported) }
        var id = device.deviceID
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { throw CocoaError(.featureUnsupported) }
        watchedDevice = id
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var alive: UInt32 = 0, bytes = UInt32(MemoryLayout<UInt32>.size)
                var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                let result = AudioObjectGetPropertyData(self.watchedDevice, &address, 0, nil, &bytes, &alive)
                if result != noErr || alive == 0 {
                    self.engine.mainMixerNode.outputVolume = 0
                    self.stop(); self.engine.stop(); self.outputUnavailable = true
                    self.outputStatus = "Output disconnected — stopped. Reconnect and select output while stopped."
                    self.refreshOutputs()
                }
            }
        }
        outputAliveListener = listener
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectAddPropertyListenerBlock(id, &address, DispatchQueue.main, listener) == noErr else { throw CocoaError(.featureUnsupported) }
        selectedOutputUID = device.id
        preferences.set(device.id, forKey: "audition.concertOutputDeviceUID")
        outputUnavailable = false
        outputStatus = device.name
    }

    private func selectedOutputIsAlive() -> Bool {
        guard watchedDevice != 0, let unit = engine.outputNode.audioUnit else { return false }
        var alive: UInt32 = 0, bytes = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(watchedDevice, &address, 0, nil, &bytes, &alive) == noErr, alive != 0 else { return false }
        var actual: AudioDeviceID = 0
        bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual, &bytes) == noErr && actual == watchedDevice
    }

    private func verifyOutputAfterStart() throws {
        guard selectedOutputIsAlive() else {
            engine.mainMixerNode.outputVolume = 0
            stop(); engine.stop(); outputUnavailable = true
            outputStatus = "Route verification failed — local audio stopped. Reselect output."
            throw CocoaError(.featureUnsupported)
        }
        let name = outputDevices.first(where: { $0.id == selectedOutputUID })?.name ?? "Selected output"
        outputStatus = name + " · verified"
        logger.notice("Verified local audio route: \(name, privacy: .public)")
    }

    func selectOutput(_ uid: String) {
        guard !meterActive, !loading else { return }
        refreshOutputs()
        guard let device = outputDevices.first(where: { $0.id == uid }) else {
            stop(); engine.stop(); outputUnavailable = true
            outputStatus = "Selected output unavailable — no fallback."
            return
        }
        do {
            try routeOutput(device)
            if ready { engine.prepare(); try engine.start(); try verifyOutputAfterStart(); updateLevels() }
            else { Task { await load() } }
        } catch {
            stop(); engine.stop(); outputUnavailable = true
            outputStatus = "Output unavailable — select an output while stopped."
        }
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
            let legacyManifest = try? JSONDecoder().decode(MacAuditionManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
            let legacyTracks: [MacAuditionManifest.Track]
            if let manifest = legacyManifest {
                let required = Set(Self.vocalParts + ["reference", "metronome"])
                let ids = Set(manifest.tracks.map(\.id))
                if manifest.version == 1, !manifest.phoneEligible, required.isSubset(of: ids), ids.count == manifest.tracks.count,
                   ids.isSubset(of: required.union(["strings", "concrete", "primers", "primers_normal"])),
                   manifest.tracks.allSatisfy({ $0.kind == (Self.vocalParts.contains($0.id) ? "vocal" : ($0.id == "primers_normal" ? "primers" : $0.id)) }) {
                    legacyTracks = manifest.tracks.filter { $0.kind != "strings" && $0.kind != "reference" }
                } else { legacyTracks = [] }
            } else { legacyTracks = [] }
            observeOutputDevices()
            refreshOutputs()
            let savedUID = preferences.string(forKey: "audition.concertOutputDeviceUID")
            let output = savedUID.flatMap { uid in outputDevices.first { $0.id == uid } }
                ?? (savedUID == nil ? preferredScarlett() : nil)
            // Select the requested device before connecting the graph. If missing,
            // prepare the tracks but do not emit anything on the system default.
            if let output { try? routeOutput(output) }
            guard let concertURL = Bundle.main.url(forResource: ConcertMacMix.filename, withExtension: "wav") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let concert = MacAuditionManifest.Track(id: "concert", kind: "concert", part: "", label: "Concert Mix",
                                                    file: concertURL.lastPathComponent, sha256: ConcertMacMix.sha256, offsetSeconds: 0)
            var prepared: [String: Voice] = [:]
            var loaded: [MacAuditionManifest.Track] = []
            func prepare(_ track: MacAuditionManifest.Track, url: URL, initialFrame: AVAudioFramePosition) async throws {
                guard track.file == URL(fileURLWithPath: track.file).lastPathComponent,
                      track.offsetSeconds.isFinite, track.offsetSeconds >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                let valid = try await Task.detached(priority: .userInitiated) {
                    let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == track.sha256
                }.value
                guard valid else { throw CocoaError(.fileReadCorruptFile) }
                let file = try AVAudioFile(forReading: url)
                if initialFrame != 0 {
                    guard file.processingFormat.sampleRate == ConcertMacMix.sampleRate,
                          file.processingFormat.channelCount == 2, file.length == ConcertMacMix.fileLength else { throw CocoaError(.fileReadCorruptFile) }
                }
                let node = AVAudioPlayerNode()
                engine.attach(node)
                if track.kind == "concert" {
                    concertEQ.connect(node, in: engine, format: file.processingFormat)
                } else {
                    engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
                }
                node.volume = 0
                let meters = meterStore, id = track.id
                node.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in meters.record(buffer, id: id) }
                prepared[id] = Voice(node: node, file: file, initialFrame: initialFrame)
                loaded.append(track)
            }
            try await prepare(concert, url: concertURL, initialFrame: ConcertMacMix.transportZeroFrame)
            for track in legacyTracks {
                try? await prepare(track, url: directory.appendingPathComponent(track.file), initialFrame: 0)
            }
            let meters = meterStore
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in meters.record(buffer, id: "master") }
            tracks = loaded; players = prepared; ready = true
            refreshOutputs()
            let available = outputDevices.first { $0.id == selectedOutputUID }
                ?? (savedUID == nil ? preferredScarlett() : nil)
            if let available {
                do {
                    try routeOutput(available)
                    engine.prepare()
                    try engine.start()
                    try verifyOutputAfterStart()
                } catch {
                    stop(); engine.stop(); outputUnavailable = true
                    outputStatus = "Cannot open selected output. Reselect while stopped."
                }
            } else {
                outputUnavailable = true
                outputStatus = savedUID == nil ? "Select Mac audio output" : "Saved output unavailable. No fallback."
            }
            meterTimer = MainRunLoopTimerTarget.repeating(every: 1.0 / 60, owner: self) { mixer in
                guard mixer.meterActive else { return }
                let levels = mixer.meterStore.takeLevels()
                mixer.measuredLevels = levels
                mixer.meterDisplay.update(peaks: levels["master"] ?? [0, 0], clips: mixer.meterStore.clips(), at: ProcessInfo.processInfo.systemUptime)
            }
            logger.notice("Verified concert WAV and prepared local mixer.")
            describeSelection()
        } catch {
            stop(); engine.stop(); ready = false; outputUnavailable = true
            outputStatus = "Output/audio unavailable — select output while stopped. No fallback."
            status = "Audition unavailable: \(error.localizedDescription)"
        }
    }

    var hasAudibleLocalSelection: Bool {
        volume.isFinite && volume > 0 && tracks.contains { track in
            let bankSelected = track.kind != "primers" || (dryPrimers ? track.id == "primers" : track.id == "primers_normal")
            return bankSelected && players[track.id] != nil && gain(kind: track.kind, part: track.part) > 0
        }
    }

    var hasUsableOutputRoute: Bool { !outputUnavailable && selectedOutputIsAlive() }

    @discardableResult func start(at seconds: Double, delay: Double = 0.08) -> Double {
        stop()
        guard enabled, ready, !outputUnavailable, seconds.isFinite, seconds >= 0 else { return 0 }
        guard selectedOutputIsAlive() else {
            engine.mainMixerNode.outputVolume = 0; engine.stop(); outputUnavailable = true
            outputStatus = "Selected output unavailable — no fallback."
            return 0
        }
        do {
            if !engine.isRunning { engine.prepare(); try engine.start() }
            try verifyOutputAfterStart()
        } catch {
            stop(); engine.stop(); outputUnavailable = true
            outputStatus = "Route verification failed — local audio stopped. Reselect output."
            return 0
        }
        var scheduled = false
        updateLevels()
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        for track in tracks {
            guard let voice = players[track.id] else { continue }
            let rate = voice.file.processingFormat.sampleRate
            let selected = (track.kind == "concert") == !layered
            guard selected, let frame = ConcertMacMix.sourceFrame(seconds: seconds, offset: track.offsetSeconds,
                initialFrame: voice.initialFrame, rate: rate, length: voice.file.length) else { continue }
            let remaining = voice.file.length - frame
            guard remaining > 0 else { continue }
            voice.node.scheduleSegment(voice.file, startingFrame: frame, frameCount: AVAudioFrameCount(remaining), at: nil)
            let future = max(0, track.offsetSeconds - seconds)
            let hostTime = AVAudioTime.hostTime(forSeconds: deadline + future)
            voice.node.play(at: AVAudioTime(hostTime: hostTime))
            scheduled = true
        }
        guard scheduled else { return 0 }
        meterActive = true
        status = layered ? "STEM AUDITION · Independent local monitor channels" : "CONCERT MIX · November 22 stereo master"
        return delay
    }

    /// Muting or changing level never restarts a file or disturbs the playhead.
    func updateLevels() {
        let roster = PremiereRosterStore()
        let seats = (roster.approved ?? roster.draft).seats
        panSummary = "Audience perspective: sopranos left · men center · altos right. Local vocal stems only; physical phone placement requires approved assignments."
        engine.mainMixerNode.outputVolume = outputUnavailable ? 0 : Float(min(1, max(0, volume)))
        for track in tracks {
            guard let voice = players[track.id] else { continue }
            let bankSelected = track.kind != "primers" || (dryPrimers ? track.id == "primers" : track.id == "primers_normal")
            voice.node.volume = bankSelected ? Float(gain(kind: track.kind, part: track.part)) : 0
            voice.node.pan = track.kind == "vocal" && seatPanning ? Self.pan(for: track.part, seats: seats) : 0
        }
    }

    func stop() {
        meterActive = false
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
        status = !enabled ? "Mac output disabled · phone audio unchanged" : layered
            ? "STEM AUDITION selected · Independent Cantamus, Demon Core, Primers and metronome"
            : "CONCERT MIX selected · November 22 stereo master only"
    }
}
