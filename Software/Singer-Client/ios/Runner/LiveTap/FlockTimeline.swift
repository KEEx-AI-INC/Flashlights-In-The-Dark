import Foundation

/// Versioned bounded Live Tap trajectory contract. Output authority remains in native adapters.
/// It has no socket, audio, torch, timer, wall-clock or device operations. Successful
/// admission is software validation, not proof of physical sound or light.
enum FlockTimelineContract {
    static let version = "flock-live-tap-trajectory-1.2.1"
    static let purpose = "shadow-validation"
    static let nativeBenchPurpose = "live-tap-performance-1.2.1"
    static let manifestSHA256 = "29be42bad4ac63903ee68d0f8ac9342f41abaa00a856656dc8f2ab47835c7e56"
    static let contentManifestSHA256 = "8502daf280bcf3fa7036440255af256fc657b82f5bc902c4c89c021a734ea5c6"
    static let beatTransportSHA256 = "2f7760c98ade01f6396f901135438fe26973cb637a8a72c00be63573ac82e54f"
    static let spatialLightPlanSHA256 = "ba234d41fd395b297ad5ef23a3824a26ff49d85de0194d0196bb4aecfcdbdeb4"
    static let minimumRate = 42.0 / 72.0 - 0.05
    static let maximumRate = 82.0 / 72.0 + 0.05
    static let maximumLease = 0.750
    static let maximumClockAge = 5.0
    static let maximumClockUncertainty = 0.020
    static let maximumSegments = 16
    static let maximumBytes = 8192
    static let sourceOrigin = 9.559058823529
    static let earliestSource = sourceOrigin - 28.0 * 60.0 / 102.0
    static let sourceEnd = 441.844458
    static let maximumRunDuration = (sourceEnd - earliestSource) / minimumRate + 2
}

enum FlockTimelinePhase: String, Codable { case countIn, scheduled, running, tail, stopped }
enum FlockScoreConfidence: String, Codable { case openingAnchored, operatorAnchored, unverified }

struct FlockTimelineSegment: Codable, Equatable {
    let revision: UInt64
    let effectiveAtHostSeconds: Double
    let sourceSeconds: Double
    let rate: Double
    func source(atHostSeconds time: Double) -> Double {
        sourceSeconds + (time - effectiveAtHostSeconds) * rate
    }
}

