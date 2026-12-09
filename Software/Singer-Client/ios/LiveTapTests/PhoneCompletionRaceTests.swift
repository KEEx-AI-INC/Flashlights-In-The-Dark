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
    func renew(lease: Double, originalDeadline: Double) throws { lock.lock(); defer { lock.unlock() }; if stopped { throw FlockTimelineError.invalid("Existing lease/deadline/route lost before command") } }
    func schedule(sourceZeroAt: Double, rate: Double) throws { lock.lock(); defer { lock.unlock() }; precondition(!stopped); starts += 1 }
    func enqueue(rate: Double, at: Double) throws { lock.lock(); defer { lock.unlock() }; precondition(!stopped); rates += 1 }
    func sample() -> PhoneRenderSample { lock.lock(); defer { lock.unlock() }; let capturedAt = ProcessInfo.processInfo.systemUptime; return .init(phoneMonotonicSeconds: capturedAt, sourceSeconds: [0,0], deviceClockSeconds: [0,0], rates: [1,1], nativePlaying: [false,false], outputLatencySeconds: 0, ioBufferDurationSeconds: 0, scheduledPhoneSeconds: nil, stopped: stopped, reason: reason, lastObservationBracketSeconds: [0.001,0.001], sourceObservationTimesSeconds: [capturedAt,capturedAt]) }
    func counts() -> (Int,Int,Int) { lock.lock(); defer { lock.unlock() }; return (prepares,starts,rates) }
}
final class Peer {
    let queue = DispatchQueue(label: "test.controller")
    let ready = DispatchSemaphore(value: 0), connected = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let listener: NWListener
    var socket: NWConnection?
    var decoder = FlockFrameDecoder()
    var wrongToken = false
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 49195)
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
                    if let ping = message.clockPing {
                        let now = ProcessInfo.processInfo.systemUptime
                        self.send(.init(kind: .clockPong, clockPong: .init(id: ping.id, receiverSentSeconds: ping.receiverSentSeconds, hostReceivedSeconds: now, hostSentSeconds: ProcessInfo.processInfo.systemUptime)))
                    }
                    if message.ready != nil { self.ready.signal() }
                    if message.receipt?.state == "completed" { self.completed.signal() }
                } } catch { print("peer parse", error) }
            }
            if !done && error == nil { self.read(socket) }
        }
    }
}
@main struct CompletionRaceReview {
 static func main() throws {
  let peer = try Peer(), renderer = SimulatedRenderer()
  let session=UUID(),run=UUID(),identity=FlockPhoneIdentity(deviceID:"review-device",seatID:"r1c1",slot:1)
  let mix=FlockMixerLevels(master:1,electronics:0,primers:0,cantamus:0,metronome:0,reference:0,strings:0)
  let assignment=FlockAssignment(identity:identity,primerLane:"alto_l1",primerBank:"normal",electronicsRoute:"off",contentManifestSHA256:FlockTimelineContract.contentManifestSHA256,mix:mix,lightsEnabled:false)
  let admission=FlockAdmissionOffer(sessionID:session,offerID:UUID(),identity:identity,port:49195,contentManifestSHA256:FlockTimelineContract.contentManifestSHA256)
  let engine=PhoneReceiverEngine(renderer:renderer,resources:URL(fileURLWithPath:"/unused"),admission:admission)
  engine.connect(host:"127.0.0.1"); precondition(peer.connected.wait(timeout:.now()+3) == .success); Thread.sleep(forTimeInterval:0.15)
  peer.send(.init(kind:.prepare,prepare:.init(sessionID:session,runID:run,epoch:1,assignment:assignment))); Thread.sleep(forTimeInterval:0.15)
  engine.arm(); precondition(peer.ready.wait(timeout:.now()+3) == .success)
  let now=ProcessInfo.processInfo.systemUptime
  let segment=FlockTimelineSegment(revision:1,effectiveAtHostSeconds:now,sourceSeconds:-0.3,rate:1)
  func env(_ seq:UInt64)->FlockTimelineEnvelope {
   var e=FlockTimelineEnvelope(sessionID:session,runID:run,epoch:1,sequence:seq,issuedAtHostSeconds:ProcessInfo.processInfo.systemUptime,validUntilHostSeconds:ProcessInfo.processInfo.systemUptime+0.7,runDeadlineHostSeconds:now+10,phase:.tail,confidence:.openingAnchored,registeredTapCount:1,lastGenuineTapHostSeconds:now,tailDeadlineHostSeconds:now+5,segments:[segment]);e.purpose=FlockTimelineContract.nativeBenchPurpose;return e
  }
  peer.send(.init(kind:.trajectory,trajectory:env(1)));Thread.sleep(forTimeInterval:0.05)
  precondition(renderer.counts().1==1)
  renderer.stop("Completed assigned finite tail")
  for sequence in 2...30 {
    peer.send(.init(kind:.trajectory,trajectory:env(UInt64(sequence))))
    Thread.sleep(forTimeInterval:0.05)
  }
  precondition(peer.completed.wait(timeout: .now()+1) == .success, "Terminal completed receipt must arrive while updates continue")
  precondition(renderer.sample().reason == "Completed assigned finite tail", "Completion must survive lease/clock updates")
  engine.arm(); Thread.sleep(forTimeInterval:0.1)
  precondition(renderer.counts().0 == 1, "Completed epoch cannot rearm")
  print("Post-completion renderer reason:",renderer.sample().reason)
  print("PASS completion survives 29 subsequent trajectories, clock refresh, receipts and attempted ARM; simulated native completion only")
  engine.close();peer.listener.cancel()
 }
}
