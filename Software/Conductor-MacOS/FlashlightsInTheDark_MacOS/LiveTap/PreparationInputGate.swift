import Foundation

/// Rejects keys generated before joint READY even when AppKit delivers them late.
/// It never buffers/replays keys or advances the musical controller.
struct PreparationInputGate {
    private(set) var readyAt = Double.infinity
    mutating func block() { readyAt = .infinity }
    mutating func ready(at time: Double) { readyAt = time.isFinite ? time : .infinity }
    func permits(eventTime: Double, jointPreparing: Bool) -> Bool {
        !jointPreparing && eventTime.isFinite && readyAt.isFinite && eventTime >= readyAt
    }
}