struct FlockTimelineEnvelope: Codable, Equatable {
    var protocolVersion = FlockTimelineContract.version
    var purpose = FlockTimelineContract.purpose
    var manifestSHA256 = FlockTimelineContract.manifestSHA256
    let sessionID: UUID
    let runID: UUID
    let epoch: UInt64
    let sequence: UInt64
    let issuedAtHostSeconds: Double
    let validUntilHostSeconds: Double
    let runDeadlineHostSeconds: Double
    let phase: FlockTimelinePhase
    let confidence: FlockScoreConfidence
    let registeredTapCount: Int
    let lastGenuineTapHostSeconds: Double?
    let tailDeadlineHostSeconds: Double?
    let segments: [FlockTimelineSegment]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= FlockTimelineContract.maximumBytes else { throw FlockTimelineError.invalid("Packet exceeds byte bound") }
        return data
    }

    static func decoded(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= FlockTimelineContract.maximumBytes else { throw FlockTimelineError.invalid("Packet exceeds byte bound") }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func validate(expectedPurpose: String = FlockTimelineContract.purpose) throws {
        guard protocolVersion == FlockTimelineContract.version,
              purpose == expectedPurpose,
              [FlockTimelineContract.purpose, FlockTimelineContract.nativeBenchPurpose].contains(expectedPurpose),
              manifestSHA256 == FlockTimelineContract.manifestSHA256 else {
            throw FlockTimelineError.invalid("Incompatible capability, purpose or score manifest")
        }
        guard epoch > 0, sequence > 0,
              [issuedAtHostSeconds, validUntilHostSeconds, runDeadlineHostSeconds].allSatisfy({ $0.isFinite && $0 >= 0 }),
              registeredTapCount >= 0, registeredTapCount <= 100_000 else {
            throw FlockTimelineError.invalid("Invalid identity, timestamp or tap count")
        }
        if let tap = lastGenuineTapHostSeconds {
            guard tap.isFinite, tap >= 0, tap <= issuedAtHostSeconds, registeredTapCount > 0 else { throw FlockTimelineError.invalid("Invalid genuine-tap provenance") }
        } else if registeredTapCount > 0 { throw FlockTimelineError.invalid("Missing genuine-tap provenance") }
        if phase == .stopped {
            guard segments.isEmpty, tailDeadlineHostSeconds == nil else { throw FlockTimelineError.invalid("STOP must contain no pending trajectory") }
            return
        }
        guard registeredTapCount > 0,
              validUntilHostSeconds > issuedAtHostSeconds,
              validUntilHostSeconds - issuedAtHostSeconds <= FlockTimelineContract.maximumLease + 1e-9,
              validUntilHostSeconds <= runDeadlineHostSeconds,
              runDeadlineHostSeconds - issuedAtHostSeconds <= FlockTimelineContract.maximumRunDuration + 1e-6,
              !segments.isEmpty, segments.count <= FlockTimelineContract.maximumSegments else {
            throw FlockTimelineError.invalid("Invalid finite run, lease or segment bound")
        }
        if phase == .tail {
            guard let tail = tailDeadlineHostSeconds, tail.isFinite,
                  tail > issuedAtHostSeconds, tail <= runDeadlineHostSeconds else { throw FlockTimelineError.invalid("Missing finite tail deadline") }
        } else if tailDeadlineHostSeconds != nil { throw FlockTimelineError.invalid("Unexpected tail deadline") }
        for (index, segment) in segments.enumerated() {
            guard segment.revision > 0,
                  [segment.effectiveAtHostSeconds, segment.sourceSeconds, segment.rate].allSatisfy(\.isFinite),
                  segment.effectiveAtHostSeconds >= 0,
                  segment.effectiveAtHostSeconds <= validUntilHostSeconds,
                  segment.sourceSeconds >= FlockTimelineContract.earliestSource - 1e-6,
                  segment.sourceSeconds <= FlockTimelineContract.sourceEnd,
                  segment.rate >= FlockTimelineContract.minimumRate - 1e-9,
                  segment.rate <= FlockTimelineContract.maximumRate + 1e-9 else {
                throw FlockTimelineError.invalid("Invalid trajectory segment")
            }
            if index > 0 {
                let prior = segments[index - 1]
                guard segment.revision > prior.revision, segment.effectiveAtHostSeconds > prior.effectiveAtHostSeconds else { throw FlockTimelineError.invalid("Unordered trajectory") }
                let predicted = prior.source(atHostSeconds: segment.effectiveAtHostSeconds)
                let silentCorrection = phase == .countIn && predicted < 0 && segment.sourceSeconds < 0
                guard silentCorrection || abs(predicted - segment.sourceSeconds) <= 1e-6 else { throw FlockTimelineError.invalid("Discontinuous sounding trajectory") }
            }
        }
    }
}

enum FlockTimelineError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let message): return message } }
}

/// The sign and units are explicit: receiver = Mac host + receiverMinusHostSeconds.
/// All timestamps are monotonic seconds. These values must eventually come from
/// measured calibration; the integrated shadow observer labels its identity map synthetic.
struct FlockClockCalibration: Equatable {
    let receiverMinusHostSeconds: Double
    let uncertaintySeconds: Double
    let measuredAtReceiverSeconds: Double

    func hostInterval(atReceiverSeconds now: Double) -> ClosedRange<Double>? {
        guard [receiverMinusHostSeconds, uncertaintySeconds, measuredAtReceiverSeconds, now].allSatisfy(\.isFinite),
              now >= measuredAtReceiverSeconds, measuredAtReceiverSeconds >= 0,
              now - measuredAtReceiverSeconds <= FlockTimelineContract.maximumClockAge,
              uncertaintySeconds >= 0, uncertaintySeconds <= FlockTimelineContract.maximumClockUncertainty else { return nil }
        let center = now - receiverMinusHostSeconds
        let lower = center - uncertaintySeconds, upper = center + uncertaintySeconds
        guard lower.isFinite, upper.isFinite, lower >= 0 else { return nil }
        return lower...upper
    }
}

enum FlockTimelineAdmission: Equatable {
    case accepted, duplicate, ignoredStale, stopped, rejected(String)
}

/// A serial reference receiver, not a real-time native renderer or authenticated peer.
/// Epochs must be prepared explicitly while stopped. No packet can clear STOP or
/// authorize a mid-run seek. Leases are renewed only by genuinely newer packets.
struct FlockTimelineReceiver {
    let expectedPurpose: String
    init(expectedPurpose: String = FlockTimelineContract.purpose) { self.expectedPurpose = expectedPurpose }
    var continuesThroughNetworkLoss = false
    private(set) var stopped = true
    private(set) var reason = "Not prepared"
    private(set) var acceptedCount = 0
    private(set) var lastEnvelope: FlockTimelineEnvelope?
    private var sessionID: UUID?
    private var runID: UUID?
    private var epoch: UInt64 = 0
    private var lastReceiverTime: Double?
    private var pinnedRunDeadline: Double?
    private var prepareDeadlineReceiverSeconds = 0.0

