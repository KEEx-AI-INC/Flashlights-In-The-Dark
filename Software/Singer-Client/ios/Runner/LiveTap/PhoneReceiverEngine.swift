import Foundation
import Network

/// One silent attempt for each strictly newer PREPARE in this admission.
/// STOP consumes pending work; clock refreshes cannot retry a failed attempt.
struct PhoneAutomaticPreparationGate {
    private(set) var highestEpoch: UInt64 = 0
    private var pending = false
    mutating func offer(epoch: UInt64) -> Bool {
        guard epoch > highestEpoch else { return false }
        highestEpoch = epoch; pending = true; return true
    }
    mutating func cancel() { pending = false }
    mutating func take(qualified: Bool) -> Bool {
        guard qualified, pending else { return false }
        pending = false; return true
    }
}

/// Reject an imprecise refresh without extending the existing clock authority.
/// Malformed exchanges, expiry and clock jumps still fail closed. Rejected
/// samples never refresh the retained timestamp or create initial authority.
enum PhoneClockRefreshPolicy {
    static func canRetainPrevious(ping: FlockClockPing, pong: FlockClockPong,
                                  receivedAt t3: Double, previous: FlockClockCalibration?, rejected: Int) -> Bool {
        guard rejected >= 0, previous?.hostInterval(atReceiverSeconds: t3) != nil else { return false }
        let t0 = ping.receiverSentSeconds, t1 = pong.hostReceivedSeconds, t2 = pong.hostSentSeconds
        guard ping.id == pong.id, pong.receiverSentSeconds == t0,
              [t0,t1,t2,t3].allSatisfy({ $0.isFinite && $0 >= 0 }),
              t3 >= t0, t2 >= t1, t3 - t0 <= 1.050 else { return false }
        let low = t0 - t1, high = t3 - t2
        guard let previous, high >= low,
              (high - low) / 2 + 0.0001 > FlockTimelineContract.maximumClockUncertainty else { return false }
        let priorLow = previous.receiverMinusHostSeconds - previous.uncertaintySeconds
        let priorHigh = previous.receiverMinusHostSeconds + previous.uncertaintySeconds
        // Even an imprecise probe must be compatible with retained authority.
        return low - 0.0001 <= priorHigh && high + 0.0001 >= priorLow
    }
}

/// At most three well-formed acquisition samples; never grants clock authority.
struct PhoneClockAcquisition {
    private(set) var rejected = 0
    private var interval: ClosedRange<Double>?
    private var cancelled = false
    mutating func cancel() { cancelled = true }
    private static func bounds(_ ping: FlockClockPing, _ pong: FlockClockPong, _ t3: Double) -> ClosedRange<Double>? {
        let t0 = ping.receiverSentSeconds, t1 = pong.hostReceivedSeconds, t2 = pong.hostSentSeconds
        guard ping.id == pong.id, pong.receiverSentSeconds == t0,
              [t0,t1,t2,t3].allSatisfy({ $0.isFinite && $0 >= 0 }),
              t3 >= t0, t2 >= t1, t3 - t0 <= 0.250 else { return nil }
        let low = t0 - t1, high = t3 - t2
        guard high >= low else { return nil }
        return (low - 0.0001)...(high + 0.0001)
    }
    static func impreciseUncertainty(ping: FlockClockPing, pong: FlockClockPong, at time: Double) -> Double? {
        guard let b = bounds(ping,pong,time) else { return nil }
        let uncertainty = (b.upperBound-b.lowerBound)/2
        return uncertainty > FlockTimelineContract.maximumClockUncertainty ? uncertainty : nil
    }
    private func compatible(_ next: ClosedRange<Double>) -> Bool {
        interval.map { $0.overlaps(next) } ?? true
    }
    mutating func retry(ping: FlockClockPing, pong: FlockClockPong, at time: Double) -> Bool {
        guard !cancelled, rejected < 2, let next = Self.bounds(ping,pong,time), compatible(next),
              (next.upperBound-next.lowerBound)/2 > FlockTimelineContract.maximumClockUncertainty else { return false }
        if let prior = interval { interval = max(prior.lowerBound,next.lowerBound)...min(prior.upperBound,next.upperBound) }
        else { interval = next }
        rejected += 1; return true
    }
    func accepts(ping: FlockClockPing, pong: FlockClockPong, at time: Double) -> Bool {
        guard !cancelled, let next = Self.bounds(ping,pong,time) else { return false }
        return compatible(next)
    }
}

