import Foundation
import AVFoundation
import Combine

/// Video is a follower of the score's monotonic display clock, never a transport owner.
@MainActor final class ReferenceVideoPlayback: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var status = "Preparing offline reference…"
    @Published private(set) var videoPosition = 0.0
    @Published private(set) var driftSeconds = 0.0
    @Published private(set) var ready = false
    private(set) var preparationMilliseconds = 0.0
    private(set) var correctionCount = 0
    private(set) var seekCount = 0
    private(set) var aspectRatio = 16.0 / 9.0
    private var duration = 0.0
    // Six waveform landmarks in the authored MASTERING_04 export verified zero offset.
    static let videoOffsetSeconds = 0.0
    private var clock: PlaybackVisualClock?
    private var observation: NSKeyValueObservation?
    private var observer: Any?
    private var seekTask: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var seeking = false
    private var generation = 0
    private var startedPreparation = false
    private var startedAt = 0.0

    init() {
        player.isMuted = true
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
    }

    func prepare(url: URL? = Bundle.main.url(forResource: "reference_video", withExtension: "mp4")) {
        guard !startedPreparation else { return }
        startedPreparation = true
        startedAt = ProcessInfo.processInfo.systemUptime
        guard let url, url.isFileURL else { status = "Bundled reference unavailable"; return }
        preparation = Task { [weak self] in
            do {
                let asset = AVURLAsset(url: url)
                let duration = try await asset.load(.duration).seconds
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let display = size.applying(transform)
                guard !Task.isCancelled, let self, duration.isFinite, duration > 0, abs(display.height) > 0 else { return }
                self.duration = duration
                self.aspectRatio = abs(display.width / display.height)
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 2
                item.preferredMaximumResolution = CGSize(width: 640, height: 360)
                self.observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    let state = item.status
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if state == .readyToPlay && !self.ready {
                            self.ready = true
                            self.preparationMilliseconds = (ProcessInfo.processInfo.systemUptime - self.startedAt) * 1000
                            self.status = "Offline · transport synced · silent"
                            self.realign()
                        } else if state == .failed { self.status = "Reference unavailable · transport unaffected" }
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.observer = self.player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
                    Task { @MainActor [weak self] in self?.sample(time.seconds) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.status = "Reference unavailable · transport unaffected"
            }
        }
    }

    func follow(_ newClock: PlaybackVisualClock) {
        guard clock != newClock else { return }
        clock = newClock
        realign()
    }

    private func target(at uptime: Double) -> Double {
        guard let clock else { return 0 }
        return min(max(0, clock.position(at: uptime) + Self.videoOffsetSeconds), max(0, duration - 1.0 / 30))
    }

    private func realign() {
        guard ready, clock != nil else { return }
        generation += 1
        let request = generation
        seekTask?.cancel()
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        seeking = true
        // Coalesce rapid slider changes; never wait for video from a transport action.
        seekTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let self, request == self.generation else { return }
            self.seekCount += 1
            let target = self.target(at: ProcessInfo.processInfo.systemUptime)
            self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self, request == self.generation else { return }
                    self.seeking = false
                    guard finished, let clock = self.clock else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    self.videoPosition = target
                    if clock.playing && clock.position(at: now) < clock.end {
                        // AVFoundation schedules decoding to the existing clock's host-time anchor.
                        let delay = max(0, clock.anchorTime + clock.delay - now)
                        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: delay, preferredTimescale: 1_000_000_000))
                        self.player.setRate(1, time: CMTime(seconds: self.target(at: now), preferredTimescale: 600), atHostTime: host)
                    }
                }
            }
        }
    }

    private func sample(_ position: Double) {
        guard position.isFinite else { return }
        videoPosition = position
        guard let clock, !seeking else { return }
        let now = ProcessInfo.processInfo.systemUptime
        driftSeconds = position - target(at: now)
        guard clock.playing, now >= clock.anchorTime + clock.delay, clock.position(at: now) < clock.end else { return }
        // A low-rate bounded correction handles stalls without per-frame seeks or disk reads.
        if abs(driftSeconds) > 0.15 {
            correctionCount += 1
            realign()
        }
    }

    func suspend() {
        generation += 1
        seekTask?.cancel()
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        seeking = false
        clock = nil
    }

    deinit {
        preparation?.cancel()
        seekTask?.cancel()
        observation?.invalidate()
        if let observer { player.removeTimeObserver(observer) }
    }
}
