import Foundation
import Combine
import CryptoKit

struct MusicalPlaybackDocument: Decodable {
    struct Beat: Decodable { let measure: Int; let beat: Int; let quarter: Double; let seconds: Double; let meter: String }
    struct Note: Decodable {
        let part: String; let midi: Int; let diatonic: Int; let accidental: Int; let staff: String
        let startSeconds: Double; let endSeconds: Double
    }
    struct Span: Decodable { let startSeconds: Double; let endSeconds: Double; let level: Double }
    struct Lane: Decodable { let key: String; let label: String; let spans: [Span] }
    struct Section: Decodable, Identifiable { let id: Int; let label: String; let startSeconds: Double }
    struct Source: Decodable { let path: String?; let sha256: String }
    let sources: [String: Source]?
    var activeMusicXMLFilename: String? {
        sources?["canonicalScore"]?.path.map { URL(fileURLWithPath: $0).lastPathComponent }
    }
    func activeMusicXMLData(bundle: Bundle = .main) throws -> Data {
        guard let filename = activeMusicXMLFilename,
              let expected = sources?["canonicalScore"]?.sha256,
              let url = bundle.url(forResource: filename, withExtension: nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }
    let schemaVersion: String
    let runtimeEligible: Bool
    let durationSeconds: Double
    let scoreOriginSeconds: Double
    let scoreEndSeconds: Double
    let audioStatus: String
    let reductionScope: String
    let beats: [Beat]
    let notes: [Note]
    let lanes: [Lane]
    let sections: [Section]

    /// Clare's formation, left to right; presentation only, never route remapping.
    static let formationLaneOrder = ["soprano_l1", "soprano_l2", "tenor_l", "bass_l", "alto_l1", "alto_l2"]
    var formationLanes: [Lane] {
        Self.formationLaneOrder.compactMap { key in lanes.first { $0.key == key } }
    }

    func validate() throws {
        guard schemaVersion == "v36-musical-playback-1", !runtimeEligible,
              durationSeconds.isFinite, durationSeconds > scoreEndSeconds,
              scoreOriginSeconds >= 0, scoreEndSeconds > scoreOriginSeconds,
              lanes.count == 6, Set(lanes.map(\.key)).count == 6,
              Set(beats.map(\.measure)) == Set(1...141), !notes.isEmpty,
              beats.allSatisfy({ $0.seconds.isFinite && $0.quarter.isFinite && $0.seconds >= scoreOriginSeconds && $0.seconds < scoreEndSeconds }),
              zip(beats, beats.dropFirst()).allSatisfy({ $0.seconds < $1.seconds && $0.quarter < $1.quarter }),
              notes.allSatisfy({ $0.startSeconds.isFinite && $0.endSeconds.isFinite && $0.startSeconds >= scoreOriginSeconds && $0.endSeconds > $0.startSeconds && $0.endSeconds <= scoreEndSeconds + 0.001 && (0...127).contains($0.midi) }),
              lanes.allSatisfy({ lane in lane.spans.allSatisfy { $0.startSeconds.isFinite && $0.endSeconds.isFinite && $0.level.isFinite && $0.startSeconds >= 0 && $0.endSeconds > $0.startSeconds && $0.endSeconds <= durationSeconds && (0...1).contains($0.level) } })
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    func beat(at seconds: Double) -> Beat? { beats.last { $0.seconds <= seconds } }

    func seconds(atQuarter quarter: Double) -> Double {
        guard beats.count > 1, quarter.isFinite else { return 0 }
        var low = 0, high = beats.count
        while low < high {
            let middle = (low + high) / 2
            if beats[middle].quarter <= quarter { low = middle + 1 } else { high = middle }
        }
        let i = min(max(low - 1, 0), beats.count - 2)
        let a = beats[i], b = beats[i + 1]
        return min(durationSeconds, max(0, a.seconds + (quarter - a.quarter) * (b.seconds - a.seconds) / (b.quarter - a.quarter)))
    }

    /// Piecewise score-tempo interpolation, including real preroll and decay.
    func quarter(at seconds: Double) -> Double {
        guard beats.count > 1 else { return 0 }
        var low = 0, high = beats.count
        while low < high {
            let middle = (low + high) / 2
            if beats[middle].seconds <= seconds { low = middle + 1 } else { high = middle }
        }
        let i = min(max(low - 1, 0), beats.count - 2)
        let a = beats[i], b = beats[i + 1]
        return a.quarter + (seconds - a.seconds) * (b.quarter - a.quarter) / (b.seconds - a.seconds)
    }
}

/// Immutable score-space geometry. Rebuilt only when a document is loaded.
/// Prefix maxima preserve long overlapping notes when looking up a viewport.
struct ScoreIntervalIndex<Value> {
    struct Entry { let start: Double; let end: Double; let value: Value }
    let entries: [Entry]
    private let prefixEnd: [Double]
    init(_ entries: [Entry]) {
        self.entries = entries.sorted { $0.start < $1.start }
        var maximum = -Double.infinity
        prefixEnd = self.entries.map { maximum = max(maximum, $0.end); return maximum }
    }
    func visible(from start: Double, through end: Double) -> ArraySlice<Entry> {
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if prefixEnd[mid] < start { low = mid + 1 } else { high = mid }
        }
        let first = low
        high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].start <= end { low = mid + 1 } else { high = mid }
        }
        return entries[first..<low]
    }
}

