import Foundation
import Combine
import OSLog

/// One admitted phone session. Discovery and identity are supplied by the existing OSC controller.
@MainActor final class FlockPhoneSession: ObservableObject {
    @Published var bindAddress = "0.0.0.0"
    let offer: FlockAdmissionOffer
    let assignment: FlockAssignment
    @Published var allowLAN = true
    @Published private(set) var status = "Not connected"
    @Published private(set) var peerVerified = false
    @Published private(set) var listening = false
    @Published private(set) var listenerReady = false
    @Published private(set) var prepared = false
    @Published private(set) var stopped = false
    @Published private(set) var latestReceipt: FlockReceipt?
    @Published private(set) var framesSent = 0
    @Published private(set) var latestReady: FlockReady?
    var onJointStop: (() -> Void)?
    private let transport = FlockTCPTransport()
    private let peerID = UUID()
    private var connectionEpoch = UUID()
    private var preparation: FlockPrepare?
    private var sequence: UInt64 = 0
    private var lastEnvelope: FlockTimelineEnvelope?
    private var latestCore: LocalPracticeController?
    private var preparingAt = 0.0
    private var lastReceiptAt = 0.0
    private var sentHello = false
    private var naturallyCompleted = false
    private var receiptAdmission = FlockReceiptAdmission()
    private let readinessLog = Logger(subsystem: "KEEx.AI.FlashlightsInTheDark", category: "LiveTapReadiness")
    private var readinessTraceCount = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(offer: FlockAdmissionOffer, assignment: FlockAssignment) {
        self.offer = offer; self.assignment = assignment
        transport.onFrame = { [weak self] bytes, receivedAt, epoch in
            Task { @MainActor in
                guard let self, self.connectionEpoch == epoch, self.listening else { return }
                self.receive(bytes, at: receivedAt)
            }
        }
        transport.onStatus = { [weak self] text, epoch in
            Task { @MainActor in
                guard let self, self.connectionEpoch == epoch, self.listening else { return }
                self.status = text
                if text.hasPrefix("Listening on") { self.listenerReady = true }
                // Receiver must prove the trusted OSC offer before we disclose its token.
                // A socket connection alone never earns a controller hello.
            }
        }
        transport.onFailure = { [weak self] reason, epoch in
            Task { @MainActor in
                guard let self, self.connectionEpoch == epoch, self.listening else { return }
                self.recoverConnection(reason)
            }
        }
    }
    private var nextConnectionAttempt = 0.0
    private var recovering = false
    private func recoverConnection(_ reason: String) {
        guard lastEnvelope != nil, (latestCore?.wallDeadline ?? 0) > now else { fault(reason); return }
        peerVerified = false; listenerReady = false; sentHello = false; recovering = true
        connectionEpoch = UUID(); nextConnectionAttempt = now + 0.5
        status = "Phone connection interrupted · its audio continues while reconnecting"
    }
    func listen() {
        guard !listening, bindAddress == "127.0.0.1" || allowLAN else { return }
        stopped = false; peerVerified = false; prepared = false; sentHello = false; listenerReady = false
        preparation = nil; latestReady = nil; lastEnvelope = nil; latestCore = nil; sequence = 0
        connectionEpoch = UUID(); receiptAdmission = FlockReceiptAdmission(); listening = true
        status = "Starting admitted phone listener"
        transport.listen(host: bindAddress, port: offer.port, eventEpoch: connectionEpoch)
    }
    func disconnect() {
        stop("Operator disconnect")
        // Closing the socket is itself a fail-stop signal to the receiver.
        transport.close(); listening = false; peerVerified = false; connectionEpoch = UUID()
        status = "Disconnected; explicit reconnect and fresh preparation required"
    }
    func preparePhone() {
        guard listening, peerVerified, !stopped, preparation == nil else { return }
        let p = FlockPrepare(sessionID: offer.sessionID, runID: UUID(), epoch: 1, assignment: assignment)
        preparation = p; preparingAt = now; prepared = false; sequence = 0
        send(.init(kind: .prepare, prepare: p))
        status = "PREPARE sent; waiting for automatic silent phone verification"
    }
    private func readyIsFresh(at time: Double) -> Bool {
        guard let r = latestReady, r.prepared else { return false }
        let receiverNow = time + r.receiverMinusHostSeconds
        let age = receiverNow - r.clockMeasuredAtReceiverSeconds
        return age >= -r.clockUncertaintySeconds && age <= FlockTimelineContract.maximumClockAge
    }
    func performanceReady(at time: Double) -> Bool {
        listening && peerVerified && preparation != nil && !stopped && prepared && readyIsFresh(at: time)
    }
    /// Invoked directly before the real native schedule, never from the shadow observer.
    func control(core: LocalPracticeController, output: LocalPracticeOutput, at time: Double) -> Bool {
        guard listening, preparation != nil else { return true } // Local-only operation remains possible.
        guard !stopped else { return !core.active }
        latestCore = core
        if output.locator != nil || output.tail {
            stop("Locator/tail joint scheduling unsupported; both outputs STOP")
            return false
        }
        guard lastEnvelope != nil || !core.active || (prepared && readyIsFresh(at: time)) else {
            stop("Phone not ready or calibrated at conductor start")
            return false
        }
        if lastEnvelope == nil, let rate = output.rate, let ready = latestReady {
            guard rate.effective - time >= FlockWireContract.minimumSchedulingLeadSeconds + ready.clockUncertaintySeconds + ready.nativeBridgeUncertaintySeconds else {
                stop("Rate revision lost remote scheduling lead"); return false
            }
        }
        if !peerVerified { return true }
        if output.start != nil || output.rate != nil || output.jointTail != nil { return publish(core, at: time) }
        return true
    }
    /// Lease refresh sends only the already-committed schedule. It never invents revisions.
    func refresh(core: LocalPracticeController, at time: Double) {
        guard listening, preparation != nil else { return }
        if naturallyCompleted { return }
        if recovering && time >= nextConnectionAttempt {
            nextConnectionAttempt = time + 2
            transport.listen(host: bindAddress, port: offer.port, eventEpoch: connectionEpoch)
            recovering = false
        }
        if stopped || (lastEnvelope != nil && !peerVerified) { return }
        if !prepared {
            if time - preparingAt > 180 { fault("Phone preparation expired") }
            return
        }
        if lastEnvelope == nil && !readyIsFresh(at: time) { fault("Phone clock calibration stale"); return }
        if lastEnvelope != nil {
            if time - lastReceiptAt > 0.750 { status = "Phone audio continuing · waiting for fresh timing confirmation" }
            // Use the snapshot captured at direct apply, not later diagnostic mutations.
            if let committed = latestCore, !publish(committed, at: time) { fault("Lease publication failed") }
        }
    }
    func stop(_ reason: String, at time: Double? = nil) {
        guard listening, !stopped else { return }
        stopped = true; prepared = false; latestReady = nil
        status = "STOP requested • peer silence requires receipt; reconnect for a fresh run"
        if peerVerified {
            send(.init(kind: .stop, stop: .init(reason: String(reason.prefix(240)))), terminal: true)
        } // A returning admitted peer receives the latched Stop in its hello handler.
    }
    private func fault(_ reason: String) {
        // Preserve the first exact terminal diagnosis when connection teardown
        // subsequently reports a generic missing peer.
        if stopped && status.hasPrefix("FAIL STOP:") { return }
        let wasStopped = stopped
        stop(reason)
        status = "FAIL STOP: \(reason)"
        readinessLog.error("Phone isolated at=\(self.now, privacy: .public) reason=\(reason, privacy: .public)")
        if !wasStopped { onJointStop?() }
    }
    private func send(_ message: FlockWireMessage, terminal: Bool = false) {
        do {
            let framed = try message.framed()
            transport.send(Data(framed.dropFirst(4)), stop: terminal)
            framesSent += 1
        } catch { if !stopped { fault("Wire encoding failed: \(error)") } }
    }
    private func publish(_ core: LocalPracticeController, at time: Double) -> Bool {
        guard let p = preparation, let start = core.startSegment, core.wallDeadline > time,
              let ready = latestReady, sequence < UInt64.max else { return false }
        let segments = Array(core.trajectory.segments.filter { $0.effective >= start.effective }.suffix(FlockTimelineContract.maximumSegments))
        guard !segments.isEmpty else { return false }
        // Before first native output, preserve exact source zero and refuse insufficient lead.
        if lastEnvelope == nil {
            guard start.effective - time >= 0.100 + ready.clockUncertaintySeconds + ready.nativeBridgeUncertaintySeconds else { return false }
            lastReceiptAt = time
        }
        sequence += 1
        let phase: FlockTimelinePhase = core.phase == .tail ? .tail : time < start.effective ? .scheduled : .running
        let confidence: FlockScoreConfidence = core.follower?.scoreConfidence == .openingAnchored ? .openingAnchored : .unverified
        var envelope = FlockTimelineEnvelope(sessionID: p.sessionID, runID: p.runID, epoch: p.epoch, sequence: sequence,
            issuedAtHostSeconds: time, validUntilHostSeconds: min(time + FlockTimelineContract.maximumLease, core.wallDeadline),
            runDeadlineHostSeconds: core.wallDeadline, phase: phase, confidence: confidence,
            registeredTapCount: core.registeredTaps, lastGenuineTapHostSeconds: core.lastTap, tailDeadlineHostSeconds: core.tailDeadline,
            segments: segments.map { .init(revision: UInt64($0.revision), effectiveAtHostSeconds: $0.effective, sourceSeconds: $0.source, rate: $0.rate) })
        envelope.purpose = FlockTimelineContract.nativeBenchPurpose
        do { try envelope.validate(expectedPurpose: FlockTimelineContract.nativeBenchPurpose) }
        catch { status = "Trajectory refused: \(error)"; return false }
        lastEnvelope = envelope
        send(.init(kind: .trajectory, trajectory: envelope))
        return !stopped
    }
    private func receive(_ bytes: Data, at time: Double) {
        do {
            let message = try JSONDecoder().decode(FlockWireMessage.self, from: bytes)
            try message.validate()
            switch message.kind {
            case .hello:
                guard let hello = message.hello, hello.role == .receiver, hello.identity == offer.identity, hello.offerToken == offer.offerID, !peerVerified else { throw FlockTimelineError.invalid("Unexpected peer identity") }
                peerVerified = true; status = "Admitted receiver verified"
                transport.enableImmediateReplies(eventEpoch: connectionEpoch, handler: { bytes, time in FlockImmediateClockReply.reply(bytes, receivedAt: time) })
                sentHello = true
                send(.init(kind: .hello, hello: .init(peerID: peerID, role: .controller, identity: offer.identity, offerToken: offer.offerID)))
                if stopped { send(.init(kind: .stop, stop: .init(reason: "Controller STOP remains latched")), terminal: true) }
                else { preparePhone() }
            case .clockPing:
                guard peerVerified, let ping = message.clockPing, !stopped else { return }
                send(.init(kind: .clockPong, clockPong: .init(id: ping.id, receiverSentSeconds: ping.receiverSentSeconds, hostReceivedSeconds: time, hostSentSeconds: now)))
            case .ready:
                guard let p = preparation, let r = message.ready,
                      r.sessionID == p.sessionID, r.runID == p.runID, r.epoch == p.epoch, r.assignment == assignment, !stopped else { throw FlockTimelineError.invalid("Ready identity mismatch") }
                latestReady = r; prepared = r.prepared && readyIsFresh(at: now)
                if readinessTraceCount < 128 {
                    readinessTraceCount += 1
                    let age = now + r.receiverMinusHostSeconds - r.clockMeasuredAtReceiverSeconds
                    readinessLog.notice("at=\(self.now, privacy: .public) readyReceived=\(r.prepared, privacy: .public) admitted=\(self.prepared, privacy: .public) age=\(age, privacy: .public) clockUncertainty=\(r.clockUncertaintySeconds, privacy: .public) nativeUncertainty=\(r.nativeBridgeUncertaintySeconds, privacy: .public)")
                }
                status = prepared ? "Phone native READY • clock measured; acoustic alignment unverified" : "Phone not prepared: \(r.detail)"
            case .receipt:
                guard peerVerified, let receipt = message.receipt, receipt.deviceID == offer.identity.deviceID else { throw FlockTimelineError.invalid("Receipt before hello") }
                if let p = preparation, lastEnvelope != nil, !stopped {
                    if receipt.stopped, receipt.sessionID == p.sessionID, receipt.runID == p.runID, receipt.epoch == p.epoch {
                        if receipt.state == "completed",let tail=lastEnvelope,tail.phase == .tail,
                           let last=tail.segments.last,
                           time >= last.effectiveAtHostSeconds+(FlockTimelineContract.sourceEnd-last.sourceSeconds)/last.rate-0.250,
                           time <= (tail.tailDeadlineHostSeconds ?? time)+0.250 {
                            naturallyCompleted=true;latestReceipt=receipt;status="Native tail complete; other phones retain their finite tail";return
                        }
                        latestReceipt = receipt; fault("Receiver STOP: \(receipt.detail)"); return
                    }
                    if receiptAdmission.isUnacknowledgedPretrajectory(receipt, preparation: p) {
                        latestReceipt = receipt; return // In-flight pre-trajectory observation, no lease refresh.
                    }
                    guard let ready = latestReady,
                          receiptAdmission.admit(receipt, preparation: p, latestSentSequence: sequence, ready: ready, hostNow: time) else {
                        status = "Audio continues · waiting for fresh phone timing"; return
                    }
                    lastReceiptAt = time
                } else if let p = preparation, stopped {
                    guard receipt.sessionID == p.sessionID, receipt.runID == p.runID, receipt.epoch == p.epoch else {
                        throw FlockTimelineError.invalid("STOP receipt identity mismatch")
                    }
                }
                latestReceipt = receipt // Unscoped pre-arm display never renews a lease.
                if receipt.stopped, lastEnvelope != nil, !stopped { fault("Receiver STOP: \(receipt.detail)") }
            case .stop:
                guard peerVerified else { throw FlockTimelineError.invalid("STOP before admitted hello") }
                fault(message.stop?.reason ?? "Receiver STOP")
            default: throw FlockTimelineError.invalid("Unexpected receiver command")
            }
        } catch { fault("Invalid admitted phone message: \(error)") }
    }
}
