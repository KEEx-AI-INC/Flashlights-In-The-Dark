import Foundation

/// A receipt can renew peer health only for the current preparation and an
/// advancing receiver-native observation of a sequence actually submitted.
struct FlockReceiptAdmission {
    private(set) var lastReceiverSeconds = -Double.infinity
    private(set) var lastSequence: UInt64 = 0
    func isUnacknowledgedPretrajectory(_ receipt: FlockReceipt, preparation: FlockPrepare) -> Bool {
        receipt.deviceID == preparation.assignment?.identity.deviceID && lastSequence == 0 && receipt.sequence == nil && !receipt.stopped &&
        receipt.sessionID == preparation.sessionID && receipt.runID == preparation.runID && receipt.epoch == preparation.epoch
    }
    mutating func admit(_ receipt: FlockReceipt, preparation: FlockPrepare,
                        latestSentSequence: UInt64, ready: FlockReady, hostNow: Double) -> Bool {
        guard let assignment = preparation.assignment, ready.assignment == assignment, receipt.deviceID == assignment.identity.deviceID,
              receipt.sessionID == preparation.sessionID, receipt.runID == preparation.runID,
              receipt.epoch == preparation.epoch, let sequence = receipt.sequence,
              sequence > 0, sequence <= latestSentSequence, sequence >= lastSequence,
              receipt.receiverSeconds.isFinite, receipt.receiverSeconds > lastReceiverSeconds,
              hostNow.isFinite else { return false }
        let receiverNow = hostNow + ready.receiverMinusHostSeconds
        let age = receiverNow - receipt.receiverSeconds
        guard age >= -ready.clockUncertaintySeconds,
              age <= FlockTimelineContract.maximumLease + ready.clockUncertaintySeconds,
              receipt.nativeBridgeUncertaintySeconds.map({ $0 >= 0 && $0 <= 0.020 }) ?? true else { return false }
        lastReceiverSeconds = receipt.receiverSeconds; lastSequence = sequence
        return true
    }
}
