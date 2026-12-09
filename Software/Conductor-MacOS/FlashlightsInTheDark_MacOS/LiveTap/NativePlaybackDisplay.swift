import Foundation

/// UI interpretation of a fresh native source getter, never a conductor prediction.
/// This is not an acoustic measurement or a claim that a tap was performed.
struct NativePlaybackDisplay {
    let status:String
    let quarter:Double?
    let measure:Int?
    let quarterInMeasure:Int?
    let capturedAt:Double?
    let source:Double?
    static func read(_ native:MacRenderSnapshot,expectedGeneration:UInt64?,now:Double,stopped:Bool,rows:[QuarterDisplay])->Self {
        func unavailable(_ status:String)->Self{.init(status:status,quarter:nil,measure:nil,quarterInMeasure:nil,capturedAt:nil,source:nil)}
        guard !stopped else{return unavailable("STOPPED • no live playback beat")}
        guard let expectedGeneration,native.generation==expectedGeneration,native.prepared,native.choirObservationValid,
              [now,native.capturedAt,native.source,native.primerSource,native.localSkew].allSatisfy(\.isFinite),
              native.capturedAt<=now,now-native.capturedAt<=0.100,
              abs(native.localSkew)<=0.150 else{return unavailable("NATIVE POSITION UNAVAILABLE • stale or mismatched observation")}
        guard !native.scheduled,!native.nativeObservationPending,!native.stopPending else{return unavailable("NATIVE START / TRANSACTION / STOP PENDING")}
        guard native.playing,native.nativeProgressing,native.nativeProgressCount>=2,
              native.nativeProgressAt.isFinite,native.nativeEffective.isFinite,
              native.nativeProgressAt>=native.nativeEffective,now>=native.nativeProgressAt,
              now-native.nativeProgressAt<=NativeProgressGate.maximumAge else{return unavailable("NATIVE SOURCE PROGRESS NOT CONFIRMED")}
        guard native.source>=0,native.source<=FullScoreMap.electronicsDuration+0.001 else{return unavailable("NATIVE POSITION OUTSIDE SOURCE")}
        let q=FullScoreMap.quarter(atSourceSeconds:native.source)
        if q>=535-1e-8{return .init(status:"NATIVE TAIL • score audio boundary passed",quarter:q,measure:nil,quarterInMeasure:nil,capturedAt:native.capturedAt,source:native.source)}
        if q<0{return .init(status:"NATIVE COUNT-IN • quarter \(max(1,Int(floor(q))+29)) / 32",quarter:q,measure:nil,quarterInMeasure:nil,capturedAt:native.capturedAt,source:native.source)}
        let integer=floor(q+1e-8)
        guard let row=rows.first(where:{$0.quarter==integer}) else{return unavailable("NATIVE POSITION MISSING SCORE MAP")}
        return .init(status:"NATIVE PLAYBACK • Measure \(row.measure) • quarter \(row.quarterInMeasure) • \(row.meter)",quarter:q,measure:row.measure,quarterInMeasure:row.quarterInMeasure,capturedAt:native.capturedAt,source:native.source)
    }
}

struct RegisteredTapDisplay:Identifiable {
    let id:Int
    let eventTime:Double
    let registeredAt:Double
    let receiptAt:Double
    /// Immutable getter snapshot at registration, not a retrospective target.
    let nativeSourceAtRegistration:Double?
    let predictionAtRegistration:Double?
}
