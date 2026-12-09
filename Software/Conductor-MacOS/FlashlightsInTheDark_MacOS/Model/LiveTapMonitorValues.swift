import Foundation

/// Presentation-only arithmetic. It never feeds a clock, tempo follower or cue.
struct LiveTapMonitorValues: Equatable {
    let tapIntervalMilliseconds: Double?
    let recentBPM: Double?
    let averageBPM: Double?
    let writtenBPM: Double?
    let deviationPercent: Double?

    init(actualTapInterval: Double?, observedQuarterInterval: Double?, averageQuarterInterval: Double?, writtenBPM: Double?) {
        func positive(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value > 0 else { return nil }
            return value
        }
        tapIntervalMilliseconds = positive(actualTapInterval).flatMap { positive($0 * 1000) }
        recentBPM = positive(observedQuarterInterval).flatMap { positive(60 / $0) }
        averageBPM = positive(averageQuarterInterval).flatMap { positive(60 / $0) }
        self.writtenBPM = positive(writtenBPM)
        if let recentBPM, let written = self.writtenBPM {
            let deviation = (recentBPM / written - 1) * 100
            deviationPercent = deviation.isFinite ? deviation : nil
        } else {
            deviationPercent = nil
        }
    }
}
