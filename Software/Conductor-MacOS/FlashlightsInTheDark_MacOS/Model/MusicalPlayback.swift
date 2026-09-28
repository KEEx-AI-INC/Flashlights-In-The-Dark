import Foundation
import Combine

struct MusicalPlaybackDocument: Decodable {
    struct Beat: Decodable { let measure: Int; let beat: Int; let quarter: Double; let seconds: Double; let meter: String }
    struct Note: Decodable {
        let part: String; let midi: Int; let diatonic: Int; let accidental: Int; let staff: String
        let startSeconds: Double; let endSeconds: Double
    }
    struct Span: Decodable { let startSeconds: Double; let endSeconds: Double; let level: Double }
    struct Lane: Decodable { let key: String; let label: String; let spans: [Span] }
    struct Section: Decodable, Identifiable { let id: Int; let label: String; let startSeconds: Double }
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

/// No network or native output dependency: this preview cannot transmit cues.
@MainActor final class MusicalPlayback: ObservableObject {
    let audition = MacAuditionMixer()
    @Published private(set) var document: MusicalPlaybackDocument?
    @Published private(set) var error = ""
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var followingLiveCue = false
    private var anchorTime: TimeInterval = 0
    private var anchorPosition: Double = 0
    private var liveEndPosition: Double?
    private var timer: AnyCancellable?
    private let preferences: UserDefaults
    @Published private(set) var monitorDelayMs: Double = 0
    var monitorPosition: Double { monitoredPosition(at: ProcessInfo.processInfo.systemUptime) }
    func monitoredPosition(at uptime: TimeInterval) -> Double {
        guard playing else { return position }
        return min(liveEndPosition ?? document?.durationSeconds ?? position,
                   anchorPosition + max(0, uptime - anchorTime - monitorDelayMs / 1000))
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
            document = loaded
        } catch { self.error = "Musical timeline unavailable: \(error.localizedDescription)" }
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite, let document else { return }
        position = min(max(seconds, 0), document.durationSeconds)
        anchorPosition = position
        anchorTime = ProcessInfo.processInfo.systemUptime
        if playing { refreshAudio() }
    }

    func step(_ direction: Int) {
        pause()
        guard let document else { return }
        let next = direction > 0 ? document.beats.first { $0.seconds > position + 0.001 } : document.beats.last { $0.seconds < position - 0.001 }
        seek(next?.seconds ?? (direction > 0 ? document.durationSeconds : 0))
    }

    func play() {
        guard !playing, let document else { return }
        if position >= document.durationSeconds { seek(0) }
        anchorPosition = position
        followingLiveCue = false
        liveEndPosition = nil
        let now = ProcessInfo.processInfo.systemUptime
        let outputLead = audition.start(at: position, delay: 0.08 + monitorDelayMs / 1000)
        anchorTime = now + max(0, outputLead - monitorDelayMs / 1000)
        playing = true
        timer = Timer.publish(every: 1.0 / 10, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.position = min(document.durationSeconds, self.anchorPosition + max(0, ProcessInfo.processInfo.systemUptime - self.anchorTime))
            if self.monitorPosition >= (self.liveEndPosition ?? document.durationSeconds) { self.pause() }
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
        timer = Timer.publish(every: 1.0 / 10, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.position = min(end, self.anchorPosition + max(0, ProcessInfo.processInfo.systemUptime - self.anchorTime))
            if self.monitorPosition >= end { self.pause() }
        }
    }

    func followBeatTransport(position start: Double, startAtUnixMs: Double) {
        guard let document, start.isFinite, start >= 0, start < document.durationSeconds, startAtUnixMs.isFinite else { return }
        pause()
        position=start; anchorPosition=start
        anchorTime=ProcessInfo.processInfo.systemUptime + startAtUnixMs/1000-Date().timeIntervalSince1970
        audition.start(at:start,delay:max(0,startAtUnixMs/1000-Date().timeIntervalSince1970 + monitorDelayMs / 1000))
        followingLiveCue=true;playing=true;liveEndPosition=document.durationSeconds
        timer=Timer.publish(every:1.0/10,on:.main,in:.common).autoconnect().sink { [weak self] _ in
            guard let self, self.playing else { return }
            self.position=min(document.durationSeconds,self.anchorPosition+max(0,ProcessInfo.processInfo.systemUptime-self.anchorTime))
            if self.monitorPosition>=document.durationSeconds { self.pause() }
        }
    }

    func refreshAudio() {
        guard playing else { audition.stop(); return }
        // Local output follows the delayed monitor clock; the phone anchor stays unchanged.
        let now = ProcessInfo.processInfo.systemUptime
        let monitorAnchor = anchorTime + monitorDelayMs / 1000
        let lead = max(0.08, monitorAnchor - now)
        let target = anchorPosition + max(0, now + lead - monitorAnchor)
        audition.start(at: target, delay: lead)
    }

    func pause() {
        playing = false
        followingLiveCue = false
        liveEndPosition = nil
        timer?.cancel()
        timer = nil
        audition.stop()
    }
    func stop() { pause(); seek(0) }
}
