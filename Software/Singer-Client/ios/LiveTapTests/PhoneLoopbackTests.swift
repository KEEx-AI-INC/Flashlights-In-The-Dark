import Foundation
import Network

final class SimulatedRenderer: PhoneRendering {
    let lock = NSRecursiveLock()
    var generation: UInt64 = 0, starts = 0, rates = 0, prepares = 0
    var stopped = true, reason = "Simulated output only"
    func authorizeTail() {}
    func configure(_ assignment: FlockAssignment) throws { try assignment.validate() }
    func reservation() -> UInt64 { lock.lock(); defer { lock.unlock() }; return generation }
    func stop(_ reason: String) { lock.lock(); defer { lock.unlock() }; generation += 1; stopped = true; self.reason = reason }
    func prepare(resources: URL, reservation: UInt64) throws { lock.lock(); defer { lock.unlock() }; guard generation == reservation else { throw FlockTimelineError.invalid("cancelled") }; prepares += 1; stopped = false }
    func renew(lease: Double, originalDeadline: Double) throws {}
    func schedule(sourceZeroAt: Double, rate: Double) throws { lock.lock(); defer { lock.unlock() }; precondition(!stopped); starts += 1 }
    func enqueue(rate: Double, at: Double) throws { lock.lock(); defer { lock.unlock() }; precondition(!stopped); rates += 1 }
    func sample() -> PhoneRenderSample { lock.lock(); defer { lock.unlock() }; let capturedAt = ProcessInfo.processInfo.systemUptime; return .init(phoneMonotonicSeconds: capturedAt, sourceSeconds: [0,0], deviceClockSeconds: [0,0], rates: [1,1], nativePlaying: [false,false], outputLatencySeconds: 0, ioBufferDurationSeconds: 0, scheduledPhoneSeconds: nil, stopped: stopped, reason: reason, lastObservationBracketSeconds: [0.001,0.001], sourceObservationTimesSeconds: [capturedAt,capturedAt]) }
    func counts() -> (Int,Int,Int) { lock.lock(); defer { lock.unlock() }; return (prepares,starts,rates) }
}
final class Peer {
    let queue = DispatchQueue(label: "test.controller")
    let ready = DispatchSemaphore(value: 0), connected = DispatchSemaphore(value: 0)
    let listener: NWListener
    var socket: NWConnection?
    var decoder = FlockFrameDecoder()
    var wrongToken = false
    var replyClock = true
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 49192)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] socket in
            guard let self else { return }; self.socket = socket; self.decoder = FlockFrameDecoder()
            socket.stateUpdateHandler = { state in if case .ready = state { self.read(socket); self.connected.signal() } }
            socket.start(queue: self.queue)
        }; listener.start(queue: queue)
    }
    func connectUSB() {
        queue.async {
            let socket = NWConnection(host: "127.0.0.1", port: 49193, using: .tcp)
            self.socket = socket; self.decoder = FlockFrameDecoder()
            socket.stateUpdateHandler = { state in if case .ready = state { self.read(socket); self.connected.signal() } }
            socket.start(queue: self.queue)
        }
    }
    func send(_ m: FlockWireMessage) { socket?.send(content: try! m.framed(), completion: .contentProcessed { _ in }) }
    func read(_ socket: NWConnection) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 16388) { data, _, done, error in
            if let data {
                do { for message in try self.decoder.append(data) {
                    if let hello = message.hello { self.send(.init(kind: .hello, hello: .init(peerID: UUID(), role: .controller, identity: hello.identity, offerToken: self.wrongToken ? UUID() : hello.offerToken))) }
                    if self.replyClock, let ping = message.clockPing {
                        let now = ProcessInfo.processInfo.systemUptime
                        self.send(.init(kind: .clockPong, clockPong: .init(id: ping.id, receiverSentSeconds: ping.receiverSentSeconds, hostReceivedSeconds: now, hostSentSeconds: ProcessInfo.processInfo.systemUptime)))
                    }
                    if message.ready != nil { self.ready.signal() }
                } } catch { print("peer parse", error) }
            }
            if !done && error == nil { self.read(socket) }
        }
    }
}
@main struct PhoneLoopbackTests {
    static func main() throws {
        let peer = try Peer(), renderer = SimulatedRenderer()
        let session = UUID(), run = UUID()
        let identity = FlockPhoneIdentity(deviceID: "synthetic-device", seatID: "r1c1", slot: 1)
        let levels = FlockMixerLevels(master: 1, electronics: 0, primers: 0, cantamus: 0, metronome: 0, reference: 0, strings: 0)
        let assignment = FlockAssignment(identity: identity, primerLane: "alto_l1", primerBank: "normal", electronicsRoute: "off", contentManifestSHA256: FlockTimelineContract.contentManifestSHA256, mix: levels, lightsEnabled: false)
        let admission = FlockAdmissionOffer(sessionID: session, offerID: UUID(), identity: identity, port: 49192, contentManifestSHA256: FlockTimelineContract.contentManifestSHA256)
        let engine = PhoneReceiverEngine(renderer: renderer, resources: URL(fileURLWithPath: "/unused"), admission: admission)
        var assertions = 0
        func check(_ ok: Bool, _ why: String) { precondition(ok, why); assertions += 1 }
        func pause(_ sec: Double = 0.15) { Thread.sleep(forTimeInterval: sec) }
        engine.connect(host: "127.0.0.1")
        check(peer.connected.wait(timeout: .now()+3) == .success, "TCP connect")
        pause()
        peer.send(.init(kind: .prepare, prepare: .init(sessionID: session, runID: run, epoch: 1, assignment: assignment))); pause()
        check(renderer.counts().0 == 1, "admitted PREPARE automatically prepares silently")
        engine.arm(); check(peer.ready.wait(timeout: .now()+3) == .success, "local ARM produces measured READY")
        pause(5.3)
        check(peer.ready.wait(timeout: .now()+1) == .success, "calibrated READY refresh beyond5seconds")
        check(!renderer.sample().stopped, "silent preparation survives refreshed measuredclock")
        let now = ProcessInfo.processInfo.systemUptime
        func envelope(seq: UInt64, issued: Double, valid: Double, segments: [FlockTimelineSegment]) -> FlockTimelineEnvelope {
            var e = FlockTimelineEnvelope(sessionID: session, runID: run, epoch: 1, sequence: seq, issuedAtHostSeconds: issued, validUntilHostSeconds: valid, runDeadlineHostSeconds: now+30, phase: .countIn, confidence: .openingAnchored, registeredTapCount: 1, lastGenuineTapHostSeconds: now, tailDeadlineHostSeconds: nil, segments: segments)
            e.purpose = FlockTimelineContract.nativeBenchPurpose; return e
        }
        let first = FlockTimelineSegment(revision: 1, effectiveAtHostSeconds: now, sourceSeconds: -0.3, rate: 1)
        let e1 = envelope(seq: 1, issued: now, valid: now+0.7, segments: [first])
        peer.send(.init(kind: .trajectory, trajectory: e1)); pause()
        check(renderer.counts().1 == 1, "future START delivered")
        peer.send(.init(kind: .trajectory, trajectory: e1)); pause(0.03)
        check(renderer.counts().1 == 1, "duplicate does not restart")
        let revised = FlockTimelineSegment(revision: 2, effectiveAtHostSeconds: now+0.5, sourceSeconds: 0.2, rate: 0.8)
        peer.send(.init(kind: .trajectory, trajectory: envelope(seq: 2, issued: ProcessInfo.processInfo.systemUptime, valid: now+0.7, segments: [first,revised]))); pause(0.08)
        check(renderer.counts().2 == 1, "future rate delivered")
        peer.send(.init(kind: .trajectory, trajectory: e1)); pause(0.03)
        check(!renderer.sample().stopped, "stale packet ignored")
        let beforeReconnect = renderer.counts()
        peer.queue.sync { peer.socket?.cancel() }
        check(peer.connected.wait(timeout: .now()+4) == .success, "active TCP reconnects automatically")
        pause(1.0)
        check(!renderer.sample().stopped, "active audio survives TCP interruption and expired control lease")
        check(renderer.counts().0 == beforeReconnect.0 && renderer.counts().1 == beforeReconnect.1, "reconnect neither prepares nor replays opening")
        peer.queue.sync { peer.replyClock = false }
        pause(6.2)
        check(!renderer.sample().stopped, "clock expiry during outage preserves already-running audio")
        peer.queue.sync { peer.replyClock = true }
        pause(1.5)
        let resumedAt = ProcessInfo.processInfo.systemUptime
        let recovered = FlockTimelineSegment(revision: 50, effectiveAtHostSeconds: resumedAt, sourceSeconds: 2, rate: 0.9)
        peer.send(.init(kind: .trajectory, trajectory: envelope(seq: 50, issued: resumedAt, valid: resumedAt+0.7, segments: [recovered])))
        pause(0.15)
        check(!renderer.sample().stopped && renderer.counts().2 > beforeReconnect.2, "fresh reference corrects rate after missing revision history")
        peer.send(.init(kind: .stop, stop: .init(reason: "Loopback STOP"))); pause()
        check(renderer.sample().stopped, "wire STOP immediately silences renderer")
        peer.send(.init(kind: .trajectory, trajectory: e1)); pause()
        check(renderer.sample().stopped, "latched STOP cannot resume")
        engine.connect(host: "127.0.0.1"); check(peer.connected.wait(timeout: .now()+3) == .success, "reconnect TCP"); pause()
        check(renderer.sample().stopped, "reconnect does not arm")
        peer.send(.init(kind: .prepare, prepare: .init(sessionID: session, runID: UUID(), epoch: 2, assignment: assignment))); pause()

        engine.arm(); check(peer.ready.wait(timeout: .now()+3) == .success, "explicit reconnect can prepare a fresh epoch")
        peer.socket?.cancel(); pause()
        check(renderer.sample().stopped, "disconnect stops renderer")
        engine.connect(host: "127.0.0.1"); check(peer.connected.wait(timeout: .now()+3) == .success, "third connection"); pause()
        peer.send(.init(kind: .prepare, prepare: .init(sessionID: session, runID: UUID(), epoch: 3, assignment: assignment))); pause()
        engine.arm(); engine.stop("Immediate STOP racing queued ARM"); pause()
        check(renderer.sample().stopped, "queued ARM cannot defeat immediate STOP")
        peer.socket?.send(content: Data([0,0,0,0]), completion: .contentProcessed { _ in }); pause()
        check(renderer.sample().stopped, "malformed frame fails closed")
        engine.connect(host: "127.0.0.1"); check(peer.connected.wait(timeout: .now()+3) == .success, "lease test connection"); pause()
        let leaseRun = UUID()
        peer.send(.init(kind: .prepare, prepare: .init(sessionID: session, runID: leaseRun, epoch: 4, assignment: assignment))); pause()

        engine.arm(); check(peer.ready.wait(timeout: .now()+3) == .success, "lease test armed")
        let leaseNow = ProcessInfo.processInfo.systemUptime
        var leaseEnvelope = FlockTimelineEnvelope(sessionID: session, runID: leaseRun, epoch: 4, sequence: 1, issuedAtHostSeconds: leaseNow, validUntilHostSeconds: leaseNow+0.35, runDeadlineHostSeconds: leaseNow+1.5, phase: .countIn, confidence: .openingAnchored, registeredTapCount: 1, lastGenuineTapHostSeconds: leaseNow, tailDeadlineHostSeconds: nil, segments: [.init(revision: 1, effectiveAtHostSeconds: leaseNow, sourceSeconds: -0.2, rate: 1)])
        leaseEnvelope.purpose = FlockTimelineContract.nativeBenchPurpose
        peer.send(.init(kind: .trajectory, trajectory: leaseEnvelope)); pause(0.1)
        check(!renderer.sample().stopped, "lease initially live")
        pause(0.35)
        check(!renderer.sample().stopped, "running audio survives short control lease expiry")
        peer.send(.init(kind: .trajectory, trajectory: leaseEnvelope)); pause()
        check(!renderer.sample().stopped, "expired duplicate is discarded without stopping ongoing audio")
        pause(1.2)
        check(renderer.sample().stopped, "original finite deadline still ends disconnected playback")

        peer.wrongToken = true
        engine.connect(host: "127.0.0.1"); check(peer.connected.wait(timeout: .now()+3) == .success, "wrong-token TCP connects before rejection"); pause()
        check(renderer.sample().stopped, "wrong controller token remains stopped")
        let beforeWrongToken = renderer.counts().0
        engine.arm(); pause()
        check(renderer.counts().0 == beforeWrongToken, "wrong token cannot ARM")
        peer.wrongToken = false
        engine.connect(host: "127.0.0.1"); check(peer.connected.wait(timeout: .now()+3) == .success, "wrong-assignment test connects"); pause()
        let otherIdentity = FlockPhoneIdentity(deviceID: "different-synthetic-device", seatID: "r1c2", slot: 2)
        let otherAssignment = FlockAssignment(identity: otherIdentity, primerLane: "alto_l1", primerBank: "normal", electronicsRoute: "off", contentManifestSHA256: FlockTimelineContract.contentManifestSHA256, mix: levels, lightsEnabled: false)
        peer.send(.init(kind: .prepare, prepare: .init(sessionID: session, runID: UUID(), epoch: 5, assignment: otherAssignment))); pause()
        engine.arm(); pause()
        check(renderer.counts().0 == beforeWrongToken, "another phone assignment cannot ARM")
        check(renderer.sample().stopped, "assignment mismatch fails closed")
        peer.listener.cancel(); engine.stop("Tests complete")
        print("PASS \(assertions) actual TCP loopback / exact PhoneReceiverEngine assertions; simulated renderer only")
    }
}
