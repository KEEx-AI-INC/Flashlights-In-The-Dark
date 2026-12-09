import Foundation

/// Performance limits are additive BPM offsets, not one fixed source-rate clamp.
enum TempoPolicy {
    static let correctionHeadroom = 0.05
    static let nativeMinimum = 42.0 / 72.0 - correctionHeadroom
    static let nativeMaximum = 82.0 / 72.0 + correctionHeadroom
    static var nativeRange:ClosedRange<Double>{nativeMinimum...nativeMaximum}
    static func incomingBPM(at quarter:Double)->Double {quarter<=116 ? 102:72}
    static func outgoingBPM(at quarter:Double)->Double {quarter<116 ? 102:72}
    static func requestedRange(endingAt quarter:Double)->ClosedRange<Double>{let bpm=incomingBPM(at:quarter);return (bpm-30)/bpm...(bpm+10)/bpm}
    static func acceptsRequest(_ rate:Double,endingAt quarter:Double)->Bool {let range=requestedRange(endingAt:quarter);return rate.isFinite && rate>=range.lowerBound-0.000001 && rate<=range.upperBound+0.000001}
    static func actuatorRange(after quarter:Double)->ClosedRange<Double>{let bpm=outgoingBPM(at:quarter);return ((bpm-30)/bpm-correctionHeadroom)...((bpm+10)/bpm+correctionHeadroom)}
    static func acceptsNative(_ rate:Double)->Bool {rate.isFinite && rate>=nativeMinimum-0.000001 && rate<=nativeMaximum+0.000001}
    /// At the written tempo boundary, predict the same additive BPM deviation.
    /// This is a future rate prediction, never a source-time seek or a claim to infer arbitrary rubato.
    static func predictOutgoingRate(_ incomingRate:Double,at quarter:Double)->Double {
        let incoming=incomingBPM(at:quarter),outgoing=outgoingBPM(at:quarter)
        guard incoming != outgoing else{return incomingRate}
        let offset=incoming*(incomingRate-1)
        return (outgoing+min(10,max(-30,offset)))/outgoing
    }
}

/// A bounded performance-timing allowance, not a change to raw event timestamps.
/// There must remain a sequence within the nominal BPM limits whose tap times are
/// each within ±20 ms of actual events. Sustained out-of-range tempo exhausts this
/// finite window instead of being silently clamped forever.
struct TempoAdmission {
    static let timingWindow = 0.020
    private(set) var lower:Double?
    private(set) var upper:Double?
    mutating func admit(timestamp:Double,quarter:Double)->Bool {
        guard timestamp.isFinite,quarter.isFinite else{return false}
        let observedLower=timestamp-Self.timingWindow,observedUpper=timestamp+Self.timingWindow
        guard let oldLower=lower,let oldUpper=upper else{lower=observedLower;upper=observedUpper;return true}
        let bpm=TempoPolicy.incomingBPM(at:quarter)
        let nextLower=max(oldLower+60/(bpm+10),observedLower)
        let nextUpper=min(oldUpper+60/(bpm-30),observedUpper)
        guard nextLower<=nextUpper+1e-9 else{return false}
        lower=nextLower;upper=max(nextLower,nextUpper);return true
    }
}
