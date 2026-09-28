import XCTest
@testable import FlashlightsInTheDark

final class PremiereTests: XCTestCase {
    func testParticipationIsPrivateEvidenceNotAnAssignment() throws {
        let empty = ParticipationDocument()
        XCTAssertTrue(empty.isValid)
        XCTAssertTrue(empty.seats.isEmpty)
        XCTAssertTrue(empty.suppliedPhones.isEmpty)
        var document = empty
        document.seats["r1c1"] = ParticipationRecord(status: .confirmed, setupNote: "Update needed", evidence: "Operator confirmed")
        document.suppliedPhones = [SuppliedPhone(id: "loaner-1", label: "Phone 1", record: ParticipationRecord(status: .proven))]
        XCTAssertTrue(document.isValid)
        let roundTrip = try JSONDecoder().decode(ParticipationDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(roundTrip, document)
        XCTAssertTrue(PremiereRosterDocument.anonymous.seats.allSatisfy { $0.endpoint == nil })
        document.seats["r1c13"] = ParticipationRecord(status: .prospective)
        XCTAssertFalse(document.isValid, "The empty place in Clare's arrangement is not a singer.")
        document.seats.removeValue(forKey: "r1c13")
        document.suppliedPhones.append(document.suppliedPhones[0])
        XCTAssertFalse(document.isValid, "Duplicate supplied phones must not inflate the tally.")
    }
    func testPhoneStatusExpiresAfterTwoSecondsAndRejectsFutureReceipt() {
        let now = Date()
        let report = PhoneOutputStatus(slot: 1, deviceId: "test", sessionId: "test", sequence: 1,
            torchLevel: 1, torchStatus: "accepted", audioActive: false, stopped: false, receivedAt: now)
        XCTAssertTrue(report.isFresh(at: now.addingTimeInterval(2)))
        XCTAssertFalse(report.isFresh(at: now.addingTimeInterval(2.001)))
        XCTAssertFalse(report.isFresh(at: now.addingTimeInterval(-1)))
    }
    func testPrivateDraftHasCompleteShapeWithoutInventedAssignments() {
        let draft = PremiereRosterDocument.anonymous
        XCTAssertEqual(draft.seats.count, 59)
        XCTAssertTrue(draft.issues(endpoints: [], requireAssignments: false).isEmpty)
        XCTAssertTrue(draft.seats.allSatisfy { $0.name.isEmpty && $0.endpoint == nil && !$0.reviewed })
        XCTAssertFalse(draft.issues(endpoints: [], requireAssignments: true).isEmpty)
    }

    func testInvalidRosterCannotBeImportedOrApproved() {
        var draft = PremiereRosterDocument.anonymous
        draft.seats[0].endpoint = 1
        draft.seats[1].endpoint = 1
        XCTAssertFalse(draft.issues(endpoints: [], requireAssignments: false).isEmpty)
        draft = .anonymous
        draft.seats[0].id = "unstable"
        XCTAssertFalse(draft.issues(endpoints: [], requireAssignments: false).isEmpty)
        draft = .anonymous
        draft.seats.removeLast()
        XCTAssertFalse(draft.issues(endpoints: [], requireAssignments: false).isEmpty)
    }

    func testIntentInterpolationMatchesHeldAndLinearPhoneFrames() throws {
        let frames = try JSONDecoder().decode([EventLightKeyframe].self, from: Data(#"[{"atMs":0,"level":0},{"atMs":1000,"level":1,"interpolation":"step"},{"atMs":2000,"level":0}]"#.utf8))
        XCTAssertEqual(StageLightLevel.value(frames, elapsedMs: -1), 0)
        XCTAssertEqual(StageLightLevel.value(frames, elapsedMs: 500), 0.5)
        XCTAssertEqual(StageLightLevel.value(frames, elapsedMs: 1500), 1)
        XCTAssertEqual(StageLightLevel.value(frames, elapsedMs: 2000), 0)
        XCTAssertEqual(StageLightLevel.value(frames, elapsedMs: .nan), 0)
    }
}

@MainActor final class PremiereOperatorTests: XCTestCase {
    func testParticipationPersistsSeparatelyWithPrivatePermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = ParticipationRegistry(directory: directory)
        registry.document.seats["r2c1"] = ParticipationRecord(status: .prospective)
        registry.save()
        let file = directory.appendingPathComponent("participation.json")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let restored = ParticipationRegistry(directory: directory)
        XCTAssertEqual(restored.record(for: "r2c1").status, .prospective)
        XCTAssertEqual(restored.record(for: "r2c2").status, .unrecorded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("approved.json").path))
    }
    func testMonitoringDefaultsOffAndPrimerBankChangeDisarms() {
        let state = ConsoleState(networkingAllowed: false)
        XCTAssertFalse(state.macAudioMonitoring)
        state.dryPrimerTones = true
        XCTAssertFalse(state.isArmed)
        XCTAssertNil(state.preparedEventId)
        XCTAssertEqual(state.preparedDeviceCount, 0)
    }
}
