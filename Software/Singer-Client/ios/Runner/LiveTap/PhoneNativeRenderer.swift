import Foundation
import AVFoundation
import CryptoKit

/// Assigned release renderer. No seek, automatic resume, or background audio.
/// A single lock serializes every output mutation with synchronous STOP.
final class PhoneNativeRenderer: PhoneRendering {
    private let lock = NSRecursiveLock()
    private var players: [AVAudioPlayer] = []
    // Keep the verified original bytes in heap storage for the entire player
    // lifetime. No mapping, transcoding, trimming, or new timing source.
    private var playerData: [Data] = []
    private let maximumPreparedDataBytes = 512 * 1024 * 1024
    private func heapData(from url: URL, size: Int) throws -> Data {
        guard let stream = InputStream(url: url) else { throw failure("Audio resource cannot be opened") }
        stream.open(); defer { stream.close() }
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { throw failure("Audio memory allocation failed") }
            var offset = 0
            while offset < size {
                let count = stream.read(base.advanced(by: offset), maxLength: min(size - offset, 1024 * 1024))
                guard count > 0 else { throw stream.streamError ?? failure("Audio resource ended during preparation") }
                offset += count
            }
            var extra: UInt8 = 0
            guard stream.read(&extra, maxLength: 1) == 0 else { throw failure("Audio resource changed during preparation") }
        }
        return data
    }
    private var components: [String] = []
    private var availableComponents = Set<String>()
    private var lightFrames: [(Double, Double)] = []
    private var tailAuthorized = false
    private var lastObservedSources: [Double] = []
    private var lastObservedAt: [Double] = []
    private var lastObservationBrackets: [Double] = []
    private var maximumObservationBracket = 0.0
    private var discardedObservationCount = 0
    private var completedPlayers = Set<Int>()
    private var observedSources: [Double] = []
    private var observedClocks: [Double] = []
    private var observedRates: [Float] = []
    private var observedPlaying: [Bool] = []
    private var observedTimes: [Double?] = []
    private var observedBrackets: [Double] = []
    private var observedRateTimes: [Double?] = []
    private var observedClockTimes: [Double?] = []
    private var observationSequence: UInt64 = 0
    private var maximumRouteQueryDuration = 0.0
    private var maximumNativeGetterDuration = 0.0
    private var slowestNativeGetter: String?
    private var slowestNativeComponent: String?
    private var slowestNativeGetterEndedAt: Double?
    private var maximumTickDuration = 0.0
    private var routeQueryCount: UInt64 = 0
    private var nextSourceObservationAt = 0.0
    private let sourceObservationInterval = 0.020
    private var preparedOutputLatency = 0.0
    private var preparedIOBufferDuration = 0.0
    private var sessionMetadataCapturedAt: Double?
    func authorizeTail() { lock.lock(); defer { lock.unlock() }; tailAuthorized = true }
    private var lightIndex = 0
    private var torchLevel = 0.0
    private func setLight(_ level: Double) throws {
        if level == torchLevel { return }
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
            if level == 0 { torchLevel = 0; return }
            throw failure("Torch unavailable")
        }
        guard level == 0 || (device.isTorchAvailable && AVCaptureDevice.authorizationStatus(for: .video) == .authorized) else { throw failure("Torch permission or availability lost") }
        try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
        if level <= 0 { device.torchMode = .off }
        else { try device.setTorchModeOn(level: min(Float(max(0.01, level)), AVCaptureDevice.maxAvailableTorchLevel)) }
        torchLevel = level
    }
    private func loadLights(resources: URL, assignment: FlockAssignment) throws -> [(Double, Double)] {
        guard assignment.lightsEnabled else { return [] }
        let spatial = assignment.lightRouting == "spatial-light-lanes-1"
        let file = spatial ? "assets/spatial_light_lanes.json" : "assets/beat_transport.json"
        let data = try Data(contentsOf: resources.appendingPathComponent(file), options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == assignment.lightPlanHash,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw failure("Light plan hash mismatch") }
        let raw: [[Double]]?
        if spatial {
            let lanes = json["lanes"] as? [[String: Any]]
            raw = lanes?.first(where: { ($0["id"] as? String) == assignment.lightLane })?["frames"] as? [[Double]]
        } else {
            raw = (json["seats"] as? [String: [String: Any]])?[assignment.identity.seatID]?["lights"] as? [[Double]]
        }
        guard let raw, !raw.isEmpty else { throw failure("Assigned light lane missing") }
        var previous = -1.0
        return try raw.map { frame in
            guard frame.count == 2, frame[0].isFinite, frame[1].isFinite, frame[0] > previous,
                  frame[0] >= 0, frame[0] <= FlockTimelineContract.sourceEnd, (0...1).contains(frame[1]) else { throw failure("Invalid light frame") }
            previous = frame[0]
            return (frame[0], frame[1])
        }
    }
    private var assignment: FlockAssignment?
    private var mix: FlockMixerLevels?
    func configure(_ assignment: FlockAssignment) throws {
        try assignment.validate()
        lock.lock(); defer { lock.unlock() }
        stop("New assignment requires ARM")
        self.assignment = assignment; self.mix = assignment.mix
    }
    func setMix(_ levels: FlockMixerLevels) throws {
        try levels.validate()
        guard levels.strings == 0 else { throw failure("Strings stem is unavailable in the released content") }
        lock.lock(); defer { lock.unlock() }
        guard PhoneComponentSelection.permitsMix(available: availableComponents, prepared: Set(components), levels: levels) else {
            throw failure("Fresh preparation required to enable an unprepared component")
        }
        mix = levels
        for (index, player) in players.enumerated() { player.volume = stopped || scheduled == nil ? 0 : gain(components[index]) }
    }
    private func componentGain(_ component: String, levels: FlockMixerLevels) -> Double {
        switch component {
        case "electronics": return levels.electronics
        case "primers": return levels.primers
        case "cantamus": return levels.cantamus
        case "metronome": return levels.metronome
        case "reference": return levels.reference
        case "strings": return levels.strings
        default: return 0 // Explicit native-clock fallback remains silent.
        }
    }
    private func gain(_ component: String) -> Float {
        guard let mix else { return 0 }
        return Float(mix.master * componentGain(component, levels: mix))
    }
    private var scheduled: Double?
    private var deadline = 0.0
    private var lease = 0.0
    private var stopped = true
    private var generation: UInt64 = 0
    private var reason = "Not armed"
    private var timer: DispatchSourceTimer?
    private var pending: [(Double, Double)] = []
    private var sourceAnchor = 0.0
    private var anchorTime = 0.0
    private var anchorRate = 1.0
    private var observers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "phone.native.watchdog", qos: .userInteractive)
    static var now: Double { ProcessInfo.processInfo.systemUptime }
    init() {
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.stop("Audio session changed") })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    func stop(_ why: String) {
        lock.lock(); defer { lock.unlock() }
        generation += 1; stopped = true; reason = why; pending = []; scheduled = nil
        timer?.cancel(); timer = nil
        for player in players { player.volume = 0 }
        for player in players { player.stop() }
        do { try setLight(0) } catch { reason = why + "; torch blackout unverified" }
        lightFrames = []; lightIndex = 0; tailAuthorized = false; lastObservedSources = []; lastObservedAt = []; completedPlayers = []
    }
    func reservation() -> UInt64 { lock.lock(); defer { lock.unlock() }; return generation }
    func prepare(resources: URL, reservation: UInt64) throws {
        lock.lock()
        guard reservation == generation else { lock.unlock(); throw failure("Queued ARM cancelled by STOP") }
        stop("Preparing silently")
        let token = generation; lock.unlock()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        guard let assignment else { throw failure("Assigned content required") }
        let manifestURL = resources.appendingPathComponent("assets/live_tap_manifest.json")
        let bytes = try Data(contentsOf: manifestURL)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == assignment.contentManifestSHA256,
              let manifest = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let electronics = manifest["electronics"] as? [String: [String: Any]],
              let primers = manifest["primers"] as? [String: [String: [String: Any]]],
              let stems = manifest["stems"] as? [String: [String: Any]] else { throw failure("Release content manifest mismatch") }
        var assets: [(String, [String: Any])] = []
        if assignment.electronicsRoute != "off" {
            guard let resource = electronics[assignment.electronicsRoute] else { throw failure("Missing electronics route") }
            assets.append(("electronics", resource))
        }
        if let lane = primers[assignment.primerLane], let resource = lane[assignment.primerBank] { assets.append(("primers", resource)) }
        for (component, key) in [("cantamus", assignment.primerLane), ("metronome", "metronome"), ("reference", "reference"), ("strings", "strings")] {
            if let resource = stems[key] { assets.append((component, resource)) }
        }
        let available = Set(assets.map { $0.0 })
        // Component gain defines pinned resource needs. Master zero only mutes;
        // it must not remove requested parts from a silent test or preparation.
        let selectedComponents = PhoneComponentSelection.prepared(available: available, levels: assignment.mix)
        assets = assets.filter { selectedComponents.contains($0.0) }
        if assets.isEmpty {
            guard let clock = stems["metronome"] else { throw failure("No native clock resource is available") }
            assets = [("clock", clock)]
        }
        let preparedLights = try loadLights(resources: resources, assignment: assignment)
        if assignment.lightsEnabled {
            let camera = AVCaptureDevice.default(for: .video)
            guard PhoneLightReadiness.allowsArm(enabled: true,
                  authorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  hasTorch: camera?.hasTorch == true, available: camera?.isTorchAvailable == true),
                  let device = camera else { throw failure("Assigned lights require Camera permission and an available torch. Check this app's Camera permission, then request a new offer.") }
            try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
            device.torchMode = .off
        }
        var preparedComponents: [String] = []
        var prepared: [AVAudioPlayer] = []
        var preparedData: [Data] = []
        var preparedDataBytes = 0
        for (component, asset) in assets {
            guard let file = asset["file"] as? String, let digest = asset["sha256"] as? String,
                  !file.hasPrefix("/"), !file.split(separator: "/").contains(".."),
                  (asset["sourceOriginSeconds"] as? Double) == 0 else { throw failure("Invalid aligned resource") }
            let url = resources.appendingPathComponent(file)
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= maximumPreparedDataBytes - preparedDataBytes else { throw failure("Selected audio exceeds prepared memory budget") }
            let data = try heapData(from: url, size: size)
            guard data.count == size else { throw failure("Audio resource changed during preparation") }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard hash == digest else { throw failure("Asset hash mismatch") }
            let player = try AVAudioPlayer(data: data)
            player.enableRate = true; player.rate = 1; player.volume = 0; player.numberOfLoops = 0
            guard abs(player.duration - 441.844458) < 0.020, player.prepareToPlay() else { throw failure("Asset preparation failed") }
            prepared.append(player); preparedComponents.append(component)
            preparedData.append(data); preparedDataBytes += data.count
        }
        lock.lock(); defer { lock.unlock() }
        guard token == generation, routeValid else { throw failure("Built-in speaker required; no route fallback") }
        lastObservationBrackets = Array(repeating: 0, count: prepared.count); maximumObservationBracket = 0; discardedObservationCount = 0
        observedSources = Array(repeating: 0, count: prepared.count)
        observedClocks = Array(repeating: 0, count: prepared.count)
        observedRates = Array(repeating: 0, count: prepared.count)
        observedPlaying = Array(repeating: false, count: prepared.count)
        observedTimes = Array(repeating: nil, count: prepared.count)
        observedBrackets = Array(repeating: 0, count: prepared.count)
        observedRateTimes = Array(repeating: nil, count: prepared.count)
        observedClockTimes = Array(repeating: nil, count: prepared.count)
        observationSequence = 0; maximumRouteQueryDuration = 0; maximumNativeGetterDuration = 0; slowestNativeGetter = nil; slowestNativeComponent = nil; slowestNativeGetterEndedAt = nil; maximumTickDuration = 0; routeQueryCount = 0
        preparedOutputLatency = session.outputLatency; preparedIOBufferDuration = session.ioBufferDuration
        sessionMetadataCapturedAt = Self.now
        availableComponents = available
        playerData = preparedData
        players = prepared; lastObservedSources = Array(repeating: 0, count: prepared.count); lastObservedAt = Array(repeating: .nan, count: prepared.count); completedPlayers = []; components = preparedComponents; lightFrames = preparedLights; lightIndex = 0; stopped = false; reason = "Armed silently"
        deadline = Self.now + 180; lease = deadline; nextSourceObservationAt = 0
        for index in players.indices {
            guard captureControlMetadata(index: index, includeClock: true) else { throw failure(reason) }
        }
        tick() // Capture actual armed native state before READY; diagnostics only copy it.
        guard !stopped else { throw failure(reason) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }; self.timer = timer; timer.resume()
    }
    var routeValid: Bool {
        let before = Self.now
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        maximumRouteQueryDuration = max(maximumRouteQueryDuration, Self.now - before)
        routeQueryCount += 1
        return outputs.count == 1 && outputs.first?.portType == .builtInSpeaker
    }
    private func nativeRead<Value>(_ name: String, component: String, _ read: () -> Value) -> Value {
        let before = Self.now
        let value = read()
        let endedAt = Self.now
        let elapsed = endedAt - before
        if elapsed > maximumNativeGetterDuration {
            maximumNativeGetterDuration = elapsed; slowestNativeGetter = name; slowestNativeComponent = component; slowestNativeGetterEndedAt = endedAt
        }
        return value
    }
    /// Diagnostic controls are actual readbacks at preparation or mutation.
    /// They are not polled by the200Hz source watchdog and retain their own age.
    private func captureControlMetadata(index: Int, includeClock: Bool) -> Bool {
        let ticket = generation
        let player = players[index]
        let rateBefore = Self.now
        let rate = nativeRead("rate", component: components[index]) { player.rate }
        let rateAfter = Self.now
        guard controlsStillLive(expectedGeneration: ticket, checkRoute: false) else { return false }
        observedRates[index] = rate; observedRateTimes[index] = (rateBefore + rateAfter) / 2
        if includeClock {
            let clockBefore = Self.now
            let clock = nativeRead("deviceCurrentTime", component: components[index]) { player.deviceCurrentTime }
            let clockAfter = Self.now
            guard controlsStillLive(expectedGeneration: ticket, checkRoute: false) else { return false }
            observedClocks[index] = clock; observedClockTimes[index] = (clockBefore + clockAfter) / 2
        }
        return true
    }

    func renew(lease: Double, originalDeadline: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard !stopped, lease.isFinite, originalDeadline.isFinite, lease > Self.now,
              lease <= originalDeadline else { throw failure("Invalid renderer lease") }
        if scheduled != nil && originalDeadline != deadline { throw failure("Changed original deadline") }
        self.lease = lease; deadline = originalDeadline
    }
    func schedule(sourceZeroAt: Double, rate: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard !stopped, scheduled == nil, !players.isEmpty, routeValid,
              rate >= FlockTimelineContract.minimumRate, rate <= FlockTimelineContract.maximumRate,
              sourceZeroAt > Self.now + 0.100, sourceZeroAt < lease else { throw failure("Late or invalid source-zero start") }
        for (index, player) in players.enumerated() {
            let before = Self.now, device = nativeRead("deviceCurrentTime", component: components[index]) { player.deviceCurrentTime }, after = Self.now
            guard after - before < 0.010 else { stop("Native clock bracket too wide"); throw failure(reason) }
            observedClocks[index] = device; observedClockTimes[index] = (before + after) / 2
            player.rate = Float(rate); player.volume = gain(components[index])
            guard captureControlMetadata(index: index, includeClock: false) else { throw failure(reason) }
            guard sourceZeroAt > Self.now + 0.100, sourceZeroAt < lease else {
                stop("Native diagnostic read consumed scheduled start lead"); throw failure(reason)
            }
            guard player.play(atTime: device + sourceZeroAt - (before + after) / 2) else { stop("Native scheduled start failed"); throw failure(reason) }
        }
        scheduled = sourceZeroAt; sourceAnchor = 0; anchorTime = sourceZeroAt; anchorRate = rate
        nextSourceObservationAt = 0
        tick() // Capture the actual scheduled state, including pre-source countdown.
    }
    func enqueue(rate: Double, at: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard !stopped, scheduled != nil, at.isFinite, at - Self.now >= FlockWireContract.minimumSchedulingLeadSeconds + 0.010,
              rate >= FlockTimelineContract.minimumRate, rate <= FlockTimelineContract.maximumRate,
              pending.count < 16 else { throw failure("Late or invalid native rate") }
        pending.append((at, rate)); pending.sort { $0.0 < $1.0 }
    }
    private func requireLive() throws {
        // A late renewal/rate command must not rewrite a verified terminal completion.
        guard !stopped else { throw failure(reason) }
        guard Self.now < lease, Self.now < deadline, routeValid else {
            stop("Existing lease/deadline/route lost before command")
            throw failure(reason)
        }
    }
    /// Called after potentially blocking native getters as well as before work.
    /// Read route first, then time, so a slow route query cannot hide an expiry.
    private func controlsStillLive(expectedGeneration: UInt64? = nil, checkRoute: Bool = true) -> Bool {
        guard !stopped else { return false }
        let route = checkRoute ? routeValid : true
        guard !stopped, expectedGeneration == nil || expectedGeneration == generation else { return false }
        let now = Self.now
        if let failure = PhoneObservationAdmission.controlFailure(now: now, lease: lease, deadline: deadline, routeValid: route, pendingRateAt: pending.first?.0) {
            stop(failure.rawValue); return false
        }
        return true
    }

    private func tick() {
        lock.lock(); defer { lock.unlock() }
        let tickStarted = Self.now
        defer { maximumTickDuration = max(maximumTickDuration, Self.now - tickStarted) }
        guard !stopped else { return }
        let ticket = generation
        // Route queries stay outside native source brackets. Notifications still
        // synchronously latch STOP; every getter retains cheap control checks.
        guard controlsStillLive(expectedGeneration: ticket) else { return }
        let now = Self.now
        while let next = pending.first, now >= next.0 {
            guard now - next.0 <= 0.030 else { stop("Rate application over 30ms late"); return }
            pending.removeFirst()
            nextSourceObservationAt = 0
            sourceAnchor += (next.0 - anchorTime) * anchorRate; anchorTime = next.0; anchorRate = next.1
            for (index, player) in players.enumerated() {
                guard controlsStillLive(expectedGeneration: ticket, checkRoute: false), Self.now - next.0 <= 0.030 else {
                    if !stopped { stop("Rate application over 30ms late") }; return
                }
                player.rate = Float(next.1)
                guard captureControlMetadata(index: index, includeClock: false) else { return }
                guard Self.now - next.0 <= 0.030 else { stop("Native rate readback over 30ms late"); return }
            }
        }
        var freshActiveSources: [(Int, Double)] = []
        var captured = false
        // Source observations run at 50 Hz. Control/rate/lease checks still run on
        // every 5 ms tick; freshness expires at the unchanged 50 ms bound.
        if Self.now >= nextSourceObservationAt {
            nextSourceObservationAt = Self.now + sourceObservationInterval
            for (index, player) in players.enumerated() {
                let before = Self.now
                let started = !completedPlayers.contains(index) && (scheduled.map { before >= $0 } ?? false)
                if started, let start = scheduled,
                   !PhoneObservationAdmission.fresh(now: before, previous: lastObservedAt[index], start: start) {
                    stop("Native observation freshness exceeded 50ms before read; track=\(index)"); return
                }
                let source = nativeRead("currentTime", component: components[index]) { player.currentTime }
                guard controlsStillLive(expectedGeneration: ticket, checkRoute: false) else { return }
                let playing = nativeRead("isPlaying", component: components[index]) { player.isPlaying }
                guard controlsStillLive(expectedGeneration: ticket, checkRoute: false) else { return }
                let after = Self.now
                let bracket = after - before
                lastObservationBrackets[index] = bracket
                maximumObservationBracket = max(maximumObservationBracket, bracket)
                if started, let start = scheduled {
                    switch PhoneObservationAdmission.decide(before: before, after: after, previous: lastObservedAt[index], start: start) {
                    case .stop:
                        stop("Native observation freshness exceeded 50ms after read; bracket=\(bracket)s"); return
                    case .discard: discardedObservationCount += 1; continue
                    case .accept: break
                    }
                } else if bracket > PhoneObservationAdmission.maximumBracket {
                    discardedObservationCount += 1; continue
                }
                let observedAt = (before + after) / 2
                observedSources[index] = source; observedPlaying[index] = playing
                observedTimes[index] = observedAt; observedBrackets[index] = bracket
                captured = true
                // Armed/pre-source reads advance diagnostic evidence only. They must
                // never refresh the started-source watchdog or qualify a future EOF.
                guard started, let start = scheduled else { continue }
                let expected = sourceAnchor + (observedAt - anchorTime) * anchorRate
                if observedAt >= start + 0.100 && PhoneCompletionGate.observedEnd(
                    tailAuthorized: tailAuthorized, predictedSource: expected,
                    lastObservedSource: lastObservedSources[index], priorObservationAge: observedAt - lastObservedAt[index],
                    observedSource: source, nativePlaying: playing) {
                    completedPlayers.insert(index); continue
                }
                if observedAt >= start + 0.100 && !playing { stop("Unexpected native playback end"); return }
                guard source.isFinite, abs(source - expected) <= 0.150 else {
                    stop("Native source position differs from trajectory by over 150ms"); return
                }
                lastObservedSources[index] = source; lastObservedAt[index] = observedAt
                if playing { freshActiveSources.append((index, source)) }
            }
        }
        if captured { observationSequence += 1 }
        guard controlsStillLive(expectedGeneration: ticket) else { return }
        let decisionAt = Self.now
        if let start = scheduled, decisionAt >= start {
            for index in players.indices where !completedPlayers.contains(index) {
                guard PhoneObservationAdmission.fresh(now: decisionAt, previous: lastObservedAt[index], start: start) else {
                    stop("Native observation freshness exceeded 50ms before output decision; track=\(index)"); return
                }
            }
            if completedPlayers.count == players.count { stop("Completed assigned finite tail"); return }
            if let active = freshActiveSources.first, !lightFrames.isEmpty {
                let source = active.1
                while lightIndex + 1 < lightFrames.count && lightFrames[lightIndex + 1].0 <= source { lightIndex += 1 }
                let level = lightFrames[lightIndex].0 <= source ? lightFrames[lightIndex].1 : 0
                do { try setLight(level) } catch { stop("Torch update failed"); return }
            }
        }
    }

    func sample() -> PhoneRenderSample {
        lock.lock(); defer { lock.unlock() }
        let requestedAt = Self.now
        if !stopped { _ = controlsStillLive(expectedGeneration: generation, checkRoute: false) }
        if !stopped {
            // Repeated receipt/health polling performs no AVFoundation query and
            // cannot refresh source, capture time, sequence, or watchdog evidence.
            return PhoneRenderSample(phoneMonotonicSeconds: observedTimes.first.flatMap { $0 } ?? requestedAt,
                sourceSeconds: observedTimes.first.flatMap { $0 } == nil ? [] : observedSources, deviceClockSeconds: observedClocks,
                rates: observedRates, nativePlaying: observedPlaying,
                outputLatencySeconds: preparedOutputLatency, ioBufferDurationSeconds: preparedIOBufferDuration,
                scheduledPhoneSeconds: scheduled, stopped: false, reason: reason,
                maximumObservationBracketSeconds: maximumObservationBracket,
                lastObservationBracketSeconds: observedBrackets, discardedObservationCount: discardedObservationCount,
                diagnosticReadDurationSeconds: Self.now - requestedAt,
                sourceObservationAgeSeconds: observedTimes.map { $0.map { max(0, requestedAt - $0) } },
                sourceObservationTimesSeconds: observedTimes, observationSequence: observationSequence,
                observationGeneration: generation, readRequestedAtSeconds: requestedAt, sampleKind: observedTimes.first.flatMap { $0 } == nil ? "no-native-observation" : "cached-watchdog-native",
                maximumRouteQueryDurationSeconds: maximumRouteQueryDuration,
                maximumNativeGetterDurationSeconds: maximumNativeGetterDuration,
                maximumTickDurationSeconds: maximumTickDuration, routeQueryCount: routeQueryCount,
                completedTrackIndices: completedPlayers.sorted(), sessionMetadataCapturedAtSeconds: sessionMetadataCapturedAt,
                slowestNativeGetter: slowestNativeGetter, slowestNativeComponent: slowestNativeComponent,
                slowestNativeGetterEndedAtSeconds: slowestNativeGetterEndedAt,
                rateObservationTimesSeconds: observedRateTimes,
                deviceClockObservationTimesSeconds: observedClockTimes, preparedComponents: components,
                resourceStorage: "verified-original-heap-data", preparedResourceBytes: playerData.reduce(0) { $0 + $1.count })
        }
        // Confirm actual post-STOP player state. These stopped observations cannot
        // restart output or replace an active generation's watchdog evidence.
        var sources: [Double] = [], clocks: [Double] = [], rates: [Float] = [], playing: [Bool] = []
        var times: [Double?] = [], brackets: [Double] = []
        var rateTimes: [Double?] = [], clockTimes: [Double?] = []
        for player in players {
            let before = Self.now
            sources.append(player.currentTime)
            let clockBefore = Self.now; clocks.append(player.deviceCurrentTime); clockTimes.append((clockBefore + Self.now) / 2)
            let rateBefore = Self.now; rates.append(player.rate); rateTimes.append((rateBefore + Self.now) / 2)
            playing.append(player.isPlaying)
            let after = Self.now; times.append((before + after) / 2); brackets.append(after - before)
        }
        return PhoneRenderSample(phoneMonotonicSeconds: times.first.flatMap { $0 } ?? requestedAt,
            sourceSeconds: sources, deviceClockSeconds: clocks, rates: rates, nativePlaying: playing,
            outputLatencySeconds: preparedOutputLatency, ioBufferDurationSeconds: preparedIOBufferDuration,
            scheduledPhoneSeconds: scheduled, stopped: true, reason: reason,
            maximumObservationBracketSeconds: maximumObservationBracket,
            lastObservationBracketSeconds: brackets, discardedObservationCount: discardedObservationCount,
            diagnosticReadDurationSeconds: Self.now - requestedAt,
            sourceObservationAgeSeconds: times.map { $0.map { max(0, Self.now - $0) } },
            sourceObservationTimesSeconds: times, observationSequence: observationSequence,
            observationGeneration: generation, readRequestedAtSeconds: requestedAt, sampleKind: "direct-stopped-native",
            maximumRouteQueryDurationSeconds: maximumRouteQueryDuration,
            maximumNativeGetterDurationSeconds: maximumNativeGetterDuration,
            maximumTickDurationSeconds: maximumTickDuration, routeQueryCount: routeQueryCount,
            sessionMetadataCapturedAtSeconds: sessionMetadataCapturedAt,
                slowestNativeGetter: slowestNativeGetter, slowestNativeComponent: slowestNativeComponent,
                slowestNativeGetterEndedAtSeconds: slowestNativeGetterEndedAt,
                rateObservationTimesSeconds: rateTimes,
                deviceClockObservationTimesSeconds: clockTimes, preparedComponents: components,
                resourceStorage: "verified-original-heap-data", preparedResourceBytes: playerData.reduce(0) { $0 + $1.count })
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "PhoneReceiver", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