final class MusicalScoreGeometry {
    let document: MusicalPlaybackDocument
    let beats: ScoreIntervalIndex<MusicalPlaybackDocument.Beat>
    let notes: [String: ScoreIntervalIndex<MusicalPlaybackDocument.Note>]
    struct Lane {
        let label: String
        let key: String
        let spans: ScoreIntervalIndex<MusicalPlaybackDocument.Span>
    }
    let lanes: [Lane]
    init(_ document: MusicalPlaybackDocument, spatialPlan: SpatialLightPlan? = (try? SpatialLightPlan.load())?.plan) {
        self.document = document
        beats = ScoreIntervalIndex(document.beats.map { .init(start: $0.quarter, end: $0.quarter, value: $0) })
        notes = Dictionary(grouping: document.notes, by: \.staff).mapValues { notes in
            ScoreIntervalIndex(notes.map { .init(start: document.quarter(at: $0.startSeconds), end: document.quarter(at: $0.endSeconds), value: $0) })
        }
        if let spatialPlan {
            // Display only: named-group centroids run L6 to L1 from performers’ stage right to left.
            // Keep each lane ID and its own envelope together; never change routing here.
            lanes = spatialPlan.lanes.reversed().map { lane in
                let spans = zip(lane.frames, lane.frames.dropFirst()).compactMap { a, b -> ScoreIntervalIndex<MusicalPlaybackDocument.Span>.Entry? in
                    guard a[1] > 0 else { return nil }
                    let span = MusicalPlaybackDocument.Span(startSeconds: a[0], endSeconds: b[0], level: a[1])
                    return .init(start: document.quarter(at: a[0]), end: document.quarter(at: b[0]), value: span)
                }
                return Lane(label: "Spatial L\(lane.id.number)", key: lane.id.rawValue, spans: ScoreIntervalIndex(spans))
            }
        } else {
            lanes = document.formationLanes.map { lane in
                Lane(label: lane.label, key: lane.key,
                     spans: ScoreIntervalIndex(lane.spans.map { .init(start: document.quarter(at: $0.startSeconds), end: document.quarter(at: $0.endSeconds), value: $0) }))
            }
        }
    }
}

/// Immutable visual state: telemetry ticks do not invalidate the renderer.
struct PlaybackVisualClock: Equatable {
    let playing: Bool
    let anchorTime: Double
    let anchorPosition: Double
    let end: Double
    let delay: Double
    func position(at uptime: Double) -> Double {
        min(end, anchorPosition + (playing ? max(0, uptime - anchorTime - delay) : 0))
    }
}

