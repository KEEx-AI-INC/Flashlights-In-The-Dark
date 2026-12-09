import Foundation
import CryptoKit
#if !EXPLICIT_WRAPPER_TESTS
import AVFoundation
#endif

protocol PhonePerformanceLights: AnyObject {
    func prepare(resources: URL, assignment: FlockAssignment) throws
    func update(sourceSeconds: Double) throws
    func blackout() throws
}

/// Authored cue positions are in audio-source seconds, independent of tap tempo.
struct PhoneSourceLightPlan {
    let frames: [(Double, Double)]
    init(raw: [[Double]]) throws {
        guard !raw.isEmpty else { throw Self.error("Assigned light lane missing") }
        var previous = -1.0
        frames = try raw.map { frame in
            guard frame.count == 2, frame[0].isFinite, frame[1].isFinite,
                  frame[0] > previous, frame[0] >= 0,
                  frame[0] <= FlockTimelineContract.sourceEnd, (0...1).contains(frame[1]) else {
                throw Self.error("Invalid light frame")
            }
            previous = frame[0]
            return (frame[0], frame[1])
        }
    }
    static func load(resources: URL, assignment: FlockAssignment) throws -> Self? {
        guard assignment.lightsEnabled else { return nil }
        let spatial = assignment.lightRouting == "spatial-light-lanes-1"
        let file = spatial ? "assets/spatial_light_lanes.json" : "assets/beat_transport.json"
        let data = try Data(contentsOf: resources.appendingPathComponent(file), options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == assignment.lightPlanHash,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw error("Light plan hash mismatch")
        }
        let raw: [[Double]]?
        if spatial {
            raw = (json["lanes"] as? [[String: Any]])?.first { ($0["id"] as? String) == assignment.lightLane }?["frames"] as? [[Double]]
        } else {
            raw = (json["seats"] as? [String: [String: Any]])?[assignment.identity.seatID]?["lights"] as? [[Double]]
        }
        guard let raw else { throw error("Assigned light lane missing") }
        return try Self(raw: raw)
    }
    func level(at source: Double) -> Double {
        guard source.isFinite, source >= 0, source < FlockTimelineContract.sourceEnd else { return 0 }
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].0 <= source { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? 0 : frames[low - 1].1
    }
    private static func error(_ text: String) -> NSError { NSError(domain: "PhoneLights", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}

/// Single-slot hardware queue: a slow camera call cannot block native audio
/// observations or accumulate stale flashes. STOP fences pending work then waits
/// for a final blackout after any in-flight hardware call has returned.
final class PhoneLightCommandQueue {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "phone.torch.hardware", qos: .userInteractive)
    private let apply: (Double) throws -> Void
    private let clock: () -> Double
    private var generation: UInt64 = 0
    private var pending: (level: Double, time: Double, generation: UInt64)?
    private var draining = false
    private var failure: Error?
    private var lastApplied: Double? // hardware queue only
    init(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         apply: @escaping (Double) throws -> Void) { self.clock = clock; self.apply = apply }
    func request(_ level: Double) throws {
        lock.lock()
        if let failure { lock.unlock(); throw failure }
        pending = (level, clock(), generation)
        let start = !draining
        draining = true
        lock.unlock()
        if start { queue.async { [self] in drain() } }
    }
    private func drain() {
        while true {
            lock.lock()
            guard let command = pending else { draining = false; lock.unlock(); return }
            pending = nil
            let current = command.generation == generation
            lock.unlock()
            if !current { continue }
            do {
                let age = clock() - command.time
                let target = age >= 0 && age <= 0.050 ? command.level : 0
                if target != lastApplied { try apply(target); lastApplied = target }
            } catch {
                lock.lock(); failure = error; pending = nil; lock.unlock()
                try? apply(0); lastApplied = nil
            }
        }
    }
    func blackout() throws {
        lock.lock(); generation &+= 1; pending = nil; lock.unlock()
        var result: Error?
        queue.sync { do { try apply(0); lastApplied = 0 } catch { lastApplied = nil; result = error } }
        lock.lock(); failure = result; lock.unlock()
        if let result { throw result }
    }
}

#if !EXPLICIT_WRAPPER_TESTS
private final class PhoneTorchOutput: PhonePerformanceLights {
    private var plan: PhoneSourceLightPlan?
    private let commands = PhoneLightCommandQueue { next in
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
            if next == 0 { return }
            throw NSError(domain: "PhoneLights", code: 3, userInfo: [NSLocalizedDescriptionKey: "Torch unavailable"])
        }
        guard next == 0 || (device.isTorchAvailable && AVCaptureDevice.authorizationStatus(for: .video) == .authorized) else {
            throw NSError(domain: "PhoneLights", code: 4, userInfo: [NSLocalizedDescriptionKey: "Torch permission or availability lost"])
        }
        try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
        if next == 0 { device.torchMode = .off }
        else { try device.setTorchModeOn(level: min(Float(max(0.01, next)), AVCaptureDevice.maxAvailableTorchLevel)) }
    }
    func prepare(resources: URL, assignment: FlockAssignment) throws {
        try blackout()
        let candidate = try PhoneSourceLightPlan.load(resources: resources, assignment: assignment)
        if candidate != nil {
            let camera = AVCaptureDevice.default(for: .video)
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  camera?.hasTorch == true, camera?.isTorchAvailable == true else {
                throw NSError(domain: "PhoneLights", code: 2, userInfo: [NSLocalizedDescriptionKey: "Assigned lights require Camera permission and an available torch"])
            }
        }
        plan = candidate
    }
    func update(sourceSeconds: Double) throws {
        let next = plan?.level(at: sourceSeconds) ?? 0
        // Refresh the latest target on each fresh presented sample. The queue is
        // bounded and coalesces pending observations while hardware is busy.
        try commands.request(next)
    }
    func blackout() throws { plan = nil; try commands.blackout() }
}
#endif

