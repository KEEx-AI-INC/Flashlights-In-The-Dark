import XCTest
import AppKit
@testable import FlashlightsInTheDark

@MainActor
final class LiveTapIntegrationTests: XCTestCase {
    func testRetiredPhoneFailureCannotStopReplacement() {
        let flock = LiveTapFlockCoordinator()
        let identity = FlockPhoneIdentity(deviceID: "synthetic-recovery", seatID: "r1c1", slot: 1)
        func peer() -> FlockPhoneSession {
            let offer = FlockAdmissionOffer(sessionID: UUID(), offerID: UUID(), identity: identity,
                port: 49301, contentManifestSHA256: FlockTimelineContract.contentManifestSHA256)
            let assignment = FlockAssignment(identity: identity, primerLane: "soprano_l1", primerBank: "normal", electronicsRoute: "left",
                contentManifestSHA256: offer.contentManifestSHA256,
                mix: .init(master: 0, electronics: 0, primers: 0, cantamus: 0, metronome: 0, reference: 0, strings: 0), lightsEnabled: false)
            return FlockPhoneSession(offer: offer, assignment: assignment)
        }
        let old = peer(), replacement = peer()
        flock.installPeer(old, slot: 1)
        let delayedFailure = old.onJointStop
        flock.installPeer(replacement, slot: 1)
        let before = flock.status
        delayedFailure?()
        XCTAssertEqual(flock.status, before, "A retired invitation must not affect its replacement")
        replacement.onJointStop?()
        XCTAssertEqual(flock.status, replacement.status, "Current peer failures still reach the coordinator")
        XCTAssertNotEqual(flock.status, before)
        flock.disconnect()
    }
    func testWirelessLossCannotRevokeAnActiveMacTimeline() throws {
        let console = ConsoleState(networkingAllowed: false)
        let local = LocalPracticeState()
        let flock = LiveTapFlockCoordinator()
        flock.attach(console: console, local: local)
        let bundle = Bundle(for: ConsoleState.self)
        let url = try XCTUnwrap(bundle.url(forResource: "full-score-manifest", withExtension: "json"))
        let score = try JSONDecoder().decode(ScoreDisplayManifest.self, from: Data(contentsOf: url))
        XCTAssertTrue(local.core.configure(rows: score.quarterOnsets))
        var native = MacRenderSnapshot()
        native.prepared = true
        native.route = 1; native.generation = 1; native.capturedAt = 100
        XCTAssertTrue(local.core.arm(local: native, now: 100))
        let output = local.core.tap(timestamp: 100, now: 100, local: native)
        XCTAssertTrue(output.begin)
        XCTAssertTrue(local.core.active)
        XCTAssertEqual(local.networkControl?(local.core, output, 100), true,
                       "A missing phone must not veto a real Mac Space event")
        flock.productionSessionChanged(UUID().uuidString)
        XCTAssertTrue(local.core.active, "Discovery session rollover must not stop Mac playback")
        let identity = FlockPhoneIdentity(deviceID: "synthetic-discovery-loss", seatID: "r1c1", slot: 1)
        let offer = FlockAdmissionOffer(sessionID: UUID(), offerID: UUID(), identity: identity, port: 49306,
            contentManifestSHA256: FlockTimelineContract.contentManifestSHA256)
        let assignment = FlockAssignment(identity: identity, primerLane: "soprano_l1", primerBank: "normal", electronicsRoute: "off",
            contentManifestSHA256: offer.contentManifestSHA256,
            mix: .init(master: 0, electronics: 0, primers: 0, cantamus: 0, metronome: 0, reference: 0, strings: 0), lightsEnabled: false)
        let phone = FlockPhoneSession(offer: offer, assignment: assignment); phone.bindAddress = "127.0.0.1"
        phone.listen(); flock.installPeer(phone, slot: 1)
        defer { flock.disconnect() }
        flock.transportInvalidated()
        XCTAssertFalse(phone.stopped, "Discovery loss must not send Stop to admitted phone audio")
        XCTAssertTrue(local.core.active)
        local.inputFocusLost()
        XCTAssertTrue(local.core.active, "Changing app focus must not stop music")
        XCTAssertTrue(local.backgrounded)
        local.stop("Operator STOP")
        XCTAssertFalse(local.core.active, "Operator STOP must still stop the Mac")
    }
    func testSpaceRoutesOnlyToTapResponder() {
        let tapView = LocalTapNSView()
        XCTAssertTrue(LocalTapNSView.routesSpace(keyCode: 49, modifiers: [], firstResponder: tapView))
        XCTAssertFalse(LocalTapNSView.routesSpace(keyCode: 49, modifiers: [], firstResponder: NSTextView()))
        XCTAssertFalse(LocalTapNSView.routesSpace(keyCode: 49, modifiers: [], firstResponder: NSButton()))
        XCTAssertFalse(LocalTapNSView.routesSpace(keyCode: 49, modifiers: [], firstResponder: nil))
        for modifiers: NSEvent.ModifierFlags in [.command, .shift, .control, .option] {
            XCTAssertFalse(LocalTapNSView.routesSpace(keyCode: 49, modifiers: modifiers, firstResponder: tapView))
        }
        XCTAssertFalse(LocalTapNSView.routesSpace(keyCode: 36, modifiers: [], firstResponder: tapView))
    }
    func testTapResponderAllowsInWindowFocusTransfer() {
        let tapView = LocalTapNSView()
        XCTAssertTrue(tapView.becomeFirstResponder())
        XCTAssertTrue(tapView.resignFirstResponder())
        XCTAssertTrue(tapView.becomeFirstResponder())
    }
    func testGlobalStopInvokesLocalStopEvenWithNetworkingDisabled() {
        let state = ConsoleState(networkingAllowed: false)
        var stops = 0
        var legacyStops = 0
        state.stopLegacyPlayback = { legacyStops += 1 }
        state.stopLiveTap = { stops += 1 }
        state.panicAllStop()
        state.panicAllStop()
        XCTAssertEqual(stops, 2)
        XCTAssertEqual(legacyStops, 2)
        XCTAssertTrue(state.panicLatched)
        XCTAssertEqual(state.stopGeneration, 2)
    }
    func testTapOwnershipBlocksLegacyArming() {
        let state = ConsoleState(networkingAllowed: false)
        state.liveTapOwnsOutputs = true
        state.isArmed = true
        XCTAssertFalse(state.isArmed)
        XCTAssertFalse(state.canArmCurrentSession)
    }
    func testTapOwnershipPreventsLegacyEnsemblePreparation() async {
        let state = ConsoleState(networkingAllowed: false)
        state.liveTapOwnsOutputs = true
        state.requestFixedFlockPreparation(position: 0)
        await state.startBeatTransport(position: 0)
        XCTAssertFalse(state.fixedFlockPreparationRequested)
        XCTAssertNil(state.beatScheduledStart)
        XCTAssertFalse(state.beatStartPending)
    }
    func testCandidateResourcesHaveVerifiedOpening() throws {
        let bundle = Bundle(for: ConsoleState.self)
        let url = try XCTUnwrap(bundle.url(forResource: "full-score-manifest", withExtension: "json"))
        let score = try JSONDecoder().decode(ScoreDisplayManifest.self, from: Data(contentsOf: url))
        var core = LocalPracticeController()
        XCTAssertTrue(core.configure(rows: score.quarterOnsets))
        XCTAssertEqual(core.phase, .stopped)
    }
    func testTapModeNeverArmsLegacyCues() {
        let state = ConsoleState(networkingAllowed: false)
        state.liveTapOwnsOutputs = true
        state.isArmed = false
        state.triggerSlots(realSlots: [1], allowWhenDisarmed: true)
        XCTAssertFalse(state.isArmed)
        XCTAssertFalse(state.devices[0].torchOn)
    }
}
