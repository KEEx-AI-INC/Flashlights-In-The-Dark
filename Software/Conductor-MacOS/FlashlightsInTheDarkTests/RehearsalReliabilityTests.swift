import XCTest
@testable import FlashlightsInTheDark

final class RehearsalProtocolTests: XCTestCase {
    func testClockFilterRejectsSlowProbesAndSuppressesIsolatedOffsetSpike() {
        var filter = ClockOffsetFilter()
        XCTAssertEqual(filter.accept(offset: 10, rtt: 20, at: 0), 10)
        XCTAssertEqual(filter.accept(offset: 11, rtt: 25, at: 0.18), 10)
        XCTAssertEqual(filter.accept(offset: 49, rtt: 90, at: 0.36), 11)
        XCTAssertNil(filter.accept(offset: 500, rtt: 101, at: 1))
        XCTAssertEqual(filter.accept(offset: 12, rtt: 30, at: 1.18), 11)
    }

    func testClockFilterExpiresHistoryAndPropagatesSustainedRealChange() {
        var filter = ClockOffsetFilter()
        for time in [0.0, 0.18, 0.36] { _ = filter.accept(offset: 10, rtt: 20, at: time) }
        for time in [1.0, 1.18, 1.36, 2.0, 2.18] { _ = filter.accept(offset: 100, rtt: 20, at: time) }
        XCTAssertEqual(filter.accept(offset: 100, rtt: 20, at: 2.36), 100)
        XCTAssertNil(filter.accept(offset: 0, rtt: 200, at: 6))
        XCTAssertEqual(filter.accept(offset: -50, rtt: 20, at: 7), -50)
        XCTAssertNil(filter.accept(offset: .nan, rtt: 20, at: 8))
    }