/// No network or native output dependency: this preview cannot transmit cues.
@MainActor final class MusicalPlayback: ObservableObject {
    let audition = MacAuditionMixer()
    private(set) var geometry: MusicalScoreGeometry?
    @Published private(set) var document: MusicalPlaybackDocument?
    @Published private(set) var error = ""
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var followingLiveCue = false
    @Published private(set) var localStartFailure: String?
    private var anchorTime: TimeInterval = 0
    private var anchorPosition: Double = 0
    private var liveEndPosition: Double?
    private var timer: AnyCancellable?
    private var recordedActualStart = false
    private(set) var playbackAttempt: String?
    private let preferences: UserDefaults
    @Published private(set) var monitorDelayMs: Double = 0
    var visualClock: PlaybackVisualClock {
        PlaybackVisualClock(playing: playing, anchorTime: playing ? anchorTime : 0,
                            anchorPosition: playing ? anchorPosition : position,
                            end: liveEndPosition ?? document?.durationSeconds ?? position,
                            delay: playing ? monitorDelayMs / 1000 : 0)
    }
    var monitorPosition: Double { monitoredPosition(at: ProcessInfo.processInfo.systemUptime) }
    func monitoredPosition(at uptime: TimeInterval) -> Double {
        guard playing else { return position }
        return min(liveEndPosition ?? document?.durationSeconds ?? position,
                   anchorPosition + max(0, uptime - anchorTime - monitorDelayMs / 1000))
    }
    /// Exact undelayed transport clock; published position is only low-rate UI telemetry.
    func currentPosition(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        guard playing else { return position }
        return min(liveEndPosition ?? document?.durationSeconds ?? position,
                   anchorPosition + max(0, uptime - anchorTime))
    }
    func setMonitorDelay(_ milliseconds: Double) {
        guard !playing, milliseconds.isFinite else { return }
        monitorDelayMs = min(2000, max(0, milliseconds))
        preferences.set(monitorDelayMs, forKey: "audition.monitorDelayMs")
    }


    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.double(forKey: "audition.monitorDelayMs")
        monitorDelayMs = saved.isFinite ? min(2000, max(0, saved)) : 0
        do {
            guard let url = Bundle.main.url(forResource: "musical_playback", withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
            let loaded = try JSONDecoder().decode(MusicalPlaybackDocument.self, from: Data(contentsOf: url))
            try loaded.validate()
            geometry = MusicalScoreGeometry(loaded)
            document = loaded
            PerformanceSessionRecorder.shared.configureScore(loaded.beats.map {
                .init(seconds: $0.seconds, measure: $0.measure, beat: $0.beat, meter: $0.meter)
            })
            PerformanceSessionRecorder.shared.record("score.loaded", fields: ["durationSeconds":String(loaded.durationSeconds), "scoreSHA256":loaded.sources?["canonicalScore"]?.sha256 ?? "unavailable"])
        } catch {
            self.error = "Musical timeline unavailable: \(error.localizedDescription)"
            PerformanceSessionRecorder.shared.record("score.load_error", fields: ["domain":(error as NSError).domain,"code":String((error as NSError).code)])
        }
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite, let document else { return }
        position = min(max(seconds, 0), document.durationSeconds)
        anchorPosition = position
        anchorTime = ProcessInfo.processInfo.systemUptime
        if playing { refreshAudio() }
        recordClock("transport.seek")
    }

    func step(_ direction: Int) {
        pause()
        guard let document else { return }
        let next = direction > 0 ? document.beats.first { $0.seconds > position + 0.001 } : document.beats.last { $0.seconds < position - 0.001 }
        seek(next?.seconds ?? (direction > 0 ? document.durationSeconds : 0))
    }

    func play() {
        let attempt = PerformanceSessionRecorder.shared.beginAttempt(mode: "mac-only", fields: ["alreadyPlaying":String(playing), "scoreAvailable":String(document != nil)])
        guard !playing, let document else { PerformanceSessionRecorder.shared.record("transport.held", fields:["reason":"already playing or score unavailable"]); return }
        playbackAttempt = attempt
        if position >= document.durationSeconds { seek(0) }
        anchorPosition = position
        followingLiveCue = false
        liveEndPosition = nil
        let now = ProcessInfo.processInfo.systemUptime
        let outputLead = audition.start(at: position, delay: 0.08 + monitorDelayMs / 1000)
        guard outputLead > 0 else { showLocalStartFailure(); playbackAttempt = nil; return }
        localStartFailure = nil
        anchorTime = now + max(0, outputLead - monitorDelayMs / 1000)
        playing = true
        recordedActualStart = false
        recordClock("transport.scheduled")
        timer = Timer.publish(every: 1.0 / 4, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.recordObservedStartIfNeeded()
            self.position = min(document.durationSeconds, self.anchorPosition + max(0, ProcessInfo.processInfo.systemUptime - self.anchorTime))
            if self.monitorPosition >= (self.liveEndPosition ?? document.durationSeconds) { self.recordClock("transport.end"); self.pause() }
        }
    }

    /// Follow a phone GO's absolute start clock for visual feedback only.
    func followLiveCue(sectionId: Int, startAtUnixMs: Double) {
        guard let document, let sectionIndex = document.sections.firstIndex(where: { $0.id == sectionId }),
              startAtUnixMs.isFinite else { return }
        pause()
        let section = document.sections[sectionIndex]
        let end = sectionIndex + 1 < document.sections.count
            ? document.sections[sectionIndex + 1].startSeconds : document.durationSeconds
        position = section.startSeconds
        anchorPosition = position
        anchorTime = ProcessInfo.processInfo.systemUptime +
            (startAtUnixMs / 1000 - Date().timeIntervalSince1970)
        liveEndPosition = end
        followingLiveCue = true
        playing = true
        recordedActualStart = false
        recordClock("transport.scheduled", extra:["mode":"legacy-section", "scheduledUnixMs":String(startAtUnixMs)])
        timer = Timer.publish(every: 1.0 / 4, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.recordObservedStartIfNeeded()
            self.position = min(end, self.anchorPosition + max(0, ProcessInfo.processInfo.systemUptime - self.anchorTime))
            if self.monitorPosition >= end { self.recordClock("transport.end"); self.pause() }
        }
    }