    mutating func prepare(sessionID: UUID, runID: UUID, epoch: UInt64, atReceiverSeconds now: Double) -> Bool {
        guard stopped, now.isFinite, now >= 0, epoch > self.epoch else { return false }
        self.sessionID = sessionID; self.runID = runID; self.epoch = epoch
        lastReceiverTime = now; lastEnvelope = nil; pinnedRunDeadline = nil
        prepareDeadlineReceiverSeconds = now + 180
        acceptedCount = 0; stopped = false; reason = "Prepared shadow receiver; no output"
        return true
    }

    mutating func stop(_ reason: String) { stopped = true; self.reason = reason }

    mutating func tick(atReceiverSeconds now: Double, calibration: FlockClockCalibration) {
        guard !stopped else { return }
        if continuesThroughNetworkLoss, let envelope = lastEnvelope {
            guard now.isFinite, let prior = lastReceiverTime, now >= prior else { stop("Receiver clock regressed"); return }
            lastReceiverTime = now
            // Retained offset is only a finite run bound, never fresh synchronization evidence.
            if now - calibration.receiverMinusHostSeconds >= envelope.runDeadlineHostSeconds { stop("Original finite run expired") }
            return
        }
        guard let prior = lastReceiverTime, now >= prior,
              let host = calibration.hostInterval(atReceiverSeconds: now) else { stop("Clock unavailable or regressed"); return }
        lastReceiverTime = now
        guard let envelope = lastEnvelope else {
            if now >= prepareDeadlineReceiverSeconds { stop("Silent preparation expired") }
            return
        }
        if host.upperBound >= envelope.validUntilHostSeconds { stop("Control lease expired") }
        if host.upperBound >= envelope.runDeadlineHostSeconds { stop("Original finite run expired") }
        if let tail = envelope.tailDeadlineHostSeconds, host.upperBound >= tail { stop("Finite tail expired") }
    }

