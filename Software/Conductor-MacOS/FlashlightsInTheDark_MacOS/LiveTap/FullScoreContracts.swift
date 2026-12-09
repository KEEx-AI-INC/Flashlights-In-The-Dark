import Foundation

/// OFFLINE CONTRACTS. No audio, sockets, timers, device access, or hidden launch.
enum FullScoreMap {
    static let scoreOrigin = 9.559058823529
    static let transitionQuarter = 116.0
    static let transitionSource = scoreOrigin + transitionQuarter * 60 / 102
    static let scoreEndQuarter = 535.0
    static let scoreEndSource = sourceSeconds(atQuarter: scoreEndQuarter)
    static let electronicsDuration = 441.844458
    static let referenceDuration = 441.856
    static let firstTapQuarter = -28.0
    static let sourceZeroAfterFirstTap = -sourceSeconds(atQuarter: firstTapQuarter)
    static func sourceSeconds(atQuarter q: Double) -> Double {
        guard q.isFinite else { return .nan }
        return q <= transitionQuarter ? scoreOrigin + q * 60 / 102
            : transitionSource + (q - transitionQuarter) * 60 / 72
    }
    static func quarter(atSourceSeconds s: Double) -> Double {
        guard s.isFinite else { return .nan }
        return s <= transitionSource ? (s - scoreOrigin) * 102 / 60
            : transitionQuarter + (s - transitionSource) * 72 / 60
    }
    static func quarterForTap(_ number: Int) -> Double? {
        guard number > 0 else { return nil }
        return firstTapQuarter + Double(number - 1)
    }
    static func sourceInterval(endingAtQuarter q: Double) -> Double {
        sourceSeconds(atQuarter: q) - sourceSeconds(atQuarter: q - 1)
    }
    static func referenceBPM(afterQuarter q: Double) -> Double {
        q < transitionQuarter ? 102 : 72
    }
}

struct AssetIdentity: Equatable {
    let role: String
    let path: String
    let sha256: String
    let duration: Double
    let sourceOrigin: Double
    var isValid: Bool {
        !role.isEmpty && !path.isEmpty && sha256.count == 64
        && sha256.allSatisfy { "0123456789abcdef".contains($0) }
        && duration.isFinite && duration > 0 && sourceOrigin.isFinite && sourceOrigin >= 0
    }
    var sourceEnd: Double { sourceOrigin + duration }
    func sourceTime(playerTime: Double) -> Double { sourceOrigin + playerTime }
    /// Negative means this file has not begun; do not silently clamp and play early.
    func playerTime(sourceTime: Double) -> Double { sourceTime - sourceOrigin }
}

struct DurationContract {
    static let minRate = TempoPolicy.nativeMinimum
    static let maxRate = TempoPolicy.nativeMaximum
    static let armTimeout = 180.0
    let sourceEnd: Double
    let minimumRate: Double
    let completionSlack: Double
    init?(assets: [AssetIdentity], minimumRate: Double = TempoPolicy.nativeMinimum, completionSlack: Double = 2) {
        guard !assets.isEmpty, assets.allSatisfy(\.isValid),
              minimumRate.isFinite, minimumRate == Self.minRate,
              completionSlack.isFinite, (0...5).contains(completionSlack),
              let last = assets.map(\.sourceEnd).max(), last >= FullScoreMap.scoreEndSource else { return nil }
        sourceEnd = last; self.minimumRate = minimumRate; self.completionSlack = completionSlack
    }
    var naturalAudioBound: Double { sourceEnd / minimumRate }
    /// Count-in before source zero is included; no unbounded grace or extended lease.
    var wallBoundFromFirstTap: Double {
        (FullScoreMap.sourceZeroAfterFirstTap + sourceEnd) / minimumRate + completionSlack
    }
    var tailSourceSeconds: Double { sourceEnd - FullScoreMap.scoreEndSource }
    var slowestQuarterSeconds: Double { (60 / 72.0) / minimumRate }
}


/// A clock-domain map. Sample monotonic/deviceTime together around a bounded read.
/// This translates local clocks only; remote calibration is a separate measured map.
struct LocalDeviceClockMap {
    let monotonicSample: Double
    let deviceSample: Double
    let sampledAt: Double
    let uncertainty: Double
    func deviceDeadline(commonLocalDeadline: Double, now: Double, maximumAge: Double = 2) -> Double? {
        guard [monotonicSample, deviceSample, sampledAt, uncertainty, commonLocalDeadline, now, maximumAge].allSatisfy(\.isFinite),
              uncertainty >= 0, maximumAge > 0, monotonicSample >= 0, deviceSample >= 0,
              abs(sampledAt - monotonicSample) <= uncertainty + 0.005,
              sampledAt <= now, now - sampledAt <= maximumAge,
              commonLocalDeadline > now + uncertainty else { return nil }
        let result = deviceSample + (commonLocalDeadline - monotonicSample)
        let deviceNow = deviceSample + (now - monotonicSample)
        guard result.isFinite, deviceNow.isFinite, result > deviceNow + uncertainty else { return nil }
        return result
    }
}