    func checkFlockLocalAudio(onHold: ((String) -> Void)? = nil) -> Bool {
        guard audition.enabled, audition.ready, audition.hasUsableOutputRoute else {
            onHold?("mac-output-unavailable")
            showLocalStartFailure(); return false
        }
        guard audition.hasAudibleLocalSelection else {
            onHold?("mac-mixer-silent")
            let message = "Mac mixer is silent. Turn up the Mac Master and unmute the selected mix before starting the flock."
            localStartFailure = message
            PerformanceSessionRecorder.shared.record("transport.held", fields:["reason":"mac-mixer-silent"])
            return false
        }
        localStartFailure = nil
        return true
    }

    func followBeatTransport(position start: Double, startAtUnixMs: Double, attempt: String? = nil) -> Bool {
        guard let document, start.isFinite, start >= 0, start < document.durationSeconds, startAtUnixMs.isFinite else { return false }
        pause()
        guard checkFlockLocalAudio() else { return false }
        position=start; anchorPosition=start
        anchorTime=ProcessInfo.processInfo.systemUptime + startAtUnixMs/1000-Date().timeIntervalSince1970
        let lead = anchorTime - ProcessInfo.processInfo.systemUptime + monitorDelayMs / 1000
        guard lead > 0, audition.start(at: start, delay: lead) > 0 else {
            showLocalStartFailure(); return false
        }
        playbackAttempt = attempt
        followingLiveCue=true;playing=true;liveEndPosition=document.durationSeconds
        recordedActualStart = false
        recordClock("transport.scheduled", extra:["mode":"ensemble", "scheduledUnixMs":String(startAtUnixMs)])
        timer=Timer.publish(every:1.0/4,on:.main,in:.common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.recordObservedStartIfNeeded()
            self.position=min(document.durationSeconds,self.anchorPosition+max(0,ProcessInfo.processInfo.systemUptime-self.anchorTime))
            if self.monitorPosition>=document.durationSeconds { self.recordClock("transport.end"); self.pause() }
        }
        return true
    }

    func refreshAudio() {
        guard playing else { audition.stop(); return }
        // Local output follows the delayed monitor clock; the phone anchor stays unchanged.
        let now = ProcessInfo.processInfo.systemUptime
        let monitorAnchor = anchorTime + monitorDelayMs / 1000
        let lead = max(0.08, monitorAnchor - now)
        let target = anchorPosition + max(0, now + lead - monitorAnchor)
        let started = audition.start(at: target, delay: lead)
        if !followingLiveCue && started <= 0 { pause(); showLocalStartFailure() }
    }

    private func showLocalStartFailure() {
        let message: String
        if !audition.enabled { message = "Turn on Mac audition audio and try again." }
        else if !audition.ready { message = audition.status }
        else { message = "Mac audio could not start. \(audition.outputStatus) Check the Mac Mixer output and try again." }
        localStartFailure = message
        PerformanceSessionRecorder.shared.record("transport.held", fields:["reason":"mac-output-unavailable"])
    }

    func pause() {
        let wasPlaying = playing
        if playing { position = currentPosition(at: ProcessInfo.processInfo.systemUptime) }
        playing = false
        followingLiveCue = false
        liveEndPosition = nil
        timer?.cancel()
        timer = nil
        audition.stop()
        PerformanceSessionRecorder.shared.setClock(position: position)
        if wasPlaying { recordClock("transport.pause") }
        playbackAttempt = nil
    }
    func stop() {
        let stoppedAttempt = playbackAttempt
        let wasPlaying = playing
        pause()
        seek(0)
        if wasPlaying { recordClock("transport.stop", attempt: stoppedAttempt) }
    }

    private func recordClock(_ kind: String, extra: [String: String] = [:], attempt: String? = nil) {
        PerformanceSessionRecorder.shared.setClock(position: playing ? anchorPosition : position,
            anchor: anchorTime, running: playing, end: liveEndPosition ?? document?.durationSeconds ?? position)
        var fields = extra
        fields["anchorMonotonicSeconds"] = String(anchorTime)
        fields["monitorDelayMs"] = String(monitorDelayMs)
        fields["followingEnsemble"] = String(followingLiveCue)
        if kind != "transport.seek", let attempt = attempt ?? playbackAttempt {
            PerformanceSessionRecorder.shared.receipt(kind, attempt: attempt, fields: fields)
        } else {
            PerformanceSessionRecorder.shared.record(kind, fields: fields)
        }
    }
    private func recordObservedStartIfNeeded() {
        guard !recordedActualStart, ProcessInfo.processInfo.systemUptime >= anchorTime else { return }
        recordedActualStart = true
        recordClock("transport.running_observed", extra:["observationLagMs":String(max(0, ProcessInfo.processInfo.systemUptime-anchorTime)*1000),"observationCadenceMs":"250", "physicalOutputOnset":"unavailable"])
    }
}
