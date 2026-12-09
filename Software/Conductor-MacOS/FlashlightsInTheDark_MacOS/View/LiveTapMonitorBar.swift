import SwiftUI

/// Persistent, read-only performance chrome. Uses the existing published samples;
/// no new timer, audio query, network query or keyboard handler is introduced.
struct LiveTapMonitorBar: View {
    @ObservedObject var tap: LocalPracticeState
    let enabled: Bool

    private var hasLiveEstimate: Bool {
        enabled && !tap.stopping && tap.core.phase != .stopped && tap.core.registeredTaps > 0
    }

    private var values: LiveTapMonitorValues {
        let events = tap.registeredTapHistory
        let gap = events.count >= 2 ? events[events.count - 1].eventTime - events[events.count - 2].eventTime : nil
        return LiveTapMonitorValues(
            actualTapInterval: enabled ? gap : nil,
            observedQuarterInterval: enabled ? tap.core.rawInterval : nil,
            averageQuarterInterval: enabled ? tap.core.averageInterval : nil,
            writtenBPM: enabled && !tap.stopping && tap.core.phase != .stopped ? FullScoreMap.referenceBPM(afterQuarter: tap.core.predictedQuarter) : nil)
    }

    private func number(_ value: Double?, _ format: String = "%.1f") -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: format, value)
    }

    private func position(_ quarter: Double?) -> String {
        guard enabled, let quarter, quarter.isFinite else { return "—" }
        if quarter < 0 { return "Count \(max(1, Int(floor(quarter)) + 29)) / 32" }
        if quarter >= 535 { return "Final tail" }
        guard let row = tap.score.first(where: { $0.quarter == floor(quarter + 1e-8) }) else { return "—" }
        return "M\(row.measure) · q\(row.quarterInMeasure)"
    }

    private var status: String {
        guard enabled else { return "Fixed tempo · tap monitoring inactive" }
        if tap.stopping { return "Stopping" }
        if tap.preparing { return "Preparing" }
        switch tap.core.phase {
        case .stopped: return tap.core.registeredTaps > 0 ? "Stopped · last run" : "Stopped"
        case .armed: return "Mac ready · phone readiness is in Phones"
        case .tail, .tailPending: return "Final tail"
        default:
            if tap.core.follower?.hasUnverifiedReentry == true { return "Score estimate uncertain" }
            switch tap.core.follower?.mode {
            case .coasting: return "Coasting · four-measure average"
            case .settling: return "Settling toward written tempo"
            case .written: return "Following written tempo"
            case .reentry: return "Waiting for a fresh tempo"
            case .tempoOnly: return "Following tempo · position estimated"
            default: return "Following Space taps"
            }
        }
    }

    var body: some View {
        let value = values
        LiveTapMonitorReadout(display: .init(
            status: status,
            tapCount: enabled ? "\(tap.core.registeredTaps) actual taps · quarter-note pulse" : "Fixed-tempo monitoring",
            uncertain: enabled && tap.core.follower?.hasUnverifiedReentry == true,
            values: [
                number(value.tapIntervalMilliseconds, "%.0f") + (value.tapIntervalMilliseconds == nil ? "" : " ms"),
                number(value.recentBPM), number(value.averageBPM), number(value.writtenBPM, "%.0f"),
                number(value.deviationPercent, "%+.1f") + (value.deviationPercent == nil ? "" : "%"),
                position(enabled ? tap.actualPlayback.quarter : nil),
                position(hasLiveEstimate ? tap.core.predictedQuarter : nil)
            ]))
    }
}