    mutating func receive(_ envelope: FlockTimelineEnvelope, atReceiverSeconds now: Double, calibration: FlockClockCalibration) -> FlockTimelineAdmission {
        // A foreign/old epoch is ignored before clock sampling and cannot stop a new run.
        guard envelope.sessionID == sessionID, envelope.runID == runID, envelope.epoch == epoch else { return .rejected("Unprepared or stale session/run/epoch") }
        do { try envelope.validate(expectedPurpose: expectedPurpose) } catch { stop(String(describing: error)); return .rejected(reason) }
        // Matching STOP dominates ordering and lease expiry. It cannot be undone by reconnect.
        if envelope.phase == .stopped { stop("Matching controller STOP"); return .stopped }
        guard !stopped else { return .rejected("STOP is latched; explicit new epoch required") }
        if continuesThroughNetworkLoss && calibration.hostInterval(atReceiverSeconds: now) == nil { return .ignoredStale }
        tick(atReceiverSeconds: now, calibration: calibration)
        guard !stopped, let host = calibration.hostInterval(atReceiverSeconds: now) else { return .rejected(reason) }
        // Reordered traffic must not expire or otherwise rewrite the CURRENT lease.
        if let last = lastEnvelope {
            if envelope.sequence < last.sequence { return .ignoredStale }
            if envelope.sequence == last.sequence {
                if envelope == last { return .duplicate }
                stop("Conflicting duplicate sequence"); return .rejected(reason)
            }
        }
        if continuesThroughNetworkLoss && host.upperBound >= envelope.validUntilHostSeconds { return .ignoredStale }
        guard envelope.issuedAtHostSeconds <= host.upperBound,
              host.upperBound < envelope.validUntilHostSeconds,
              host.upperBound < envelope.runDeadlineHostSeconds else { stop("Future-issued or expired trajectory"); return .rejected(reason) }
        if let last = lastEnvelope {
            guard envelope.issuedAtHostSeconds >= last.issuedAtHostSeconds,
                  envelope.registeredTapCount >= last.registeredTapCount,
                  envelope.runDeadlineHostSeconds == pinnedRunDeadline else { stop("Regressed evidence or changed original run deadline"); return .rejected(reason) }
            if envelope.registeredTapCount == last.registeredTapCount {
                guard envelope.lastGenuineTapHostSeconds == last.lastGenuineTapHostSeconds else { stop("Keepalive rewrote genuine-tap evidence"); return .rejected(reason) }
            } else if let previousTap = last.lastGenuineTapHostSeconds, let nextTap = envelope.lastGenuineTapHostSeconds {
                guard nextTap > previousTap else { stop("Increasing tap count has no newer physical event"); return .rejected(reason) }
            }
            if last.phase == .tail && envelope.phase != .tail { stop("Tail cannot return to running"); return .rejected(reason) }
            let phaseOrder: [FlockTimelinePhase: Int] = [.countIn: 0, .scheduled: 1, .running: 2, .tail: 3, .stopped: 4]
            guard phaseOrder[envelope.phase, default: 0] >= phaseOrder[last.phase, default: 0] else { stop("Transport phase regressed without a new epoch"); return .rejected(reason) }
            if last.confidence == .unverified && envelope.confidence != .unverified { stop("Absolute score confidence requires a new operator/opening epoch"); return .rejected(reason) }
            if last.confidence == .operatorAnchored && envelope.confidence == .openingAnchored { stop("Operator anchor cannot become an opening anchor"); return .rejected(reason) }
            if let previousTail = last.tailDeadlineHostSeconds, previousTail != envelope.tailDeadlineHostSeconds { stop("Tail deadline changed"); return .rejected(reason) }
            if let priorRevision = last.segments.last?.revision, let nextRevision = envelope.segments.last?.revision, nextRevision < priorRevision { return .ignoredStale }
            for segment in envelope.segments {
                if !continuesThroughNetworkLoss, segment.revision <= (last.segments.last?.revision ?? 0),
                   !last.segments.contains(where: { $0.revision == segment.revision }) {
                    stop("Retired or previously unknown old revision reintroduced"); return .rejected(reason)
                }
                if let old = last.segments.first(where: { $0.revision == segment.revision }), old != segment {
                    stop("A trajectory revision changed its meaning"); return .rejected(reason)
                }
            }
            // Any newly introduced sounding segment must continue the previously known
            // source trajectory. Unknown discontinuities require a new prepared epoch.
            for segment in envelope.segments where !continuesThroughNetworkLoss && segment.revision > (last.segments.last?.revision ?? 0) {
                guard let prior = last.segments.last(where: { $0.effectiveAtHostSeconds <= segment.effectiveAtHostSeconds }) else {
                    stop("New revision has no known continuity anchor"); return .rejected(reason)
                }
                let tailCancelsPending = envelope.phase == .tail && last.phase != .tail &&
                    segment.effectiveAtHostSeconds >= last.issuedAtHostSeconds &&
                    segment.effectiveAtHostSeconds <= envelope.issuedAtHostSeconds
                guard segment.effectiveAtHostSeconds > (last.segments.last?.effectiveAtHostSeconds ?? -1) || tailCancelsPending else {
                    stop("New revision rewrites an existing scheduled interval"); return .rejected(reason)
                }
                do {
                    let predicted = prior.source(atHostSeconds: segment.effectiveAtHostSeconds)
                    let silentCorrection = last.phase == .countIn && envelope.phase == .countIn && predicted < 0 && segment.sourceSeconds < 0
                    // Check only the first new segment here; following new segments were
                    // checked together by validate(), including any intermediate rates.
                    guard silentCorrection || abs(predicted - segment.sourceSeconds) <= 1e-6 else { stop("Unprepared trajectory discontinuity"); return .rejected(reason) }
                    break
                }
            }
        }
        if pinnedRunDeadline == nil { pinnedRunDeadline = envelope.runDeadlineHostSeconds }
        lastEnvelope = envelope; acceptedCount += 1
        reason = "Shadow trajectory accepted; no phone output"
        return .accepted
    }

    func predictedSource(atReceiverSeconds now: Double, calibration: FlockClockCalibration) -> ClosedRange<Double>? {
        guard !stopped, let envelope = lastEnvelope,
              let host = calibration.hostInterval(atReceiverSeconds: now), host.upperBound < envelope.validUntilHostSeconds,
              host.upperBound < envelope.runDeadlineHostSeconds,
              let lowerSegment = envelope.segments.last(where: { $0.effectiveAtHostSeconds <= host.lowerBound }),
              let upperSegment = envelope.segments.last(where: { $0.effectiveAtHostSeconds <= host.upperBound }) else { return nil }
        if let tail = envelope.tailDeadlineHostSeconds, host.upperBound >= tail { return nil }
        let lower = lowerSegment.source(atHostSeconds: host.lowerBound)
        let upper = upperSegment.source(atHostSeconds: host.upperBound)
        guard lower.isFinite, upper.isFinite, lower <= upper, upper <= FlockTimelineContract.sourceEnd else { return nil }
        return lower...upper
    }
}
