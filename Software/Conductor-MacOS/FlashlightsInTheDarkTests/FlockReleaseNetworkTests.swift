import XCTest
import Network
@testable import FlashlightsInTheDark

private final class ReleaseTestPeer: @unchecked Sendable {
    let connection: NWConnection
    let queue = DispatchQueue(label: "flock.release.test.peer")
    var decoder = FlockFrameDecoder()
    var onMessage: (@Sendable (FlockWireMessage) -> Void)?
    init(port: UInt16) { connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp) }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in if case .ready = state { self?.receive() } }
        connection.start(queue: queue)
    }
    func send(_ message: FlockWireMessage) {
        guard let bytes = try? message.framed() else { return }
        connection.send(content: bytes, completion: .contentProcessed { _ in })
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16388) { [weak self] bytes, _, complete, error in
            guard let self, !complete, error == nil else { return }
            if let bytes, let messages = try? self.decoder.append(bytes) { messages.forEach { self.onMessage?($0) } }
            self.receive()
        }
    }
}

@MainActor final class FlockReleaseNetworkTests: XCTestCase {
    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }
    private func session(slot: Int, port: UInt16) -> FlockPhoneSession {
        let identity = FlockPhoneIdentity(deviceID: "synthetic-device-\(slot)", seatID: "r1c\(slot)", slot: slot)
        let offer = FlockAdmissionOffer(sessionID: UUID(), offerID: UUID(), identity: identity, port: port, contentManifestSHA256: FlockTimelineContract.contentManifestSHA256)
        let assignment = FlockAssignment(identity: identity, primerLane: "soprano_l1", primerBank: "normal", electronicsRoute: "left",
            contentManifestSHA256: offer.contentManifestSHA256, mix: .init(master: 0, electronics: 0, primers: 0, cantamus: 0, metronome: 0, reference: 0, strings: 0), lightsEnabled: false)
        let result = FlockPhoneSession(offer: offer, assignment: assignment); result.bindAddress = "127.0.0.1"
        return result
    }
    func testTwoIndependentAdmittedPeersClockReadyAndStop() async throws {
        let hosts = [session(slot: 1, port: 49301), session(slot: 2, port: 49302)]
        let peers = hosts.map { ReleaseTestPeer(port: $0.offer.port) }
        var received: [[FlockWireMessage]] = [[], []]
        for index in hosts.indices {
            peers[index].onMessage = { message in Task { @MainActor in received[index].append(message) } }
            hosts[index].listen()
        }
        defer { for peer in peers { peer.connection.cancel() }; for host in hosts { host.disconnect() } }
        let listening = await until { hosts.allSatisfy(\.listenerReady) }; XCTAssertTrue(listening)
        for index in peers.indices {
            peers[index].start()
            peers[index].send(.init(kind: .hello, hello: .init(peerID: UUID(), role: .receiver, identity: hosts[index].offer.identity, offerToken: hosts[index].offer.offerID)))
        }
        let verified = await until { hosts.allSatisfy(\.peerVerified) && received.allSatisfy { $0.contains { $0.kind == .prepare } } }
        XCTAssertTrue(verified)
        for index in peers.indices {
            let prep = try XCTUnwrap(received[index].compactMap(\.prepare).first)
            XCTAssertEqual(prep.assignment, hosts[index].assignment)
            let ping = FlockClockPing(id: UUID(), receiverSentSeconds: ProcessInfo.processInfo.systemUptime)
            peers[index].send(.init(kind: .clockPing, clockPing: ping))
            peers[index].send(.init(kind: .ready, ready: .init(sessionID: prep.sessionID, runID: prep.runID, epoch: prep.epoch,
                prepared: true, receiverMinusHostSeconds: 0, clockUncertaintySeconds: 0.001, clockMeasuredAtReceiverSeconds: ProcessInfo.processInfo.systemUptime,
                nativeBridgeUncertaintySeconds: 0.001, detail: "Synthetic clock and readiness; no audio", assignment: hosts[index].assignment)))
        }
        let ready = await until { hosts.allSatisfy(\.prepared) && received.allSatisfy { $0.contains { $0.kind == .clockPong } } }; XCTAssertTrue(ready)
        for host in hosts { host.stop("Synthetic global STOP") }
        let stopped = await until { received.allSatisfy { $0.contains { $0.kind == .stop } } }; XCTAssertTrue(stopped)
        XCTAssertTrue(hosts.allSatisfy { $0.stopped && !$0.prepared })
    }
    func testActiveConnectionRecoversAndStopSurvivesDisconnectedPeer() async throws {
        let host = session(slot: 5, port: 49305), peer = ReleaseTestPeer(port: 49305)
        var messages: [FlockWireMessage] = []
        peer.onMessage = { message in Task { @MainActor in messages.append(message) } }
        host.listen()
        defer { peer.connection.cancel(); host.disconnect() }
        let listening = await until { host.listenerReady }; XCTAssertTrue(listening)
        peer.start()
        peer.send(.init(kind: .hello, hello: .init(peerID: UUID(), role: .receiver, identity: host.offer.identity, offerToken: host.offer.offerID)))
        let invited = await until { messages.contains { $0.prepare != nil } }; XCTAssertTrue(invited)
        let prep = try XCTUnwrap(messages.compactMap(\.prepare).first)
        peer.send(.init(kind: .ready, ready: .init(sessionID: prep.sessionID, runID: prep.runID, epoch: prep.epoch,
            prepared: true, receiverMinusHostSeconds: 0, clockUncertaintySeconds: 0.001,
            clockMeasuredAtReceiverSeconds: ProcessInfo.processInfo.systemUptime, nativeBridgeUncertaintySeconds: 0.001,
            detail: "Synthetic native readiness", assignment: host.assignment)))
        let ready = await until { host.prepared }; XCTAssertTrue(ready)
        var core = LocalPracticeController()
        let manifestURL = try XCTUnwrap(Bundle(for: ConsoleState.self).url(forResource: "full-score-manifest", withExtension: "json"))
        let score = try JSONDecoder().decode(ScoreDisplayManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertTrue(core.configure(rows: score.quarterOnsets))
        let time = ProcessInfo.processInfo.systemUptime
        let opening = time + FullScoreMap.sourceSeconds(atQuarter: -28) + 0.4
        var native = MacRenderSnapshot(); native.prepared = true; native.route = 1; native.generation = 1; native.capturedAt = opening
        XCTAssertTrue(core.arm(local: native, now: opening))
        XCTAssertTrue(core.tap(timestamp: opening, now: opening, local: native).begin)
        XCTAssertTrue(core.confirmNativeBegin(generation: 2))
        native.generation = 2; native.capturedAt = time
        let output = core.tick(now: time, local: native)
        XCTAssertNotNil(output.start)
        XCTAssertTrue(host.control(core: core, output: output, at: time))
        let scheduled = await until { messages.contains { $0.trajectory != nil } }; XCTAssertTrue(scheduled)
        host.refresh(core: core, at: time + 1)
        XCTAssertFalse(host.stopped, "Missing receipts must not send STOP to playing phones")
        peer.connection.cancel()
        let disconnected = await until { !host.peerVerified }; XCTAssertTrue(disconnected)
        XCTAssertFalse(host.stopped, "TCP loss preserves the prepared run")
        host.refresh(core: core, at: time + 2)
        let relistening = await until { host.listenerReady }; XCTAssertTrue(relistening)
        host.stop("Stop while reconnecting")
        let returning = ReleaseTestPeer(port: 49305)
        var returningMessages: [FlockWireMessage] = []
        returning.onMessage = { message in Task { @MainActor in returningMessages.append(message) } }
        defer { returning.connection.cancel() }
        returning.start()
        returning.send(.init(kind: .hello, hello: .init(peerID: UUID(), role: .receiver, identity: host.offer.identity, offerToken: host.offer.offerID)))
        let stopDelivered = await until { returningMessages.contains { $0.stop != nil } }
        XCTAssertTrue(stopDelivered, "A reconnected phone receives the latched Stop")
        XCTAssertFalse(returningMessages.contains { $0.prepare != nil || $0.trajectory != nil }, "Stop cannot re-prepare or resume a returning phone")
    }

    func testUnverifiedPeerCannotLearnOfferToken() async throws {
        let host = session(slot: 3, port: 49303), peer = ReleaseTestPeer(port: 49303)
        var messages: [FlockWireMessage] = []
        peer.onMessage = { message in Task { @MainActor in messages.append(message) } }
        host.listen(); defer { peer.connection.cancel(); host.disconnect() }
        let listening = await until { host.listenerReady }; XCTAssertTrue(listening)
        peer.start(); try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(messages.isEmpty, "Controller must not disclose the OSC offer token to an arbitrary TCP peer")
        peer.send(.init(kind: .hello, hello: .init(peerID: UUID(), role: .receiver, identity: host.offer.identity, offerToken: UUID())))
        let refused = await until { host.stopped }; XCTAssertTrue(refused); XCTAssertFalse(host.peerVerified)
        XCTAssertFalse(messages.contains { $0.kind == .hello || $0.kind == .prepare })
    }
    func testSharedAssignmentRejectsOffsetsAndMissingLightBinding() throws {
        XCTAssertEqual(FlockTCPTransport.localIPv4(interface: ""), "0.0.0.0")
        XCTAssertNil(FlockTCPTransport.localIPv4(interface: "flashlights-no-such-interface"), "No silent fallback from an explicitly selected missing interface")
        var value = session(slot: 4, port: 49304).assignment
        try value.validate()
        value.audioOffsetMs = 1
        XCTAssertThrowsError(try value.validate())
        value.audioOffsetMs = 0; value.lightRouting = "legacy-seat"
        XCTAssertThrowsError(try value.validate(), "Disabled lights must not carry active routing")
    }
}
