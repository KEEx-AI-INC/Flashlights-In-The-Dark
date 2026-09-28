import Foundation

/// Reports native API acceptance, never a photometric or acoustic measurement.
struct PhoneOutputStatus: Sendable {
    let slot: Int
    let deviceId: String
    let sessionId: String
    let sequence: Int
    let torchLevel: Double
    let torchStatus: String
    let audioActive: Bool
    let stopped: Bool
    let receivedAt: Date

    func isFresh(at now: Date) -> Bool {
        (0...2).contains(now.timeIntervalSince(receivedAt))
    }
}