    func testRecoveryBoundaryUsesTempoMapAndAlwaysLeavesSchedulingLead() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "musical_playback", withExtension: "json"))
        let score = try JSONDecoder().decode(MusicalPlaybackDocument.self, from: Data(contentsOf: url))
        for delay in [0.0, 0.05, 0.243, 0.9, 2.0] {
            for position in stride(from: 0.0, through: score.scoreEndSeconds - 4, by: 0.147) {
                let boundary = try XCTUnwrap(EnsembleRecoveryPolicy.nextBoundary(beats: score.beats.map(\.seconds), after: position + delay, lead: 1))
                XCTAssertGreaterThanOrEqual(boundary, position + delay + 1)
                XCTAssertTrue(score.beats.contains { $0.seconds == boundary })
            }
        }
        XCTAssertNil(EnsembleRecoveryPolicy.nextBoundary(beats: [1, 2], after: 2, lead: 1))
        XCTAssertNil(EnsembleRecoveryPolicy.nextBoundary(beats: [1, 2], after: .nan, lead: 1))
    }
    func testRepeatedLossBackoffAndClockAdmissionRemainBounded() {
        for slot in 1...59 {
            let retryTimes = (1...100).map { EnsembleRecoveryPolicy.retryDelay(failures: $0, slot: slot) }
            XCTAssertTrue(retryTimes.allSatisfy { $0 >= 2 && $0 <= 15.4 })
            XCTAssertLessThan(retryTimes.reduce(0, +), 1600)
        }
        for rtt in [0.0, 20, 50, 100] { XCTAssertTrue(EnsembleRecoveryPolicy.clockUsable(age: 1, rtt: rtt)) }
        for rtt in [-1.0, 100.1, 243, .nan, .infinity] { XCTAssertFalse(EnsembleRecoveryPolicy.clockUsable(age: 1, rtt: rtt)) }
        for age in [-1.0, 5, 9, .nan] { XCTAssertFalse(EnsembleRecoveryPolicy.clockUsable(age: age, rtt: 20)) }
    }
    @MainActor func testExplicitStopClearsPerPhoneRecoveryWithoutChangingSavedMix() {
        let state = ConsoleState(networkingAllowed: false)
        state.ensemblePhones[1] = .init(phase: "Playing", reason: "healthy")
        state.ensemblePhones[2] = .init(phase: "Preparing", reason: "returning")
        state.phoneMixLevels["electronics"] = 0.37
        state.panicAllStop()
        XCTAssertTrue(state.panicLatched)
        XCTAssertTrue(state.ensemblePhones.isEmpty)
        XCTAssertNil(state.beatScheduledStart)
        XCTAssertEqual(state.phoneMixLevels["electronics"], 0.37)
        state.serviceAvailableEnsemble(position: 10)
        XCTAssertTrue(state.ensemblePhones.isEmpty)
    }
    func testPreparingAndPendingAreNotTerminalAcknowledgements() {
        func ack(_ status: String) -> ClientCueAck {
            ClientCueAck(slot: 1, deviceId: "a", cueId: "cue", sequence: 1,
                         sessionId: "s", protocolVersion: 2, status: status, epoch: 0)
        }
        for status in ["preparing", "pending", "unknown"] {
            XCTAssertFalse(ack(status).terminal)
            XCTAssertFalse(ack(status).successful)
        }
        for status in ["accepted", "duplicate", "scheduled", "stopped"] {
            XCTAssertTrue(ack(status).terminal)
            XCTAssertTrue(ack(status).successful)
        }
        for status in ["failed", "rejected"] {
            XCTAssertTrue(ack(status).terminal)
            XCTAssertFalse(ack(status).successful)
        }
    }

    func testBenchRosterRequiresTwoOrSixUniqueActualPhonesAndPinsTheirIdentity() throws {
        let now = Date()
        let clients = Dictionary(uniqueKeysWithValues: (1...6).map { slot in
            (slot, ClientReadiness(slot: slot, deviceId: "anonymous-\(slot)", sessionId: "session",
                capability: RehearsalProtocol.capability, showHash: "hash", status: "preparing",
                epoch: 0, preparedEventId: -1, receivedAt: now))
        })
        func roster(_ slots: [Int], session: String = "session", hash: String = "hash", conflicts: Set<Int> = [], at: Date? = nil) -> BenchRoster? {
            BenchRoster.capture(slots: slots, clients: clients, session: session, hash: hash,
                                conflicts: conflicts, now: at ?? now)
        }
        let two = try XCTUnwrap(roster([1, 3]))
        XCTAssertEqual(two.slots, [1, 3])
        XCTAssertTrue(two.contains(slot: 1, deviceId: "anonymous-1"))
        XCTAssertFalse(two.contains(slot: 1, deviceId: "replacement"))
        XCTAssertFalse(two.contains(slot: 2, deviceId: "anonymous-2"))
        XCTAssertNotNil(roster(Array(1...6)))
        XCTAssertNil(roster([1]))
        XCTAssertNil(roster([1, 2, 3]))
        XCTAssertNil(roster([1, 1]))
        XCTAssertNil(roster([1, 7]))
        XCTAssertNil(roster([1, 2], session: "old"))
        XCTAssertNil(roster([1, 2], hash: "different"))
        XCTAssertNil(roster([1, 2], conflicts: [2]))
        XCTAssertNil(roster([1, 2], at: now.addingTimeInterval(19)))
        XCTAssertNil(BenchRoster(deviceIdsBySlot: [1: "same", 2: "same"]))
        XCTAssertNil(BenchRoster(deviceIdsBySlot: [1: "", 2: "phone"]))
    }
    func testMIDIParsesPackedMessagesRunningStatusAndRealtimeWithoutPhantomNotes() {
        let messages = MIDIManager.channelMessages([0x90, 60, 100, 0xF8, 64, 90, 0x80, 60, 0,
                                                     0xF0, 1, 2, 3, 0xF7, 0x90, 67])
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages.map { $0.1 }, [60, 64, 60])
        XCTAssertEqual(messages.map { $0.0 }, [0x90, 0x90, 0x80])
    }
    func testClientAheadAndBehindMapToConductorClock() throws {
        for clockOffset in [-120_000.0, -100, 100, 120_000] {
            let sample = try XCTUnwrap(RehearsalProtocol.calibration(
                t1: 1_000_000, t2: 1_000_010 + clockOffset,
                t3: 1_000_012 + clockOffset, t4: 1_000_022))
            XCTAssertEqual(sample.offset, -clockOffset, accuracy: 0.001)
            XCTAssertEqual(sample.rtt, 20, accuracy: 0.001)
            XCTAssertEqual((1_000_050 + clockOffset) + sample.offset, 1_000_050, accuracy: 0.001)
        }
    }

    func testUnusableClockSamplesAreRejected() {
        XCTAssertNil(RehearsalProtocol.calibration(t1: 100, t2: 110, t3: 109, t4: 120))
        XCTAssertNil(RehearsalProtocol.calibration(t1: 100, t2: 110, t3: 110, t4: 400))
        XCTAssertNil(RehearsalProtocol.calibration(t1: .nan, t2: 110, t3: 110, t4: 120))
    }

    func testAcknowledgementMustMatchEveryIdentityField() {
        let cue = CueIdentity(slot: 7, cueId: "cue-a", sequence: 9, sessionId: "session-a", sentAtMs: 100)
        func ack(slot: Int = 7, cueId: String = "cue-a", seq: Int64 = 9, session: String = "session-a", epoch: Int = 0) -> ClientCueAck {
            ClientCueAck(slot: slot, deviceId: "anonymous", cueId: cueId, sequence: seq,
                         sessionId: session, protocolVersion: 2, status: "scheduled", epoch: epoch)
        }
        XCTAssertTrue(ack().matches(cue))
        XCTAssertFalse(ack(slot: 8).matches(cue))
        XCTAssertFalse(ack(cueId: "cue-b").matches(cue))
        XCTAssertFalse(ack(seq: 10).matches(cue))
        XCTAssertFalse(ack(session: "old-session").matches(cue))
        XCTAssertFalse(ack(epoch: 1).matches(cue))
    }

    func testReadinessRequiresMatchingPackageSectionAndFreshSession() {
        let now = Date()
        let ready = ClientReadiness(slot: 1, deviceId: "anonymous", sessionId: "s",
            capability: RehearsalProtocol.capability, showHash: "hash", status: "ready",
            epoch: 0, preparedEventId: 4, receivedAt: now)
        XCTAssertTrue(ready.isReady(session: "s", hash: "hash", event: 4, now: now))
        XCTAssertFalse(ready.isReady(session: "old", hash: "hash", event: 4, now: now))
        XCTAssertFalse(ready.isReady(session: "s", hash: "other", event: 4, now: now))
        XCTAssertFalse(ready.isReady(session: "s", hash: "hash", event: 5, now: now))
        XCTAssertFalse(ready.isReady(session: "s", hash: "hash", event: 4, now: now.addingTimeInterval(19)))
    }

    func testBundledV36PackageDecodesAndRetainsEveryPhonePattern() throws {
        let show = try XCTUnwrap(RehearsalShowMetadata.load())
        XCTAssertTrue(show.valid)
        XCTAssertEqual(show.endpoints.filter { $0.role == "reserve" }.map(\.slot).sorted(), [2, 6, 15, 19, 27, 31])
        let events = try EventRecipeLoader().loadRecipes()
        XCTAssertEqual(events.count, 23)
        XCTAssertTrue(events.allSatisfy { $0.lighting?.slotParts.count == 36 })
        XCTAssertEqual(events.first?.position, "preroll")
    }
}

