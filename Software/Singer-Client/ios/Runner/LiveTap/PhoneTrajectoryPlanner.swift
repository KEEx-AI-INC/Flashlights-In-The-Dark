import Foundation

/// This planner produces commands, not evidence of native or acoustic progression.
struct PhoneTrajectoryPlanner {
    enum Command: Equatable { case start(phoneSeconds: Double, rate: Double); case rate(phoneSeconds: Double, rate: Double) }
    private(set) var started = false
    private var scheduledStart: Double?
    private var lastRevision: UInt64 = 0
    private var frozenTailRevision: UInt64?
    private var lastCorrectionAt = -Double.infinity
    private var correctionRate = 1.0
    mutating func continuityCommands(_ envelope: FlockTimelineEnvelope, calibration: FlockClockCalibration,
                                     phoneNow: Double, source: Double?, sampledAt: Double?) throws -> [Command] {
        if !started { return try commands(envelope, calibration: calibration, phoneNow: phoneNow) }
        guard let host = calibration.hostInterval(atReceiverSeconds: phoneNow),
              host.upperBound < envelope.validUntilHostSeconds,
              phoneNow - lastCorrectionAt >= 0.200,
              let source, source.isFinite, let sampledAt, sampledAt <= phoneNow,
              phoneNow - sampledAt <= 0.050 else { return [] }
        let at = phoneNow + 0.250
        guard at > (scheduledStart ?? .infinity),
              let target = envelope.segments.last(where: { $0.effectiveAtHostSeconds <= at - calibration.receiverMinusHostSeconds }) else { return [] }
        let desired = target.source(atHostSeconds: at - calibration.receiverMinusHostSeconds)
        let predicted = source + (at - sampledAt) * correctionRate
        let adjustment = max(-0.08, min(0.08, (desired - predicted) / 4.0))
        let rate = max(FlockTimelineContract.minimumRate, min(FlockTimelineContract.maximumRate, target.rate + adjustment))
        lastCorrectionAt = phoneNow; correctionRate = rate
        return [.rate(phoneSeconds: at, rate: rate)]
    }
    mutating func reset() { self = Self() }
    mutating func commands(_ envelope: FlockTimelineEnvelope, calibration: FlockClockCalibration, phoneNow: Double) throws -> [Command] {
        guard let interval = calibration.hostInterval(atReceiverSeconds: phoneNow) else { throw error("Clock calibration expired") }
        guard envelope.phase != .stopped else { throw error("Stopped trajectory") }
        // Tap-score confidence is presentation/recovery metadata. The audio
        // opening is independently established below by a future source-zero
        // crossing. Receiver admission still verifies every trajectory revision,
        // continuity, session, clock, lease and finite deadline.
        if let frozenTailRevision, (envelope.segments.last?.revision ?? 0) > frozenTailRevision {
            throw error("Rate revision after immutable tail freeze")
        }
        if envelope.phase == .tail && frozenTailRevision == nil { frozenTailRevision = envelope.segments.last?.revision }
        let offset = calibration.receiverMinusHostSeconds
        var commands: [Command] = []
        if !started {
            // Find the source-zero crossing in the currently declared piecewise trajectory.
            var crossing: (Double, FlockTimelineSegment)?
            for (i, segment) in envelope.segments.enumerated() {
                let zero = segment.effectiveAtHostSeconds - segment.sourceSeconds / segment.rate
                let next = i + 1 < envelope.segments.count ? envelope.segments[i + 1].effectiveAtHostSeconds : Double.infinity
                if zero >= segment.effectiveAtHostSeconds && zero < next { crossing = (zero, segment); break }
            }
            if let (zero, segment) = crossing {
                guard zero > interval.upperBound + 0.100 else { throw error("Elapsed or too-late source-zero attack; new epoch required") }
                // Do not schedule past the currently authorized control lease.
                if zero + calibration.uncertaintySeconds < envelope.validUntilHostSeconds {
                    commands.append(.start(phoneSeconds: zero + offset, rate: segment.rate))
                    started = true; scheduledStart = zero + offset; lastRevision = segment.revision; correctionRate = segment.rate
                }
            } else if let active = envelope.segments.last(where: { $0.effectiveAtHostSeconds <= interval.upperBound }), active.source(atHostSeconds: interval.upperBound) >= 0 {
                throw error("Elapsed source cannot be joined")
            }
        }
        if started {
            for segment in envelope.segments where segment.revision > lastRevision {
                let at = segment.effectiveAtHostSeconds + offset
                guard at >= (scheduledStart ?? .infinity) else { throw error("Prestart correction after native schedule; rearm required") }
                guard segment.effectiveAtHostSeconds - interval.upperBound >= FlockWireContract.minimumSchedulingLeadSeconds else { throw error("Rate revision has less than 50ms conservative lead") }
                commands.append(.rate(phoneSeconds: at, rate: segment.rate)); lastRevision = segment.revision
            }
        }
        return commands
    }
    private func error(_ text: String) -> NSError { NSError(domain: "PhoneTrajectory", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}

/// Bounded native end classification, not acoustic evidence or early-silence permission.
enum PhoneCompletionGate {
    /// AVAudioPlayer may reset currentTime to zero before isPlaying flips false.
    /// Accept that ordering only inside the already bounded, authorized EOF window.
    static func observedEnd(tailAuthorized: Bool, predictedSource: Double, lastObservedSource: Double,
                            priorObservationAge: Double, observedSource: Double, nativePlaying: Bool) -> Bool {
        guard priorObservationAge.isFinite, (0...0.050).contains(priorObservationAge),
              observedSource.isFinite, observedSource >= 0 else { return false }
        let zeroReset = observedSource <= 1.0 / 48_000.0
        let stoppedNearEnd = !nativePlaying &&
            observedSource >= FlockTimelineContract.sourceEnd - 0.150 &&
            observedSource <= FlockTimelineContract.sourceEnd + 0.020 &&
            abs(observedSource - predictedSource) <= 0.150
        return (zeroReset || stoppedNearEnd) &&
            expected(tailAuthorized: tailAuthorized, predictedSource: predictedSource, lastObservedSource: lastObservedSource)
    }
    static func expected(tailAuthorized: Bool, predictedSource: Double, lastObservedSource: Double) -> Bool {
        tailAuthorized && predictedSource.isFinite && lastObservedSource.isFinite &&
        abs(predictedSource - FlockTimelineContract.sourceEnd) <= 0.150 &&
        lastObservedSource >= FlockTimelineContract.sourceEnd - 0.200 &&
        lastObservedSource <= FlockTimelineContract.sourceEnd + 0.020
    }
}

enum PhoneLightReadiness {
    static func allowsArm(enabled: Bool, authorized: Bool, hasTorch: Bool, available: Bool) -> Bool {
        !enabled || (authorized && hasTorch && available)
    }
}

/// A slow read is not evidence of drift or EOF. It may be discarded only while
/// the last admitted observation (or the first-start grace) remains fresh.
enum PhoneObservationAdmission {
    enum Decision: Equatable { case accept, discard, stop }
    enum ControlFailure: String {
        case expired = "Lease/deadline/route lost after native observation"
        case lateRate = "Rate application over 30ms late after native observation"
    }
    static func controlFailure(now: Double, lease: Double, deadline: Double, routeValid: Bool, pendingRateAt: Double?) -> ControlFailure? {
        guard now.isFinite, lease.isFinite, deadline.isFinite, now < lease, now < deadline, routeValid else { return .expired }
        if let pendingRateAt, !pendingRateAt.isFinite || now - pendingRateAt > 0.030 { return .lateRate }
        return nil
    }
    static let maximumBracket = 0.010
    static let maximumAge = 0.050
    static func fresh(now: Double, previous: Double, start: Double) -> Bool {
        let anchor = previous.isFinite ? previous : start
        return now.isFinite && anchor.isFinite && now >= anchor && now - anchor <= maximumAge
    }
    static func decide(before: Double, after: Double, previous: Double, start: Double) -> Decision {
        guard before.isFinite, after.isFinite, after >= before,
              fresh(now: after, previous: previous, start: start) else { return .stop }
        return after - before > maximumBracket ? .discard : .accept
    }
}

/// Pinned component selection. Master gain is deliberately irrelevant to which
/// requested resources prepare. Authored availability stays separate (for example,
/// a Shadow lane has no primer resource). An empty selection uses a silent clock.
enum PhoneComponentSelection {
    static func requested(_ levels: FlockMixerLevels) -> Set<String> {
        Set([("electronics", levels.electronics), ("primers", levels.primers),
             ("cantamus", levels.cantamus), ("metronome", levels.metronome),
             ("reference", levels.reference), ("strings", levels.strings)]
            .filter { $0.1 > 0 }.map { $0.0 })
    }
    static func prepared(available: Set<String>, levels: FlockMixerLevels) -> Set<String> {
        let selected = requested(levels).intersection(available)
        return selected.isEmpty ? ["clock"] : selected
    }
    static func permitsMix(available: Set<String>, prepared: Set<String>, levels: FlockMixerLevels) -> Bool {
        requested(levels).intersection(available).isSubset(of: prepared)
    }
}

/// Retry a missing probe without modifying the prior clock measurement or lease.
enum PhoneClockTimeoutPolicy {
    static func canRetry(previous: FlockClockCalibration?, at time: Double, rejected: Int) -> Bool {
        rejected >= 0 && previous?.hostInterval(atReceiverSeconds: time) != nil
    }
}