/// Queue-confined, bounded numeric diagnostics. Probe ordinals are local counters,
/// never wire UUIDs, performer identities, addresses or payloads.
struct PhoneTimingDiagnostics {
    private(set) var count = 0
    private var origin: Double?
    private var normalCount = 0
    private var terminalCount = 0
    private var markedTruncation = false
    let sink: (String) -> Void
    private static let allowed: Set<String> = ["ping-created", "ping-timeout-retry", "ping-deadline-expired", "ping-locally-processed", "ping-send-error", "ping-submit", "pong-pending-cleared", "pong-received", "prepare-begin", "prepare-end", "prepare-pending-at-entry", "prepare-pending-at-exit", "queue-heartbeat", "receive-callback", "renderer-sample-slow", "terminal-failure", "terminal-stop", "ready-gate", "ready-submit", "ready-locally-processed", "ready-send-error", "receipt-submit", "receipt-locally-processed", "receipt-send-error"]
    mutating func record(_ event: String, at: Double, probe: Int = 0, duration: Double = 0, queued: Int = 0, outcome: Int = 0) {
        guard Self.allowed.contains(event), at.isFinite, at >= 0,
              duration.isFinite, duration >= 0, probe >= 0, queued >= 0, outcome >= 0 else { return }
        if origin == nil { origin = at }
        guard let origin, at >= origin else { return }
        let terminal = ["ping-deadline-expired", "ping-send-error", "terminal-failure", "terminal-stop"].contains(event)
        if terminal {
            guard terminalCount < 31 else { return }
            terminalCount += 1
        } else {
            guard normalCount < 480 else {
                if !markedTruncation {
                    markedTruncation = true; count += 1
                    sink("LIVE_TAP_TIMING event=normal-budget-truncated elapsed=\(at-origin) probe=\(probe) duration=0")
                }
                return
            }
            normalCount += 1
        }
        count += 1
        sink("LIVE_TAP_TIMING event=\(event) elapsed=\(at-origin) probe=\(probe) duration=\(duration) queued=\(queued) outcome=\(outcome)")
    }
}

/// Numeric diagnostic outcomes only; not wire protocol or readiness authority.
enum PhoneReadyGateOutcome: Int {
    case missingState = 0, expiredClock = 1, stoppedSample = 2
    case invalidNativeUncertainty = 3, staleGeneration = 4, sendRejected = 5, submitted = 6
}

/// Internal re-preparation stops old outputs but is not a terminal user STOP.
enum PhoneMonitorLatchPolicy {
    static func terminal(invalidateControl: Bool, cancelPreparation: Bool) -> Bool {
        invalidateControl || cancelPreparation
    }
}

final class PhoneReceiverEngine {
    private let queue = DispatchQueue(label: "phone.bench.connection", qos: .userInteractive)
    private let renderer: PhoneRendering
    private let resources: URL
    private let admission: FlockAdmissionOffer
    private let port: UInt16
    private let clock: () -> Double
    private let terminalDiagnosticSender: ((NWConnection, Data, @escaping () -> Void) -> Void)?
    private var timing: PhoneTimingDiagnostics
    private var probeOrdinal = 0
    private var lastQueueTick = 0.0
    private var lastQueueHeartbeat = 0.0
    private let controlLock = NSRecursiveLock()
    private var controlGeneration: UInt64 = 0
    private var retired = false
    private var preparationGate = PhoneAutomaticPreparationGate()
    private var preparationGeneration: UInt64 = 0
    init(renderer: PhoneRendering, resources: URL, admission: FlockAdmissionOffer,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         diagnosticSink: ((String) -> Void)? = nil,
         terminalDiagnosticSender: ((NWConnection, Data, @escaping () -> Void) -> Void)? = nil) {
        self.renderer = renderer; self.resources = resources; self.admission = admission; self.port = admission.port
        self.clock = clock
        self.terminalDiagnosticSender = terminalDiagnosticSender
        self.timing = PhoneTimingDiagnostics(sink: diagnosticSink ?? { print($0) })
    }
    private var connection: NWConnection?
    private var lastPathDiagnostic: Data?
    private var pathDiagnosticCount = 0
    private var decoder = FlockFrameDecoder()
    private var receiver = FlockTimelineReceiver(expectedPurpose: FlockTimelineContract.nativeBenchPurpose)
    private var planner = PhoneTrajectoryPlanner()
    private var calibration: FlockClockCalibration?
    private var acquisition = PhoneClockAcquisition()
    private var terminalFailure = false
    private var pendingPingGeneration: UInt64 = 0
    private var pendingPing: FlockClockPing?
    private var rejectedClockRefreshes = 0
    private var retiredClockProbeIDs: [UUID] = []
    private var offer: FlockPrepare?
    private var hello = false
    private var timer: DispatchSourceTimer?
    private var lastPing = 0.0
    private var lastReceipt = 0.0
    private var queuedSends = 0
    private var bridgeUncertainty: Double?
    private var nativeDeadline: Double?
    private var completed = false
    private var reconnectHost: String?
    private var nextReconnectAt = 0.0
    private var reconnectDelay = 0.5
    private var continuityActive: Bool { planner.started && !receiver.stopped && !completed && !terminalFailure }
    private func networkInterrupted(_ why: String) {
        guard continuityActive else { fail(why); return }
        let old = connection; connection = nil; old?.cancel()
        hello = false; pendingPing = nil; queuedSends = 0; decoder = FlockFrameDecoder()
        nextReconnectAt = now + reconnectDelay; reconnectDelay = min(5, reconnectDelay * 2)
        status("Keeping audio playing · reconnecting to conductor")
    }
    private func reconnectIfNeeded() {
        guard continuityActive, connection == nil, let host = reconnectHost, now >= nextReconnectAt else { return }
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        attach(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp)))
    }
    var onStatus: ((String) -> Void)?
    enum MonitorPhase: String { case connected, preparing, ready, scheduled, playing, tail, completed, held }
    var onMonitor: (([String: Any]) -> Void)?
    private var monitorSequence = 0
    private var lastPositionMonitor = 0.0
    private func monitor(_ phase: MonitorPhase, sample: PhoneRenderSample? = nil) {
        monitorSequence += 1
        var observation: [String: Any] = ["phase": phase.rawValue,
            "sequence": monitorSequence, "session": admission.sessionID.uuidString,
            "offer": admission.offerID.uuidString]
        if let sample, let source = sample.sourceSeconds.first {
            observation["sourceSeconds"] = source
            observation["sampleAgeSeconds"] = max(0, now - sample.phoneMonotonicSeconds)
        }
        if let offer {
            observation["run"] = offer.runID.uuidString
            observation["epoch"] = offer.epoch
        }
        DispatchQueue.main.async { [weak self] in self?.onMonitor?(observation) }
    }