// Internal seams exercise this wrapper with a controlled clock/native peer.
// They do not add a receiver factory or alter the production rendering protocol.
protocol PhoneExplicitCancellation: AnyObject {
    var generation: UInt64 { get }
    var hasPendingStop: Bool { get }
    func beginStop()
    func finishStop()
}
protocol PhoneExplicitCore: AnyObject {
    func prepare(_ urls: [URL], gains: [NSNumber], master: Double) throws
    func renewLease(_ lease: Double, deadline: Double)
    func schedule(at: Double, rate: Double) throws
    func enqueueRate(_ rate: Double, at: Double) throws
    func authorizeTail()
    func snapshot() -> [String: Any]
    func stop()
    func shutdown()
}
struct PhoneExplicitAssets {
    let components: [String]
    let urls: [URL]
    let gains: [NSNumber]
    let master: Double
}
#if !EXPLICIT_WRAPPER_TESTS
extension LTCallbackCancellation: PhoneExplicitCancellation {}
private final class PhoneExplicitNativeCore: PhoneExplicitCore {
    private let native: LTExplicitStretchEngine
    init(cancellation: LTCallbackCancellation) {
        native = LTExplicitStretchEngine(cancellation: cancellation, configuration: .shortWindow)
    }
    func prepare(_ urls: [URL], gains: [NSNumber], master: Double) throws { try native.prepare(urls, gains: gains, master: master) }
    func renewLease(_ lease: Double, deadline: Double) { native.renewLease(lease, deadline: deadline) }
    func schedule(at: Double, rate: Double) throws { try native.schedule(at: at, rate: rate) }
    func enqueueRate(_ rate: Double, at: Double) throws { try native.enqueueRate(rate, at: at) }
    func authorizeTail() { native.authorizeTail() }
    func snapshot() -> [String: Any] { native.snapshot() }
    func stop() { native.stop() }
    func shutdown() { native.shutdown() }
}
#endif

/// Candidate explicit-count adapter. READY requires the pinned program-coordinate
/// contract and live native authority; waveform/acoustic timing is separate.
final class PhoneExplicitRenderer: PhoneRendering {
    private struct Segment { let time: Double, source: Double, rate: Double }
    private struct Endpoint {
        let time: Double, frame: Double, captured: Double, sequence: UInt64, generation: UInt64, active: Bool
        var source: Double { frame / 48_000 }
    }
    private let lock = NSRecursiveLock()
    private let cancellation: PhoneExplicitCancellation
    private let makeCore: () -> PhoneExplicitCore
    private let now: () -> Double
    private let wait: (Double) -> Void
    private let routeIsSpeaker: () -> Bool
    private let configureSession: () throws -> Void
    private let loadAssets: (URL, FlockAssignment) throws -> PhoneExplicitAssets
    private let lights: PhonePerformanceLights?
    private let automaticPolling: Bool
    private let queue = DispatchQueue(label: "phone.explicit.diagnostic.controls", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var core: PhoneExplicitCore?
    private var assignment: FlockAssignment?
    private var components: [String] = []
    private var generation: UInt64 = 0, preparedCancellation: UInt64 = 0, nativeGeneration: UInt64 = 0
    private var stopped = true
    private var reason = "Phone audio is not prepared"
    private var scheduled: Double?
    private var lease = 0.0, deadline = 0.0
    private var segments: [Segment] = []
    private var lastEndpointSequence: UInt64 = 0, lastEndpointTime = 0.0, lastEndpointSource = 0.0
    private var uniqueEndpoints: UInt64 = 0
    private var maximumEndpointAge = 0.0, maximumPhaseDifference = 0.0
    private var cachedEndpoint: (raw: [String: Any], endpoint: Endpoint)?
    private static let freshness = 0.050
    private static let preparationWait = 1.0

#if !EXPLICIT_WRAPPER_TESTS
    convenience init() {
        let cancellation = LTCallbackCancellation()
        self.init(cancellation: cancellation, makeCore: { PhoneExplicitNativeCore(cancellation: cancellation) },
            now: { LTExplicitStretchEngine.hostTimeSeconds() }, wait: { Thread.sleep(forTimeInterval: $0) },
            routeIsSpeaker: {
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
                return outputs.count == 1 && outputs.first?.portType == .builtInSpeaker
            }, configureSession: {
                let session = AVAudioSession.sharedInstance()
                // Legacy playback has already relinquished output. Request the
                // hardware preferences while inactive, then measure after activation.
                try session.setActive(false)
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setPreferredSampleRate(48_000)
                try session.setPreferredIOBufferDuration(256.0 / 48_000)
                try session.setActive(true)
                // Preferences are not proof: native preparation still requires
                // measured 48kHz, supported IO quantum and the speaker route.
            }, loadAssets: Self.verifiedAssets, automaticPolling: true, lights: PhoneTorchOutput())
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                if name == AVAudioSession.routeChangeNotification {
                    guard let self, !self.routeIsSpeaker() else { return }
                }
                if name == AVAudioSession.interruptionNotification,
                   (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) != AVAudioSession.InterruptionType.began.rawValue { return }
                self?.stop("Audio connection changed. Prepare again.")
            })
        }
    }
