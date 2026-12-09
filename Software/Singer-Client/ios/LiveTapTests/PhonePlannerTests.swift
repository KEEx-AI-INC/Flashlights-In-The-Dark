import Foundation

@main struct PhonePlannerTests {
    static func main() throws {
        let session = UUID(), run = UUID()
        let clock = FlockClockCalibration(receiverMinusHostSeconds: 5, uncertaintySeconds: 0.001, measuredAtReceiverSeconds: 105)
        func envelope(_ source: Double, at: Double = 100, seq: UInt64 = 1, segments: [FlockTimelineSegment]? = nil) -> FlockTimelineEnvelope {
            var e = FlockTimelineEnvelope(sessionID: session, runID: run, epoch: 1, sequence: seq, issuedAtHostSeconds: 100, validUntilHostSeconds: 100.75, runDeadlineHostSeconds: 500, phase: .countIn, confidence: .openingAnchored, registeredTapCount: 1, lastGenuineTapHostSeconds: 100, tailDeadlineHostSeconds: nil, segments: segments ?? [.init(revision: 1, effectiveAtHostSeconds: at, sourceSeconds: source, rate: 1)])
            e.purpose = FlockTimelineContract.nativeBenchPurpose; return e
        }
        var tests = 0
        func check(_ yes: Bool, _ why: String) { precondition(yes, why); tests += 1 }
        func rejects(_ why: String, _ body: () throws -> Void) { do { try body(); fatalError("Expected rejection: " + why) } catch { tests += 1 } }
        var planner = PhoneTrajectoryPlanner()
        check(try planner.commands(envelope(-1), calibration: clock, phoneNow: 105).isEmpty, "Cannot schedule outside short lease")
        let commands = try planner.commands(envelope(-0.3), calibration: clock, phoneNow: 105)
        check(commands == [.start(phoneSeconds: 105.3, rate: 1)], "Clock sign and future source zero")
        check(try planner.commands(envelope(-0.3), calibration: clock, phoneNow: 105).isEmpty, "Duplicate must not restart")
        var late = PhoneTrajectoryPlanner()
        rejects("elapsed attack") { _ = try late.commands(envelope(0.1), calibration: clock, phoneNow: 105) }
        var near = PhoneTrajectoryPlanner()
        rejects("near attack") { _ = try near.commands(envelope(-0.05), calibration: clock, phoneNow: 105) }
        let revisions = [FlockTimelineSegment(revision: 1, effectiveAtHostSeconds: 100, sourceSeconds: -0.3, rate: 1), FlockTimelineSegment(revision: 2, effectiveAtHostSeconds: 100.4, sourceSeconds: 0.1, rate: 0.8)]
        rejects("under conservative50ms") { _ = try planner.commands(envelope(-0.3, seq: 2, segments: revisions), calibration: clock, phoneNow: 105.36) }
        var receiver = FlockTimelineReceiver(expectedPurpose: FlockTimelineContract.nativeBenchPurpose)
        check(receiver.prepare(sessionID: session, runID: run, epoch: 1, atReceiverSeconds: 105), "explicit prepare")
        check(receiver.receive(envelope(-0.3), atReceiverSeconds: 105, calibration: clock) == .accepted, "native purpose admitted")
        receiver.tick(atReceiverSeconds: 105.751, calibration: clock)
        check(receiver.stopped, "lease expires independent of tap count")
        _ = receiver.receive(envelope(-0.3), atReceiverSeconds: 105.752, calibration: clock)
        check(receiver.stopped, "lease cannot revive")
        check(!receiver.prepare(sessionID: session, runID: run, epoch: 1, atReceiverSeconds: 106), "same epoch cannot rearm")
        check(receiver.prepare(sessionID: session, runID: UUID(), epoch: 2, atReceiverSeconds: 106), "new epoch explicitly arms")
        check(PhoneCompletionGate.expected(tailAuthorized: true, predictedSource: FlockTimelineContract.sourceEnd, lastObservedSource: FlockTimelineContract.sourceEnd - 0.01), "authorized near-end is normal completion")
        check(!PhoneCompletionGate.expected(tailAuthorized: false, predictedSource: FlockTimelineContract.sourceEnd, lastObservedSource: FlockTimelineContract.sourceEnd - 0.01), "unannounced end is not normal completion")
        check(!PhoneCompletionGate.expected(tailAuthorized: true, predictedSource: FlockTimelineContract.sourceEnd - 0.5, lastObservedSource: FlockTimelineContract.sourceEnd - 0.5), "early silence is not completion")
        check(!PhoneCompletionGate.expected(tailAuthorized: true, predictedSource: FlockTimelineContract.sourceEnd, lastObservedSource: 0), "stale native source is not completion")
        check(PhoneLightReadiness.allowsArm(enabled: true, authorized: true, hasTorch: true, available: true), "authorized available lights may ARM")
        check(!PhoneLightReadiness.allowsArm(enabled: true, authorized: false, hasTorch: true, available: true), "camera denial prevents enabled lights ARM")
        check(!PhoneLightReadiness.allowsArm(enabled: true, authorized: true, hasTorch: false, available: true), "no torch prevents enabled lights ARM")
        check(!PhoneLightReadiness.allowsArm(enabled: true, authorized: true, hasTorch: true, available: false), "unavailable torch prevents enabled lights ARM")
        check(PhoneLightReadiness.allowsArm(enabled: false, authorized: false, hasTorch: false, available: false), "audio only does not need camera")
        let end = FlockTimelineContract.sourceEnd
        check(PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end - 0.01, lastObservedSource: end - 0.02, priorObservationAge: 0.005, observedSource: 0, nativePlaying: true), "EOF reset before playing flag transition is bounded completion")
        check(PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end, nativePlaying: false), "ordinary stopped EOF is completion")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: false, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: 0, nativePlaying: true), "unannounced reset still fails")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end - 0.151, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: 0, nativePlaying: true), "early reset is not hidden")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.201, priorObservationAge: 0.005, observedSource: 0, nativePlaying: true), "stale prior source cannot qualify reset")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: 1, nativePlaying: true), "nonzero discontinuity is still drift")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: .nan, nativePlaying: false), "invalid observation cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: 1, nativePlaying: false), "stopped nonzero reset cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end + 20, nativePlaying: false), "stopped out-of-range source cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end + 0.05, lastObservedSource: end - 0.19, priorObservationAge: 0.750, observedSource: 0, nativePlaying: true), "receiver renewals cannot make stale native history fresh")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: -0.001, observedSource: 0, nativePlaying: false), "regressed native observation clock cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: .nan, observedSource: 0, nativePlaying: false), "missing prior timestamp cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.050001, observedSource: 0, nativePlaying: false), "observation older than50ms cannot complete")
        check(PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.050, observedSource: 0, nativePlaying: true), "freshness boundary accepts qualified reset")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end - 0.151, nativePlaying: false), "stopped source before end window cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end + 0.021, nativePlaying: false), "stopped source beyond end window cannot complete")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end - 0.01, nativePlaying: true), "still playing near end is not terminal")
        check(!PhoneCompletionGate.observedEnd(tailAuthorized: true, predictedSource: end - 0.149, lastObservedSource: end - 0.01, priorObservationAge: 0.005, observedSource: end + 0.019, nativePlaying: false), "near-end current sample still obeys150ms drift limit")
        check(PhoneObservationAdmission.decide(before: 0.005, after: 0.020, previous: 0, start: 0) == .discard, "15ms observation is discarded within fresh history")
        check(PhoneObservationAdmission.decide(before: 0.020, after: 0.035, previous: 0, start: 0) == .discard, "second discard does not renew history")
        check(PhoneObservationAdmission.decide(before: 0.035, after: 0.051, previous: 0, start: 0) == .stop, "repeated discards exhaust50ms freshness")
        check(PhoneObservationAdmission.decide(before: 0.049, after: 0.051, previous: 0, start: 0) == .stop, "late narrow recovery cannot erase stale gap")
        check(PhoneObservationAdmission.decide(before: 0.030, after: 0.035, previous: 0, start: 0) == .accept, "narrow recovery within50ms accepted")
        check(PhoneObservationAdmission.decide(before: 1.005, after: 1.020, previous: .nan, start: 1) == .discard, "initial grace allows bounded discard without invented prior")
        check(PhoneObservationAdmission.decide(before: 1.049, after: 1.052, previous: .nan, start: 1) == .stop, "initial observation must arrive within50ms")
        check(!PhoneObservationAdmission.fresh(now: 1.060, previous: 1.005, start: 1), "early accepted light source expires while later track blocks")
        check(PhoneObservationAdmission.controlFailure(now: 1.02, lease: 1.01, deadline: 2, routeValid: true, pendingRateAt: nil) == .expired, "lease expiring during getter fails closed")
        check(PhoneObservationAdmission.controlFailure(now: 1.02, lease: 2, deadline: 1.01, routeValid: true, pendingRateAt: nil) == .expired, "deadline expiring during getter fails closed")
        check(PhoneObservationAdmission.controlFailure(now: 1.02, lease: 2, deadline: 2, routeValid: false, pendingRateAt: nil) == .expired, "route loss during getter fails closed")
        check(PhoneObservationAdmission.controlFailure(now: 1.031, lease: 2, deadline: 2, routeValid: true, pendingRateAt: 1) == .lateRate, "blocking read cannot hide overdue rate")
        check(PhoneObservationAdmission.decide(before: 0.005, after: 0.020, previous: 0, start: 0) != .accept, "wide EOF zero reset cannot reach completion gate")
        print("PASS \(tests) phone planner and shared STOP/lease tests")
    }
}