#if PHONE_RECEIVER_TESTS
    private var readinessRaceProbe: (() -> Void)?
    func installReadinessRaceProbe(_ probe: @escaping () -> Void) {
        queue.async { self.readinessRaceProbe = probe }
    }
    // Inject only the completion state; actual finite native completion remains
    // a physical/audio acceptance gate, separate from this restart regression.
    func terminalConnectionClosedForTesting() -> Bool { queue.sync { connection == nil } }
    func injectCompletedStateForTesting() {
        queue.async { self.completed = true; self.receiver.stop("Completed assigned finite tail"); self.renderer.stop("Completed assigned finite tail") }
    }
#endif
    private func timedSample() -> PhoneRenderSample {
        let before = ProcessInfo.processInfo.systemUptime
        let sample = renderer.sample()
        let after = ProcessInfo.processInfo.systemUptime
        if after - before >= 0.020 {
            timing.record("renderer-sample-slow", at: after, probe: probeOrdinal, duration: after - before)
        }
        return sample
    }
    private var now: Double { clock() }
    private func resetConnectionState() {
        disconnect(); completed = false; receiver = FlockTimelineReceiver(expectedPurpose: FlockTimelineContract.nativeBenchPurpose)
        decoder = FlockFrameDecoder(); retiredClockProbeIDs = []; acquisition = PhoneClockAcquisition(); terminalFailure = false; calibration = nil; rejectedClockRefreshes = 0; offer = nil; hello = false
    }
    func close() {
        controlLock.lock(); retired = true; controlGeneration += 1; controlLock.unlock()
        renderer.stop("Connection closed")
        queue.async { [self] in latch("Connection closed", invalidateControl: false); disconnect() }
    }
    func connect(host: String) {
        stop("New connection requires new ARM")
        queue.async { [self] in
            resetConnectionState(); reconnectHost = host; reconnectDelay = 0.5
            let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
            attach(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp)))
        }
    }

    private func attach(_ socket: NWConnection) {
        connection = socket; lastPathDiagnostic = nil; pathDiagnosticCount = 0
        socket.pathUpdateHandler = { [weak self, weak socket] path in
            guard let self, let socket, self.connection === socket else { return }
            self.recordConnectionPath(path)
        }
        socket.stateUpdateHandler = { [weak self, weak socket] state in
            guard let self, let socket, self.connection === socket else { return }
            switch state {
            case .ready:
                if let path = socket.currentPath { self.recordConnectionPath(path) }
                self.send(FlockWireMessage(kind: .hello, hello: FlockHello(peerID: UUID(), role: .receiver, identity: self.admission.identity, offerToken: self.admission.offerID)))
                self.read(socket); self.startTimer(); self.status("Connected; waiting for controller PREPARE")
            case .failed(let error): self.networkInterrupted("Connection failed: " + error.localizedDescription)
            case .cancelled: self.networkInterrupted("Connection lost")
            case .waiting(let error): self.networkInterrupted("Network waiting: " + error.localizedDescription)
            default: break
            }
        }
        socket.start(queue: queue)
    }
    /// Bounded transport evidence only. No addresses, peer identities or message
    /// payloads are logged, and path reporting does not change network policy.
    private func recordConnectionPath(_ path: NWPath) {
        let interfaces = path.availableInterfaces.prefix(8).map {
            ["name": String($0.name.prefix(64)), "type": String(describing: $0.type)]
        }.sorted { $0["name", default: ""] < $1["name", default: ""] }
        var evidence: [String: Any] = ["status": String(describing: path.status),
            "usesWiFi": path.usesInterfaceType(.wifi), "usesWiredEthernet": path.usesInterfaceType(.wiredEthernet),
            "usesCellular": path.usesInterfaceType(.cellular), "usesLoopback": path.usesInterfaceType(.loopback),
            "interfaces": interfaces]
        guard let signature = try? JSONSerialization.data(withJSONObject: evidence, options: .sortedKeys),
              signature != lastPathDiagnostic, pathDiagnosticCount < 8 else { return }
        lastPathDiagnostic = signature; pathDiagnosticCount += 1
        evidence["nativeHostSeconds"] = now
        evidence["pathObservation"] = pathDiagnosticCount
        if let bytes = try? JSONSerialization.data(withJSONObject: evidence, options: .sortedKeys) {
            print("LIVE_TAP_CONNECTION_PATH " + String(decoding: bytes, as: UTF8.self))
        }
    }
    func stop(_ reason: String) {
        // This lock never spans resource work. Publish cancellation first so
        // a queued preparation cannot take a post-STOP native reservation.
        controlLock.lock(); controlGeneration += 1; controlLock.unlock()
        renderer.stop(reason)
        queue.async { [self] in latch(reason, invalidateControl: false) }
    }
    // Retained for compatibility; normal singers never need to invoke this.
    func arm() { queue.async { [self] in prepareAutomaticallyIfQualified() } }
    private func prepareAutomaticallyIfQualified() {
        controlLock.lock()
        guard !retired, preparationGeneration == controlGeneration,
              hello, let offer, let calibration,
              preparationGate.take(qualified: calibration.hostInterval(atReceiverSeconds: now) != nil) else { controlLock.unlock(); return }
        let invocation = controlGeneration
        let reservation = renderer.reservation()
        controlLock.unlock()
        // Consume the attempt before any resource work. A failure cannot retry
        // on subsequent pongs or timer ticks.
        do {
            guard let assignment = offer.assignment, assignment.identity == admission.identity else { throw failure("Assignment does not match admitted phone") }
            let preparationStartedAt = now
            timing.record("prepare-begin", at: preparationStartedAt, probe: probeOrdinal)
            if let pendingPing {
                timing.record("prepare-pending-at-entry", at: preparationStartedAt,
                    probe: probeOrdinal, duration: max(0, preparationStartedAt - pendingPing.receiverSentSeconds))
            }
            do {
                defer {
                    let finishedAt = now
                    timing.record("prepare-end", at: finishedAt, probe: probeOrdinal,
                        duration: max(0, finishedAt - preparationStartedAt))
                    if let pendingPing {
                        timing.record("prepare-pending-at-exit", at: finishedAt,
                            probe: probeOrdinal, duration: max(0, finishedAt - pendingPing.receiverSentSeconds))
                    }
                }
                try renderer.prepare(resources: resources, reservation: reservation)
            }
            controlLock.lock(); let current = invocation == controlGeneration && !retired; controlLock.unlock()
            guard current else { renderer.stop("Preparation cancelled by STOP"); return }
            let sample = timedSample()
            guard let uncertainty = sample.readyNativeUncertainty(at: now), uncertainty <= 0.010,
                  receiver.prepare(sessionID: offer.sessionID, runID: offer.runID, epoch: offer.epoch, atReceiverSeconds: now) else { throw failure("Preparation failed; request a fresh conductor run") }
            bridgeUncertainty = uncertainty; nativeDeadline = nil; planner.reset()
            if sendReady(expectedGeneration: invocation) {
                controlLock.lock(); defer { controlLock.unlock() }
                if invocation == controlGeneration && !retired && !receiver.stopped {
                    monitor(.ready)
                    status("Ready silently. Waiting for the conductor to start.")
                }
            }
        } catch { fail(error.localizedDescription) }
    }
    private func read(_ socket: NWConnection) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: FlockWireContract.maximumFrameBytes + 4) { [weak self, weak socket] data, _, complete, error in
            guard let self, let socket, self.connection === socket else { return }
            self.timing.record("receive-callback", at: self.now, probe: self.probeOrdinal)
            do {
                if let data { for message in try self.decoder.append(data) { try self.handle(message) } }
                if complete || error != nil { self.networkInterrupted("Network stream ended"); return }
                self.read(socket)
            } catch {
                if self.observeCompletion() { self.read(socket) }
                else { self.fail((error as? FlockTimelineError)?.description ?? error.localizedDescription) }
            }
        }
    }
    private func handle(_ message: FlockWireMessage) throws {
        guard !terminalFailure else { return }
        if let stop = message.stop {
            if stop.sessionID == nil || (stop.sessionID == offer?.sessionID && stop.runID == offer?.runID && stop.epoch == offer?.epoch) { latch("Controller STOP: " + stop.reason) }
            return
        }
        if let greeting = message.hello {
            guard greeting.role == .controller, !hello, greeting.identity == admission.identity, greeting.offerToken == admission.offerID else { throw failure("Invalid or repeated peer hello") }
            hello = true; reconnectDelay = 0.5; if !planner.started { monitor(.connected) }; ping(); return
        }
        guard hello else { throw failure("Peer hello required") }
        if let pong = message.clockPong {
            // A timed-out probe no longer owns calibration. Its delayed reply
            // must not cancel or satisfy a newer exchange.
            if retiredClockProbeIDs.contains(pong.id) { return }
            guard let ping = pendingPing else { throw failure("Unsolicited clock pong") }
            controlLock.lock(); let currentProbe = pendingPingGeneration == controlGeneration && !retired; controlLock.unlock()
            guard currentProbe else { throw failure("Clock exchange cancelled by STOP or session turnover") }
            let receivedAt = now
            timing.record("pong-received", at: receivedAt, probe: probeOrdinal, duration: receivedAt - ping.receiverSentSeconds)
            let measured: FlockClockCalibration
            do {
                measured = try FlockClockProbe.calibration(ping: ping, pong: pong, receivedAtReceiverSeconds: receivedAt)
            } catch {
                let rtt = receivedAt - ping.receiverSentSeconds
                let uncertainty = (receivedAt - pong.hostSentSeconds - ping.receiverSentSeconds + pong.hostReceivedSeconds) / 2 + 0.0001
                print("LIVE_TAP_CLOCK_REJECT rttSeconds=\(rtt) uncertaintySeconds=\(uncertainty) priorAgeSeconds=\(calibration.map { receivedAt - $0.measuredAtReceiverSeconds } ?? -1)")
                if continuityActive {
                    pendingPing = nil
                    status("Keeping audio playing · waiting for a clearer clock reference")
                    return
                }
                if PhoneClockRefreshPolicy.canRetainPrevious(ping: ping, pong: pong, receivedAt: receivedAt,
                                                            previous: calibration, rejected: rejectedClockRefreshes) {
                    pendingPing = nil; rejectedClockRefreshes += 1
                    // Do not publish READY or change the retained timestamp/uncertainty.
                    status("Imprecise clock refresh rejected; current calibration remains within its original deadline")
                    return
                }
                if calibration == nil, acquisition.retry(ping: ping, pong: pong, at: receivedAt) {
                    pendingPing = nil
                    status(String(format: "NOT READY: clock uncertainty %.3f ms exceeds %.3f ms; acquisition retry %d/2", uncertainty * 1000, FlockTimelineContract.maximumClockUncertainty * 1000, acquisition.rejected))
                    return
                }
                if let uncertainty = PhoneClockAcquisition.impreciseUncertainty(ping: ping, pong: pong, at: receivedAt) {
                    let qualification: String
                    if calibration == nil {
                        qualification = acquisition.accepts(ping: ping, pong: pong, at: receivedAt)
                            ? "acquisition retry budget exhausted" : "acquisition cancelled or clock intervals disagree"
                    } else if calibration?.hostInterval(atReceiverSeconds: receivedAt) == nil {
                        qualification = "prior calibration expired or future dated"
                    } else {
                        qualification = "refresh rejection budget exhausted or clock intervals disagree"
                    }
                    throw failure(String(format: "Clock uncertainty %.3f ms exceeds %.3f ms; %@", uncertainty * 1000, FlockTimelineContract.maximumClockUncertainty * 1000, qualification))
                }
                throw error
            }
            if calibration == nil, !acquisition.accepts(ping: ping, pong: pong, at: receivedAt) {
                throw failure("Acquisition clock intervals disagree or acquisition cancelled")
            }
            pendingPing = nil; rejectedClockRefreshes = 0
            timing.record("pong-pending-cleared", at: now, probe: probeOrdinal)
            // Reject a jump while armed rather than moving the scheduled renderer underneath audio.
            if !continuityActive, !receiver.stopped, let prior = calibration,
               abs(prior.receiverMinusHostSeconds - measured.receiverMinusHostSeconds) > prior.uncertaintySeconds + measured.uncertaintySeconds { throw failure("Measured clock intervals disagree") }
            calibration = measured
            prepareAutomaticallyIfQualified()
            if !receiver.stopped { sendReady() }
            return
        }
        if let prepare = message.prepare {
            controlLock.lock(); let active = !retired; let pendingGeneration = controlGeneration; controlLock.unlock()
            guard active else { throw failure("Retired admission") }
            guard preparationGate.offer(epoch: prepare.epoch) else { throw failure("Stale or repeated PREPARE") }
            // A fresh epoch may follow finite completion; never let completion
            // swallow the new offer. Replay rejection precedes all native work.
            latch("New conductor preparation", preserveQualification: true, invalidateControl: false, cancelPreparation: false)
            guard prepare.sessionID == admission.sessionID, let assignment = prepare.assignment,
                  assignment.identity == admission.identity else { throw failure("PREPARE admission mismatch") }
            try assignment.validate()
            try renderer.configure(assignment)
            offer = prepare; preparationGeneration = pendingGeneration
            monitor(.preparing)
            status("Preparing silently for the conductor")
            prepareAutomaticallyIfQualified(); return
        }
        if observeCompletion() { return }
        if let envelope = message.trajectory {
            guard envelope.sessionID == offer?.sessionID, envelope.runID == offer?.runID, envelope.epoch == offer?.epoch else { return }
            guard let calibration else { throw failure("No measured clock") }
            let admission = receiver.receive(envelope, atReceiverSeconds: now, calibration: calibration)
            switch admission {
            case .accepted:
                if envelope.phase == .tail || planner.started { renderer.authorizeTail() }
                // Conservative uncertainty subtracts from all output deadlines.
                let offset = calibration.receiverMinusHostSeconds - calibration.uncertaintySeconds
                if nativeDeadline == nil { nativeDeadline = envelope.runDeadlineHostSeconds + offset }
                try renderer.renew(lease: nativeDeadline!,
                                   originalDeadline: nativeDeadline!)
                let position = timedSample()
                for command in try planner.continuityCommands(envelope, calibration: calibration, phoneNow: now,
                    source: position.sourceSeconds.first, sampledAt: position.sourceObservationTimesSeconds.first ?? nil) {
                    switch command {
                    case .start(let at, let rate):
                        try renderer.schedule(sourceZeroAt: at, rate: rate)
                        receiver.continuesThroughNetworkLoss = true
                        renderer.authorizeTail()
                        monitor(.scheduled)
                    case .rate(let at, let rate):
                        do { try renderer.enqueue(rate: rate, at: at) }
                        catch {
                            if renderer.sample().stopped { throw error }
                            status("Audio continues · waiting for the next usable tempo reference")
                        }
                    }
                }
            case .stopped: latch(receiver.reason)
            case .duplicate, .ignoredStale: break
            case .rejected(let why): throw failure(why)
            }
            return
        }
        throw failure("Unexpected receiver-side message")
    }
    private func startTimer() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(10))
        source.setEventHandler { [weak self] in self?.tick() }; timer = source; source.resume()
    }
    @discardableResult private func observeCompletion() -> Bool {
        if completed { return true }
        let sample = timedSample()
        guard sample.stopped, sample.reason == "Completed assigned finite tail", (receiver.lastEnvelope?.phase == .tail || receiver.continuesThroughNetworkLoss) else { return false }
        completed = true
        receiver.stop("Completed assigned finite tail"); planner.reset()
        receipt() // Terminal completion must reach the controller before its next lease renewal.
        monitor(.completed)
        status("Completed assigned finite tail")
        return true
    }
    private func tick() {
        guard !terminalFailure else { return }
        let now = self.now
        let gap = lastQueueTick == 0 ? 0 : now - lastQueueTick
        lastQueueTick = now
        if now - lastQueueHeartbeat >= 1 || gap >= 0.100 {
            lastQueueHeartbeat = now
            timing.record("queue-heartbeat", at: now, probe: probeOrdinal, duration: gap)
        }
        observeCompletion()
        reconnectIfNeeded()
        if hello, now - lastPing > 1 { ping() }
        if !receiver.stopped, let calibration {
            receiver.tick(atReceiverSeconds: now, calibration: calibration)
            if receiver.stopped { latch(receiver.reason) }
            else if timedSample().stopped { latch(timedSample().reason) }
        }
        if hello, now - lastReceipt > 0.250 { lastReceipt = now; receipt() }
        if !completed, !receiver.stopped, now - lastPositionMonitor >= 0.050 {
            lastPositionMonitor = now
            let sample = timedSample()
            if !sample.stopped, sample.nativePlaying.contains(true),
               sample.readyNativeUncertainty(at: self.now) != nil {
                monitor(receiver.lastEnvelope?.phase == .tail ? .tail : .playing, sample: sample)
            }
        }
    }
    private func ping() {
        guard pendingPing == nil else {
            if now - lastPing > 1 {
                let expiredAt = now, expiredAge = max(0, now - lastPing)
                if (continuityActive || PhoneClockTimeoutPolicy.canRetry(previous: calibration, at: expiredAt, rejected: rejectedClockRefreshes)),
                   let expired = pendingPing {
                    retiredClockProbeIDs.append(expired.id)
                    if retiredClockProbeIDs.count > 8 { retiredClockProbeIDs.removeFirst() }
                    pendingPing = nil; rejectedClockRefreshes += 1
                    status("Clock probe delayed; retrying within the existing calibration deadline")
                    timing.record("ping-timeout-retry", at: expiredAt, probe: probeOrdinal, duration: expiredAge)
                    ping()
                } else {
                    fail("Clock response expired")
                    timing.record("ping-deadline-expired", at: expiredAt, probe: probeOrdinal, duration: expiredAge)
                }
            }; return
        }
        guard !terminalFailure else { return }
        controlLock.lock(); pendingPingGeneration = controlGeneration; controlLock.unlock()
        lastPing = now; probeOrdinal += 1
        timing.record("ping-created", at: lastPing, probe: probeOrdinal)
        let ping = FlockClockPing(id: UUID(), receiverSentSeconds: lastPing); pendingPing = ping
        send(FlockWireMessage(kind: .clockPing, clockPing: ping))
    }
    @discardableResult private func sendReady(expectedGeneration: UInt64? = nil) -> Bool {
        var gateOutcome = PhoneReadyGateOutcome.missingState
        var readySubmission: (at: Double, queued: Int)?
        // Registered before the unlock defer: all synchronous sinks run after unlock.
        defer {
            if let readySubmission { timing.record("ready-submit", at: readySubmission.at, probe: probeOrdinal, queued: readySubmission.queued) }
            timing.record("ready-gate", at: now, probe: probeOrdinal, queued: queuedSends, outcome: gateOutcome.rawValue)
        }
        guard !receiver.stopped, let offer, let calibration else { return false }
        guard calibration.hostInterval(atReceiverSeconds: now) != nil else {
            if !continuityActive { latch("Clock qualification expired before readiness") }; gateOutcome = .expiredClock; return false
        }
        let sample = timedSample()
        if sample.stopped {
            if !observeCompletion() { latch("Native readiness lost") }
            gateOutcome = .stoppedSample; return false
        }
        guard let uncertainty = sample.readyNativeUncertainty(at: now), uncertainty <= 0.010 else { if !continuityActive { latch("Native readiness lost") }; gateOutcome = .invalidNativeUncertainty; return false }
#if PHONE_RECEIVER_TESTS
        let probe = readinessRaceProbe; readinessRaceProbe = nil; probe?()
#endif
        controlLock.lock(); defer { controlLock.unlock() }
        guard !retired, (expectedGeneration ?? preparationGeneration) == controlGeneration else { gateOutcome = .staleGeneration; return false }
        bridgeUncertainty = uncertainty
        let submitted = send(FlockWireMessage(kind: .ready, ready: FlockReady(sessionID: offer.sessionID, runID: offer.runID, epoch: offer.epoch, prepared: true, receiverMinusHostSeconds: calibration.receiverMinusHostSeconds, clockUncertaintySeconds: calibration.uncertaintySeconds, clockMeasuredAtReceiverSeconds: calibration.measuredAtReceiverSeconds, nativeBridgeUncertaintySeconds: bridgeUncertainty!, detail: "Assigned pinned resources; built-in speaker; scoped mixer; native preparation only", assignment: offer.assignment)), submission: { at, queued in readySubmission = (at, queued) })
        gateOutcome = submitted ? .submitted : .sendRejected
        return submitted
    }
    private func receipt() {
        let sample = timedSample()
        let primary = sample.sourceSeconds.indices.first { !sample.completedTrackIndices.contains($0) }
        let capturedAt = primary.flatMap { index in
            sample.sourceObservationTimesSeconds.indices.contains(index) ? sample.sourceObservationTimesSeconds[index] : nil
        } ?? sample.phoneMonotonicSeconds
        let predicted = calibration.flatMap { receiver.predictedSource(atReceiverSeconds: capturedAt, calibration: $0) }.map { ($0.lowerBound + $0.upperBound) / 2 }
        let packet = FlockReceipt(state: sample.stopped && sample.reason == "Completed assigned finite tail" ? "completed" : receiver.stopped ? "stopped" : "armed", receiverSeconds: capturedAt, sessionID: offer?.sessionID, runID: offer?.runID, epoch: offer?.epoch, deviceID: admission.identity.deviceID, sequence: receiver.lastEnvelope?.sequence, revision: receiver.lastEnvelope?.segments.last?.revision, sourceSeconds: primary.map { sample.sourceSeconds[$0] }, predictedSourceSeconds: predicted, applicationDeltaSeconds: nil, nativeBridgeUncertaintySeconds: bridgeUncertainty, outputLatencySeconds: sample.outputLatencySeconds, stopped: sample.stopped, detail: String(sample.reason.prefix(220)))
        send(FlockWireMessage(kind: .receipt, receipt: packet))
    }
    @discardableResult private func send(_ message: FlockWireMessage, submission: ((Double, Int) -> Void)? = nil) -> Bool {
        guard let socket = connection else { return false }
        do {
            guard queuedSends < FlockWireContract.maximumQueuedFrames else { throw failure("Send backpressure exceeded") }
            let data = try message.framed(); queuedSends += 1
            let probe = message.kind == .clockPing ? probeOrdinal : 0
            if probe > 0 { timing.record("ping-submit", at: now, probe: probe) }
            let diagnosticKind = message.kind == .ready ? "ready" : message.kind == .receipt ? "receipt" : nil
            let submittedAt = now
            let submittedQueueCount = queuedSends
            socket.send(content: data, completion: .contentProcessed { [weak self, weak socket] error in
                guard let self, let socket, self.connection === socket else { return }
                self.queuedSends -= 1
                if error != nil { self.networkInterrupted("Network send failed") }
                if let diagnosticKind {
                    self.timing.record(diagnosticKind + (error == nil ? "-locally-processed" : "-send-error"), at: self.now, probe: self.probeOrdinal, queued: self.queuedSends, outcome: error == nil ? 0 : 1)
                }
                if probe > 0 { self.timing.record(error == nil ? "ping-locally-processed" : "ping-send-error", at: self.now, probe: probe) }
            })
            submission?(submittedAt, submittedQueueCount) // Numeric capture only; no sink under the READY lock.
            if message.kind == .receipt { timing.record("receipt-submit", at: submittedAt, probe: probeOrdinal, queued: submittedQueueCount) }
            return true
        } catch { networkInterrupted(error.localizedDescription); return false }
    }
    private func latch(_ why: String, preserveQualification: Bool = false, invalidateControl: Bool = true, cancelPreparation: Bool = true) {
        controlLock.lock()
        completed = false
        if cancelPreparation { preparationGate.cancel(); acquisition.cancel() }
        if invalidateControl { controlGeneration += 1 }
        renderer.stop(why); controlLock.unlock()
        receiver.stop(why); planner.reset()
        if PhoneMonitorLatchPolicy.terminal(invalidateControl: invalidateControl, cancelPreparation: cancelPreparation) {
            timing.record("terminal-stop", at: now, probe: probeOrdinal)
        }
        if hello && PhoneMonitorLatchPolicy.terminal(invalidateControl: invalidateControl, cancelPreparation: cancelPreparation) { monitor(.held) }; status("STOPPED: " + why)
    }
    private func fail(_ why: String) {
        guard !terminalFailure else { return }
        terminalFailure = true
        latch(why) // Output authority ends immediately, before diagnostic delivery.
        timing.record("terminal-failure", at: now, probe: probeOrdinal)
        timer?.cancel(); timer = nil
        guard hello, let socket = connection,
              let data = try? FlockWireMessage(kind: .stop, stop: FlockStop(reason: String(why.prefix(240)))).framed() else { disconnect(); return }
        // Best-effort terminal reason on the already-admitted connection. No
        // clock/lease extension: local STOP is latched throughout this drain.
        let delivered: () -> Void = { [weak self, weak socket] in
            guard let self, let socket, self.connection === socket else { return }
            self.disconnect()
        }
        if let terminalDiagnosticSender { terminalDiagnosticSender(socket, data, delivered) }
        else { socket.send(content: data, completion: .contentProcessed { _ in delivered() }) }
        queue.asyncAfter(deadline: .now() + 0.100) { [weak self, weak socket] in
            guard let self, let socket, self.connection === socket else { return }
            self.disconnect()
        }
    }
    private func disconnect() {
        let old = connection; connection = nil; old?.cancel(); timer?.cancel(); timer = nil
        queuedSends = 0; pendingPing = nil; calibration = nil; hello = false; offer = nil
    }
    private func status(_ text: String) { print("LIVE_TAP_STATUS at=\(now) " + String(text.prefix(240))); DispatchQueue.main.async { [weak self] in self?.onStatus?(text) } }
    private func failure(_ text: String) -> NSError { NSError(domain: "PhoneReceiver", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}