#endif
    init(cancellation: PhoneExplicitCancellation, makeCore: @escaping () -> PhoneExplicitCore,
         now: @escaping () -> Double, wait: @escaping (Double) -> Void,
         routeIsSpeaker: @escaping () -> Bool, configureSession: @escaping () throws -> Void,
         loadAssets: @escaping (URL, FlockAssignment) throws -> PhoneExplicitAssets, automaticPolling: Bool = false, lights: PhonePerformanceLights? = nil) {
        self.cancellation = cancellation; self.makeCore = makeCore; self.now = now; self.wait = wait
        self.routeIsSpeaker = routeIsSpeaker; self.configureSession = configureSession
        self.loadAssets = loadAssets; self.automaticPolling = automaticPolling; self.lights = lights
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver); timer?.cancel(); core?.shutdown(); try? lights?.blackout() }
    func reservation() -> UInt64 { cancellation.generation }
    func configure(_ assignment: FlockAssignment) throws {
        try assignment.validate()
        stop("Assignment changed. Prepare phone audio again.")
        lock.lock(); defer { lock.unlock() }; self.assignment = assignment
    }
    func setMix(_ levels: FlockMixerLevels) throws {
        try levels.validate()
        lock.lock(); defer { lock.unlock() }
        guard let prior = assignment else { throw Self.failure("Choose an assigned part before changing the mix") }
        let updated = FlockAssignment(identity: prior.identity, primerLane: prior.primerLane, primerBank: prior.primerBank,
            electronicsRoute: prior.electronicsRoute, contentManifestSHA256: prior.contentManifestSHA256, mix: levels,
            lightsEnabled: prior.lightsEnabled, lightRouting: prior.lightRouting, lightLane: prior.lightLane, lightPlanHash: prior.lightPlanHash,
            audioOffsetMs: prior.audioOffsetMs, lightOffsetMs: prior.lightOffsetMs)
        try updated.validate()
        guard levels != prior.mix else { return }
        stop("Mix changed. Prepare phone audio again.")
        assignment = updated
    }
    func stop(_ why: String) {
        cancellation.beginStop() // Native intent precedes any potentially held Swift lock.
        lock.lock(); defer { lock.unlock(); cancellation.finishStop() }
        core?.stop(); generation &+= 1; stopped = true; reason = why
        do { try lights?.blackout() } catch { reason += "; torch blackout unverified" }
        timer?.cancel(); timer = nil; segments.removeAll(); cachedEndpoint = nil
    }
    func prepare(resources: URL, reservation: UInt64) throws {
        lock.lock()
        guard reservation == cancellation.generation, !cancellation.hasPendingStop else { lock.unlock(); throw Self.failure("Phone preparation was cancelled") }
        generation &+= 1; let ticket = generation, selected = assignment, old = core
        core = nil; stopped = true; reason = "Preparing phone audio silently"
        timer?.cancel(); timer = nil; scheduled = nil; segments.removeAll(); components = []; cachedEndpoint = nil
        lock.unlock()
        old?.stop(); old?.shutdown()
        var prepared: PhoneExplicitCore?
        do {
            guard let selected else { throw Self.failure("An assigned part is required") }
            guard !selected.lightsEnabled || lights != nil else { throw Self.failure("Light output is unavailable") }
            lock.lock()
            do {
                try preparationIntent(ticket: ticket, reservation: reservation)
                try lights?.prepare(resources: resources, assignment: selected)
                try preparationIntent(ticket: ticket, reservation: reservation)
                lock.unlock()
            } catch { lock.unlock(); throw error }
            try configureSession()
            let assets = try loadAssets(resources, selected)
            try preparationIntent(ticket: ticket, reservation: reservation)
            let candidate = makeCore(); prepared = candidate
            try candidate.prepare(assets.urls, gains: assets.gains, master: assets.master)
            try preparationIntent(ticket: ticket, reservation: reservation)
            let expires = now() + 180, waitUntil = now() + Self.preparationWait
            candidate.renewLease(expires, deadline: expires)
            // A new RemoteIO object has no useful past boundary synchronously.
            // Wait outside the wrapper lock, with a finite clock and iteration bound.
            for _ in 0..<501 {
                try preparationIntent(ticket: ticket, reservation: reservation)
                let raw = candidate.snapshot()
                if let code = Self.integer(raw, "failureCode"), code != 0 { throw Self.failure(Self.nativeReason(code)) }
                let route = routeIsSpeaker() // A route getter may deliver STOP synchronously.
                try preparationIntent(ticket: ticket, reservation: reservation)
                let checkedAt = now()
                guard checkedAt < waitUntil, checkedAt < expires, route else { throw Self.failure("Phone audio could not confirm a fresh speaker output") }
                if let native = Self.unsigned(raw, "controlGeneration"), native > 0,
                   Self.controlsAllow(raw, now: checkedAt, generation: native, reservation: reservation),
                   let endpoint = Self.endpoint(raw, now: checkedAt, generation: native, reservation: reservation), !endpoint.active {
                    lock.lock(); defer { lock.unlock() }
                    guard ticket == generation, reservation == cancellation.generation, !cancellation.hasPendingStop,
                          now() < waitUntil, now() - endpoint.time <= Self.freshness else { throw Self.failure("Phone preparation was cancelled or became stale") }
                    core = candidate; prepared = nil; components = assets.components
                    nativeGeneration = native; preparedCancellation = reservation
                    lease = expires; deadline = expires; stopped = false
                    reason = "Phone audio prepared. Waiting for the conductor."
                    lastEndpointSequence = 0; lastEndpointTime = 0; lastEndpointSource = 0
                    uniqueEndpoints = 0; maximumEndpointAge = 0; maximumPhaseDifference = 0
                    cachedEndpoint = (raw, endpoint)
                    if automaticPolling {
                        let timer = DispatchSource.makeTimerSource(queue: queue)
                        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                        timer.setEventHandler { [weak self] in self?.poll() }; self.timer = timer; timer.resume()
                    }
                    return
                }
                wait(min(0.002, max(0, waitUntil - now())))
            }
            throw Self.failure("Phone audio did not provide a fresh output position in time")
        } catch {
            prepared?.stop(); prepared?.shutdown()
            lock.lock(); if ticket == generation { stop(error.localizedDescription) }; lock.unlock()
            throw error
        }
    }
    private func preparationIntent(ticket: UInt64, reservation: UInt64) throws {
        lock.lock(); defer { lock.unlock() }
        guard ticket == generation, reservation == cancellation.generation, !cancellation.hasPendingStop else { throw Self.failure("Phone preparation was cancelled") }
    }
    func renew(lease: Double, originalDeadline: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard lease.isFinite, originalDeadline.isFinite, lease > now(), lease <= originalDeadline,
              scheduled == nil || originalDeadline == deadline, let core else { throw Self.failure("Invalid phone playback lease") }
        core.renewLease(lease, deadline: originalDeadline)
        self.lease = lease; deadline = originalDeadline
        try requireLive()
    }
    func schedule(sourceZeroAt: Double, rate: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard scheduled == nil, sourceZeroAt.isFinite, sourceZeroAt > now() + 0.100, sourceZeroAt < lease,
              Self.allowedRate(rate), let core else { throw Self.failure("Invalid phone playback start") }
        do { try core.schedule(at: sourceZeroAt, rate: rate) }
        catch { stop("Phone audio could not accept the start"); throw error }
        try requireLive()
        scheduled = sourceZeroAt; segments = [Segment(time: sourceZeroAt, source: 0, rate: rate)]
        reason = "Phone audio scheduled"
    }
    func enqueue(rate: Double, at: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard scheduled != nil, at.isFinite, at - now() >= FlockWireContract.minimumSchedulingLeadSeconds + 0.010,
              Self.allowedRate(rate), let last = segments.last, at > last.time, segments.count < 8192,
              let core else { throw Self.failure("Tempo update arrived too late or out of order") }
        let source = expectedSource(at: at)
        do { try core.enqueueRate(rate, at: at) }
        catch { try requireLive(); throw error }
        try requireLive()
        segments.append(Segment(time: at, source: source, rate: rate))
    }
    func authorizeTail() {
        lock.lock(); defer { lock.unlock() }
        do { try requireLive(); core?.authorizeTail(); try requireLive() } catch { return }
    }
    private func requireLive() throws {
        guard !stopped else { throw Self.failure(reason) }
        let ticket = generation
        guard preparedCancellation == cancellation.generation, !cancellation.hasPendingStop else {
            stop("Phone playback was cancelled"); throw Self.failure(reason)
        }
        let beforeRoute = core?.snapshot() ?? [:]
        guard preparedCancellation == cancellation.generation, !cancellation.hasPendingStop else {
            stop("Phone playback was cancelled"); throw Self.failure(reason)
        }
        if let code = Self.integer(beforeRoute, "failureCode"), code != 0 {
            stopForNativeFailure(code, raw: beforeRoute); throw Self.failure(reason)
        }
        let route = routeIsSpeaker()
        guard !stopped, ticket == generation, preparedCancellation == cancellation.generation, !cancellation.hasPendingStop,
              now() < lease, now() < deadline, route else {
            if !stopped { stop("Phone audio connection or playback authorization ended") }
            throw Self.failure(reason)
        }
        let raw = core?.snapshot() ?? [:]
        guard !stopped, ticket == generation, preparedCancellation == cancellation.generation, !cancellation.hasPendingStop,
              now() < lease, now() < deadline else {
            if !stopped { stop("Phone playback authorization changed during the check") }; throw Self.failure(reason)
        }
        if let code = Self.integer(raw, "failureCode"), code != 0 { stopForNativeFailure(code, raw: raw); throw Self.failure(reason) }
        guard Self.controlsAllow(raw, now: now(), generation: nativeGeneration, reservation: preparedCancellation) else {
            stop("Phone audio output changed. Prepare again."); throw Self.failure(reason)
        }
    }
    private func expectedSource(at time: Double) -> Double {
        guard let segment = segments.last(where: { $0.time <= time }) else { return 0 }
        return min(FlockTimelineContract.sourceEnd, segment.source + max(0, time - segment.time) * segment.rate)
    }
    private func observeLocked() -> ([String: Any], Endpoint?) {
        var raw = core?.snapshot() ?? [:]
        guard !stopped else { return (raw, nil) }
        guard preparedCancellation == cancellation.generation, !cancellation.hasPendingStop else {
            stop("Phone playback was cancelled"); return (raw, nil)
        }
        // Native failure invalidates THIS sample, without waiting for the timer.
        if let code = Self.integer(raw, "failureCode"), code != 0 {
            raw = stopForNativeFailure(code, raw: raw); return (raw, nil)
        }
        do { try requireLive() } catch { return (raw, nil) }
        // Route queries/controls can take time or synchronously stop the run.
        // Take another native snapshot and validate its generation after them.
        raw = core?.snapshot() ?? [:]
        guard !stopped, preparedCancellation == cancellation.generation, !cancellation.hasPendingStop else {
            if !stopped { stop("Phone playback was cancelled") }; return (raw, nil)
        }
        if let code = Self.integer(raw, "failureCode"), code != 0 {
            raw = stopForNativeFailure(code, raw: raw); return (raw, nil)
        }
        let checkedAt = now()
        guard !stopped, preparedCancellation == cancellation.generation, !cancellation.hasPendingStop,
              checkedAt < lease, checkedAt < deadline,
              Self.controlsAllow(raw, now: checkedAt, generation: nativeGeneration, reservation: preparedCancellation) else {
            stop("Phone playback authorization is no longer current"); return (raw, nil)
        }
        let endpoint: Endpoint
        if let observed = Self.endpoint(raw, now: checkedAt, generation: nativeGeneration, reservation: preparedCancellation) {
            endpoint = observed
            raw["wrapperUsedCachedEndpoint"] = false
        } else if raw["valid"] as? Bool == false,
                  raw["snapshotKind"] as? String == "control-only-contention", let cached = cachedEndpoint,
                  cached.endpoint.generation == nativeGeneration, cached.endpoint.time <= checkedAt,
                  checkedAt - cached.endpoint.time <= Self.freshness {
            endpoint = cached.endpoint
            // Keep source/time/sequence/capture untouched. Only current authority
            // fields replace prior controls; this remains visibly a cached read.
            var retained = cached.raw
            retained.merge(raw) { _, fresh in fresh }
            retained["wrapperUsedCachedEndpoint"] = true
            raw = retained
        } else {
            if scheduled == nil { stop("Phone playback position unavailable during preparation") }
            else { reason = "Audio continues · waiting for a fresh position" }
            return (raw, nil)
        }
        if endpoint.sequence < lastEndpointSequence || endpoint.time < lastEndpointTime || endpoint.source + 1.0 / 48000 < lastEndpointSource {
            stop("Phone playback position moved backwards"); return (raw, nil)
        }
        if endpoint.sequence == lastEndpointSequence && (endpoint.time != lastEndpointTime || endpoint.source != lastEndpointSource) {
            stop("Phone playback observation changed without a new output endpoint"); return (raw, nil)
        }
        if let scheduled, endpoint.time >= scheduled {
            let difference = abs(endpoint.source - expectedSource(at: endpoint.time))
            maximumPhaseDifference = max(maximumPhaseDifference, difference)
            // The native callback remains authoritative. Phase disagreement is
            // corrected from fresh controller references rather than silencing audio.

            reason = raw["completionPendingPresentation"] as? Bool == true ? "Finishing the phone audio tail" : "Following the conductor"
        }
        // Use the fresh, actually presented audio-source endpoint; neither the
        // conductor's tap estimate nor a free-running wall timer triggers lights.
        if let scheduled, endpoint.active, endpoint.time >= scheduled {
            do {
                try lights?.update(sourceSeconds: endpoint.source)
                try requireLive()
            } catch {
                if !stopped { stop("Torch update failed: " + error.localizedDescription) }
                return (raw, nil)
            }
        }
        maximumEndpointAge = max(maximumEndpointAge, checkedAt - endpoint.time)
        if endpoint.sequence != lastEndpointSequence { uniqueEndpoints &+= 1 }
        lastEndpointSequence = endpoint.sequence; lastEndpointTime = endpoint.time; lastEndpointSource = endpoint.source
        if raw["wrapperUsedCachedEndpoint"] as? Bool != true { cachedEndpoint = (raw, endpoint) }
        return (raw, endpoint)
    }
    func poll() { lock.lock(); defer { lock.unlock() }; _ = observeLocked() }
    func sample() -> PhoneRenderSample {
        lock.lock(); defer { lock.unlock() }
        let requested = now(); var (raw, endpoint) = observeLocked()
        raw["wrapperUniquePresentedEndpoints"] = uniqueEndpoints
        raw["wrapperMaximumEndpointAgeSeconds"] = maximumEndpointAge
        raw["wrapperMaximumProgramPhaseDifferenceSeconds"] = maximumPhaseDifference
        raw["wrapperMetricScope"] = "Actual past output endpoint versus accepted program at that endpoint time; repeated reads are not new observations"
        raw["wrapperProgramCoordinateContract"] = PhoneProgramCoordinateEvidence.version
        raw["wrapperClockDomain"] = "shared native host clock; no fitted offset"
        // Invalid numeric native evidence is a rejected observation, not a reason
        // to invoke NSJSONSerialization's Objective-C exception path.
        var evidence = JSONSerialization.isValidJSONObject(raw)
            ? (try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
            : "{\"wrapperReadyEligible\":false,\"evidenceInvalid\":true}"
        // Serialization can take time. Re-read current atomic native authority
        // afterward, even when the original copy was coherent. Keep the selected
        // endpoint unchanged; never substitute the newest processing position.
        if !stopped {
            let finalControl = core?.snapshot() ?? [:]
            let controlAt = now()
            if preparedCancellation != cancellation.generation || cancellation.hasPendingStop {
                stop("Phone playback was cancelled during the read"); endpoint = nil
            } else if let code = Self.integer(finalControl, "failureCode"), code != 0 {
                raw = stopForNativeFailure(code, raw: finalControl); endpoint = nil
                evidence = JSONSerialization.isValidJSONObject(raw)
                    ? (try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } : nil
            } else if !Self.controlsAllow(finalControl, now: controlAt, generation: nativeGeneration, reservation: preparedCancellation) {
                stop("Phone audio authorization changed during the read"); endpoint = nil
            } else {
                for key in ["failureCode", "controlStopped", "controlGeneration", "expectedCancellationGeneration", "cancellationGeneration",
                    "cancellationPendingStops", "readRequestedAtSeconds", "controlLeaseSeconds", "controlDeadlineSeconds", "nativeHostTickSeconds", "renderSampleRate"] {
                    raw[key] = finalControl[key]
                }
            }
        }
        let completedAt = now()
        if let observed = endpoint, (stopped || preparedCancellation != cancellation.generation || cancellation.hasPendingStop ||
            completedAt >= lease || completedAt >= deadline || completedAt - observed.time > Self.freshness) {
            if !stopped && (preparedCancellation != cancellation.generation || cancellation.hasPendingStop || completedAt >= lease || completedAt >= deadline) {
                stop("Phone playback authorization ended during the read")
            }
            endpoint = nil
        }
        let count = endpoint == nil ? 0 : components.count
        let programEvidence = endpoint.flatMap { Self.programEvidence(raw, endpoint: $0) }
        var sample = PhoneRenderSample(phoneMonotonicSeconds: endpoint?.time ?? 0,
            sourceSeconds: Array(repeating: endpoint?.source ?? 0, count: count), deviceClockSeconds: [], rates: [],
            nativePlaying: Array(repeating: endpoint?.active ?? false, count: count),
            outputLatencySeconds: Self.number(raw, "deviceOutputLatencySeconds") ?? 0,
            ioBufferDurationSeconds: Self.number(raw, "ioBufferDurationSeconds") ?? 0,
            scheduledPhoneSeconds: scheduled, stopped: stopped, reason: reason,
            maximumObservationBracketSeconds: 0, lastObservationBracketSeconds: [],
            diagnosticReadDurationSeconds: max(0, now() - requested),
            sourceObservationAgeSeconds: Array(repeating: endpoint.map { max(0, completedAt - $0.time) }, count: count),
            sourceObservationTimesSeconds: Array(repeating: endpoint?.time, count: count),
            observationSequence: endpoint?.sequence ?? 0, observationGeneration: endpoint?.generation ?? 0,
            readRequestedAtSeconds: requested, sampleKind: "explicit-past-output-program-endpoint",
            maximumTickDurationSeconds: Self.number(raw, "maximumCallbackWorkDurationSeconds") ?? 0,
            preparedComponents: components, resourceStorage: "original-hash-verified-decoded-PCM",
            preparedResourceBytes: Int(Self.number(raw, "decodedPCMBytes") ?? 0), timingAdmissible: false, callbackEvidenceJSON: evidence,
            programCoordinateEvidence: programEvidence)
        sample.timingAdmissible = programEvidence?.validatedUncertainty(at: now(), sample: sample) != nil
        if !stopped && (preparedCancellation != cancellation.generation || cancellation.hasPendingStop) {
            stop("Phone playback was cancelled during the read")
            return PhoneRenderSample(phoneMonotonicSeconds: 0, sourceSeconds: [], deviceClockSeconds: [], rates: [], nativePlaying: [],
                outputLatencySeconds: sample.outputLatencySeconds, ioBufferDurationSeconds: sample.ioBufferDurationSeconds,
                scheduledPhoneSeconds: scheduled, stopped: true, reason: reason, timingAdmissible: false, callbackEvidenceJSON: evidence)
        }
        return sample
    }
    private static func programEvidence(_ raw: [String: Any], endpoint: Endpoint) -> PhoneProgramCoordinateEvidence? {
        guard raw["engineKind"] as? String == "signalsmith-explicit-count-diagnostic", raw["splitComputation"] as? Bool == false,
              let sampleRate = number(raw, "renderSampleRate"), let total = unsigned(raw, "decodedFramesPerTrack"),
              let block = integer(raw, "blockFrames"), let interval = integer(raw, "intervalFrames"),
              let inputLatency = integer(raw, "inputLatencyFrames"), let outputLatency = integer(raw, "outputLatencyFrames"),
              let quantum = integer(raw, "configuredIOFrames"), [256, 480].contains(quantum),
              let ioDuration = number(raw, "ioBufferDurationSeconds"), abs(ioDuration - Double(quantum) / 48_000) <= 1e-9,
              let tick = number(raw, "nativeHostTickSeconds"), let checked = number(raw, "readRequestedAtSeconds"),
              let authority = unsigned(raw, "controlGeneration"), let expected = unsigned(raw, "expectedCancellationGeneration"),
              let actual = unsigned(raw, "cancellationGeneration"), let pending = unsigned(raw, "cancellationPendingStops"),
              let controlStopped = raw["controlStopped"] as? Bool, let code = integer(raw, "failureCode"),
              let lease = number(raw, "controlLeaseSeconds"), let deadline = number(raw, "controlDeadlineSeconds") else { return nil }
        return PhoneProgramCoordinateEvidence(sampleRate: sampleRate, sourceFrameCount: total, blockFrames: block,
            intervalFrames: interval, inputLatencyFrames: inputLatency, outputLatencyFrames: outputLatency, outputQuantumFrames: quantum,
            nativeTickSeconds: tick, sourceFrame: endpoint.frame, endpointHostSeconds: endpoint.time,
            endpointCapturedAtSeconds: endpoint.captured, endpointSequence: endpoint.sequence, endpointGeneration: endpoint.generation,
            authorityCheckedAtSeconds: checked, authorityGeneration: authority, expectedCancellationGeneration: expected,
            cancellationGeneration: actual, pendingStops: pending, controlStopped: controlStopped, nativeFailureCode: code,
            leaseSeconds: lease, deadlineSeconds: deadline)
    }
    private static func endpoint(_ raw: [String: Any], now: Double, generation: UInt64, reservation: UInt64) -> Endpoint? {
        guard raw["valid"] as? Bool == true, raw["controlStopped"] as? Bool == false,
              integer(raw, "failureCode") == 0, unsigned(raw, "generation") == generation,
              unsigned(raw, "controlGeneration") == generation, unsigned(raw, "presentedBoundaryGeneration") == generation,
              unsigned(raw, "expectedCancellationGeneration") == reservation, unsigned(raw, "cancellationGeneration") == reservation,
              raw["presentedBoundaryValid"] as? Bool == true,
              let time = number(raw, "presentedAtSeconds"), time > 0, time <= now, now - time <= freshness,
              let capture = number(raw, "presentedBoundaryCaptureSeconds"), capture > 0, capture <= now, capture <= time,
              let observed = number(raw, "capturedAtSeconds"), observed > 0, observed <= now, now - observed <= freshness,
              let frame = number(raw, "presentedSourceFrame"), frame >= 0, frame / 48000 <= FlockTimelineContract.sourceEnd + 1.0 / 48000,
              let sequence = unsigned(raw, "presentedBoundarySequence"), sequence > 0,
              let active = raw["presentedBoundaryActive"] as? Bool else { return nil }
        return Endpoint(time: time, frame: frame, captured: capture, sequence: sequence, generation: generation, active: active)
    }
    private static func controlsAllow(_ raw: [String: Any], now: Double, generation: UInt64, reservation: UInt64) -> Bool {
        guard now.isFinite, raw["controlStopped"] as? Bool == false, integer(raw, "failureCode") == 0,
              unsigned(raw, "controlGeneration") == generation,
              unsigned(raw, "expectedCancellationGeneration") == reservation,
              unsigned(raw, "cancellationGeneration") == reservation,
              unsigned(raw, "cancellationPendingStops") == 0,
              let observed = number(raw, "readRequestedAtSeconds"), observed > 0, observed <= now, now - observed <= 0.010,
              let lease = number(raw, "controlLeaseSeconds"), let deadline = number(raw, "controlDeadlineSeconds"),
              now < lease, now < deadline else { return false }
        return true
    }
    private static func number(_ raw: [String: Any], _ key: String) -> Double? {
        guard let value = (raw[key] as? NSNumber)?.doubleValue, value.isFinite else { return nil }; return value
    }
    private static func integer(_ raw: [String: Any], _ key: String) -> Int? {
        guard let value = number(raw, key), value >= 0, value < Double(Int.max), value.rounded() == value else { return nil }; return Int(value)
    }
    private static func unsigned(_ raw: [String: Any], _ key: String) -> UInt64? {
        guard let value = number(raw, key), value >= 0, value < Double(UInt64.max), value.rounded() == value else { return nil }; return UInt64(value)
    }
    private static func allowedRate(_ rate: Double) -> Bool { rate.isFinite && (FlockTimelineContract.minimumRate...FlockTimelineContract.maximumRate).contains(rate) }
    private static func nativeReason(_ code: Int) -> String {
        code == 11 ? "Phone audio stopped; completion confirmation is unavailable" : "Phone audio stopped safely (native code \(code)). Prepare again."
    }
    @discardableResult private func stopForNativeFailure(_ code: Int, raw initial: [String: Any]) -> [String: Any] {
        var raw = initial
        if code == 11 {
            // Native completion may precede a coherent final Observation copy.
            // At most two extra cheap copies; no waiting or invented silence.
            for attempt in 0..<3 {
                guard preparedCancellation == cancellation.generation, !cancellation.hasPendingStop else {
                    stop("Phone playback was cancelled"); return raw
                }
                if Self.completed(raw, now: now(), generation: nativeGeneration, reservation: preparedCancellation) {
                    stop("Completed assigned finite tail"); return raw
                }
                if attempt < 2 { raw = core?.snapshot() ?? [:] }
            }
        }
        stop(Self.nativeReason(code)); return raw
    }
    private static func completed(_ raw: [String: Any], now: Double, generation: UInt64, reservation: UInt64) -> Bool {
        guard raw["valid"] as? Bool == true, integer(raw, "failureCode") == 11, integer(raw, "observedFailureCode") == 11,
              raw["controlStopped"] as? Bool == true, unsigned(raw, "controlGeneration") == generation,
              unsigned(raw, "generation") == generation, unsigned(raw, "observedStoppedGeneration") == generation,
              unsigned(raw, "expectedCancellationGeneration") == reservation, unsigned(raw, "cancellationGeneration") == reservation,
              unsigned(raw, "cancellationPendingStops") == 0, raw["algorithmDrainProven"] as? Bool == true,
              raw["completionPendingPresentation"] as? Bool == true,
              let quantum = integer(raw, "configuredIOFrames"), [256, 480].contains(quantum),
              let ioDuration = number(raw, "ioBufferDurationSeconds"), abs(ioDuration - Double(quantum) / 48_000) <= 1e-9,
              integer(raw, "finalReturnedQuantumFrames") == quantum, number(raw, "finalReturnedPreMasterPeak") == 0,
              let end = number(raw, "finalReturnedPresentationEndSeconds"), end > 0,
              let presented = number(raw, "completionPresentationObservedAtSeconds"), presented >= end, presented <= now,
              let zeroFrames = unsigned(raw, "wholePostEOFZeroInputFrames"), integer(raw, "blockFrames") == 2304, zeroFrames >= 4608,
              unsigned(raw, "decodedFramesPerTrack") == 21_208_534, unsigned(raw, "sourceFrames") == 21_208_534 else { return false }
        return true
    }
    private static func failure(_ text: String) -> NSError { NSError(domain: "PhoneExplicitDiagnostic", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    private static func verifiedAssets(resources: URL, assignment: FlockAssignment) throws -> PhoneExplicitAssets {
        func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let bytes = try Data(contentsOf: resources.appendingPathComponent("assets/live_tap_manifest.json"))
        guard hash(bytes) == assignment.contentManifestSHA256,
              let manifest = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let electronics = manifest["electronics"] as? [String: [String: Any]],
              let primers = manifest["primers"] as? [String: [String: [String: Any]]],
              let stems = manifest["stems"] as? [String: [String: Any]] else { throw failure("Assigned audio manifest could not be verified") }
        var selected: [(String, [String: Any]?, Double)] = []
        if assignment.electronicsRoute != "off" { selected.append(("electronics", electronics[assignment.electronicsRoute], assignment.mix.electronics)) }
        // The pinned manifest intentionally has no primer for some Shadow lanes.
        if let primer = primers[assignment.primerLane]?[assignment.primerBank] { selected.append(("primers", primer, assignment.mix.primers)) }
        selected += [("cantamus", stems[assignment.primerLane], assignment.mix.cantamus), ("metronome", stems["metronome"], assignment.mix.metronome),
            ("reference", stems["reference"], assignment.mix.reference)]
        selected = selected.filter { $0.2 > 0 } // Master mute must not prune selected components.
        if selected.isEmpty { selected = [("clock", stems["metronome"], 0)] }
        var urls: [URL] = [], gains: [NSNumber] = []
        for (_, resource, gain) in selected {
            guard let resource, let file = resource["file"] as? String, let digest = resource["sha256"] as? String,
                  !file.hasPrefix("/"), !file.split(separator: "/").contains(".."),
                  (resource["sourceOriginSeconds"] as? Double) == 0 else { throw failure("An assigned original audio resource is missing") }
            let url = resources.appendingPathComponent(file)
            guard hash(try Data(contentsOf: url, options: .mappedIfSafe)) == digest else { throw failure("An assigned audio resource failed verification") }
            urls.append(url); gains.append(NSNumber(value: gain))
        }
        return PhoneExplicitAssets(components: selected.map { $0.0 }, urls: urls, gains: gains, master: assignment.mix.master)
    }
}
