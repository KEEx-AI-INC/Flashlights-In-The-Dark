import Foundation

@main struct PhoneContinuityPlannerTests {
    static func main() throws {
        let session = UUID(), run = UUID()
        var planner = PhoneTrajectoryPlanner(), checks = 0
        func check(_ value: Bool, _ why: String) { precondition(value, why); checks += 1 }
        func clock(_ at: Double) -> FlockClockCalibration {
            .init(receiverMinusHostSeconds: 5, uncertaintySeconds: 0.002, measuredAtReceiverSeconds: at)
        }
        func packet(_ host: Double, sequence: UInt64, source: Double, rate: Double) -> FlockTimelineEnvelope {
            var value = FlockTimelineEnvelope(sessionID: session, runID: run, epoch: 1, sequence: sequence,
                issuedAtHostSeconds: host, validUntilHostSeconds: host+0.75, runDeadlineHostSeconds: 700,
                phase: sequence == 1 ? .scheduled : .running, confidence: .openingAnchored,
                registeredTapCount: Int(sequence), lastGenuineTapHostSeconds: host, tailDeadlineHostSeconds: nil,
                segments: [.init(revision: sequence, effectiveAtHostSeconds: host, sourceSeconds: source, rate: rate)])
            value.purpose = FlockTimelineContract.nativeBenchPurpose; return value
        }
        let opening = packet(100, sequence: 1, source: -0.3, rate: 1)
        check(try planner.continuityCommands(opening, calibration: clock(105), phoneNow: 105, source: nil, sampledAt: nil) == [.start(phoneSeconds: 105.3, rate: 1)], "opening remains a future single start")
        // Model a phone returning 0.6 seconds behind; no command may seek/replay.
        var phone = 10.0, remote = 10.6, time = 120.0, rate = 1.0
        let initialError = remote-phone
        for step in 0..<100 {
            let target = packet(time-5, sequence: UInt64(step+50), source: remote, rate: 1)
            let commands = try planner.continuityCommands(target, calibration: clock(time), phoneNow: time, source: phone, sampledAt: time)
            for command in commands {
                guard case .rate(let at, let next) = command else { fatalError("Recovery replayed start") }
                check(at-time >= 0.200 && abs(next-1) <= 0.080001, "bounded future rate correction")
                // The old rate persists until the accepted future command.
                phone += rate * (at-time); remote += at-time; time = at
                rate = next
            }
            phone += rate * 0.25; remote += 0.25; time += 0.25
        }
        check(abs(remote-phone) < 0.04 && abs(remote-phone) < initialError/10, "fresh references converge without seeking")
        let stale = packet(time-5, sequence: 200, source: remote, rate: 1)
        check(try planner.continuityCommands(stale, calibration: clock(time-6), phoneNow: time, source: phone, sampledAt: time).isEmpty, "expired calibration cannot steer audio")
        check(try planner.continuityCommands(stale, calibration: clock(time), phoneNow: time, source: phone, sampledAt: time-1).isEmpty, "stale source evidence cannot steer audio")
        var receiver = FlockTimelineReceiver(expectedPurpose: FlockTimelineContract.nativeBenchPurpose)
        check(receiver.prepare(sessionID: session, runID: run, epoch: 1, atReceiverSeconds: 105), "prepare")
        check(receiver.receive(opening, atReceiverSeconds: 105, calibration: clock(105)) == .accepted, "initial reference")
        receiver.continuesThroughNetworkLoss = true
        receiver.tick(atReceiverSeconds: 120, calibration: clock(105))
        check(!receiver.stopped, "holdover exceeds both control lease and calibration age")
        let resumed = packet(115, sequence: 100, source: 20, rate: 0.8)
        check(receiver.receive(resumed, atReceiverSeconds: 120, calibration: clock(120)) == .accepted, "new complete reference recovers after missing revision history")
        receiver.stop("Local Stop")
        _ = receiver.receive(packet(116, sequence: 101, source: 21, rate: 0.8), atReceiverSeconds: 121, calibration: clock(121))
        check(receiver.stopped, "fresh packets never undo Stop")
        print("PASS \(checks) continuity planning assertions; simulated clock and source positions")
    }
}