@MainActor
final class RehearsalOperatorTests: XCTestCase {
    func testFixedPlayNeverStartsPhonePreparation() async throws {
        let state = ConsoleState(networkingAllowed: false)
        state.beatSelectedSlots = [1]
        await state.startBeatTransport(position: 0)
        XCTAssertFalse(state.fixedFlockPreparationRequested)
        XCTAssertFalse(state.beatStartPending)
        XCTAssertTrue(state.fixedGoReceipts.isEmpty)
        XCTAssertNil(state.beatScheduledStart)
        XCTAssertTrue(state.beatStartPrompt.contains("prepare phones first"))
        let row = try XCTUnwrap(state.fixedPreflightRows.first { $0.id == 1 })
        XCTAssertEqual(row.phase, "Offline")
        XCTAssertTrue(row.detail.hasPrefix("No fresh accepted phone hello."))
        XCTAssertFalse(row.ready)
        XCTAssertNil(row.lastHello)
    }

    func testExplicitPrepareDoesNotStartAndEmergencyStopRequiresNewPrepare() async {
        let state = ConsoleState(networkingAllowed: false)
        state.beatSelectedSlots = [1]
        state.requestFixedFlockPreparation(position: 0)
        XCTAssertTrue(state.fixedFlockPreparationRequested)
        XCTAssertFalse(state.beatStartPending)
        XCTAssertTrue(state.fixedGoReceipts.isEmpty)
        XCTAssertNil(state.beatScheduledStart)
        await state.startBeatTransport(position: 0)
        XCTAssertNil(state.beatScheduledStart)
        XCTAssertTrue(state.fixedGoReceipts.isEmpty)
        state.panicAllStop()
        state.requestFixedFlockPreparation(position: 0)
        XCTAssertFalse(state.fixedFlockPreparationRequested)
        XCTAssertFalse(state.fixedPreparationAvailable)
        XCTAssertEqual(state.fixedPreflightRows.first?.phase, "Stopped")
    }

    func testFixedPreflightCannotArmWhileMacOnlyIsPlaying() {
        let state = ConsoleState(networkingAllowed: false)
        state.localScorePlaying = true
        state.requestFixedFlockPreparation(position: 0)
        XCTAssertFalse(state.fixedFlockPreparationRequested)
    }

    func testBenchCannotInventMissingPhonesOrOverrideProductionApproval() async {
        let state = ConsoleState(networkingAllowed: false)
        XCTAssertEqual(state.expectedDeviceCount, 36)
        XCTAssertFalse(state.isBenchSession)
        await state.startBenchSession(slotList: "1, 3")
        XCTAssertFalse(state.isBenchSession)
        XCTAssertEqual(state.expectedDeviceCount, 36)
        XCTAssertFalse(state.canArmStrict)
        XCTAssertFalse(state.canArmCurrentSession)
        XCTAssertFalse(state.armConcertMode(override: true))
    }
    func testPanicDisarmsClearsPreparationAndBlocksOverride() {
        let state = ConsoleState(networkingAllowed: false)
        state.isArmed = true
        state.panicAllStop()
        XCTAssertTrue(state.panicLatched)
        XCTAssertFalse(state.isArmed)
        XCTAssertNil(state.preparedEventId)
        XCTAssertFalse(state.armConcertMode(override: true))
        state.isArmed = true
        XCTAssertFalse(state.isArmed, "A stale binding cannot rearm a stopped session")
    }

    func testTapsUseMonotonicIntervalsAndResetAfterLongPause() {
        let state = ConsoleState(networkingAllowed: false)
        state.tapTempo(at: 100)
        state.tapTempo(at: 100.5)
        state.tapTempo(at: 101)
        XCTAssertEqual(state.tappedTempoBPM, 120, accuracy: 0.01)
        state.tapTempo(at: 110)
        state.tapTempo(at: 111)
        XCTAssertEqual(state.tappedTempoBPM, 60, accuracy: 0.01)
    }
}
