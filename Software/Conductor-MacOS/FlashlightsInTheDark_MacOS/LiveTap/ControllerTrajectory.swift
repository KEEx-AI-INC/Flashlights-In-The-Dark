import Foundation

/// Controller-owned source trajectory. Continuous except an explicit operator locator.
struct ControllerSegment: Equatable {
    let revision: Int
    let effective: Double
    let source: Double
    let rate: Double
    func position(at time: Double) -> Double { source + (time-effective)*rate }
}
struct ControllerTrajectory {
    private(set) var segments: [ControllerSegment] = []
    private(set) var revision = 0
    var active: Bool { !segments.isEmpty }
    mutating func reset() { segments=[];revision=0 }
    mutating func begin(at time: Double) {
        revision=1;segments=[.init(revision:1,effective:time,source:FullScoreMap.sourceSeconds(atQuarter:-28),rate:1)]
    }
    /// A successful explicit native locator starts a new discontinuity epoch.
    /// Old pending segments are discarded, never replayed after the seek.
    mutating func locate(source:Double,rate:Double,effective:Double)->Bool {
        guard source.isFinite,source>=0,source<FullScoreMap.scoreEndSource,
              effective.isFinite,TempoPolicy.acceptsNative(rate) else{return false}
        revision += 1;segments=[.init(revision:revision,effective:effective,source:source,rate:rate)];return true
    }
    func segment(at time: Double) -> ControllerSegment? { segments.last(where:{$0.effective <= time}) ?? segments.first }
    func source(at time: Double) -> Double { segment(at:time)?.position(at:time) ?? .nan }
    func rate(at time: Double) -> Double { segment(at:time)?.rate ?? 1 }
    mutating func append(rate:Double,effective:Double) -> ControllerSegment? {
        guard active, rate.isFinite, TempoPolicy.acceptsNative(rate),effective.isFinite,
              let previous=segments.last,effective>previous.effective else {return nil}
        let s=source(at:effective);revision += 1
        let next=ControllerSegment(revision:revision,effective:effective,source:s,rate:rate)
        segments.append(next);return next
    }
    /// Tail cancels unapplied revisions, retaining the model's current source position.
    /// Actual render phase is validated separately; no observed-source re-anchor.
    mutating func freezeTail(rate:Double,at time:Double)->Bool {
        guard active,time.isFinite,rate.isFinite,TempoPolicy.acceptsNative(rate) else{return false}
        let currentSource=source(at:time)
        segments.removeAll(where:{$0.effective>time});revision += 1
        segments.append(.init(revision:revision,effective:time,source:currentSource,rate:rate));return true
    }
    /// Explicit prediction correction during SILENCE only. Caller must prove no START
    /// was committed and both renderers are silent. This never changes an audio player.
    mutating func reanchorSilent(rate:Double,effective:Double,source:Double)->ControllerSegment? {
        guard active,rate.isFinite,TempoPolicy.acceptsNative(rate),effective.isFinite,source.isFinite,
              source<0,self.source(at:effective)<0,let previous=segments.last,effective>previous.effective else{return nil}
        revision += 1
        let next=ControllerSegment(revision:revision,effective:effective,source:source,rate:rate)
        segments.append(next);return next
    }
    /// START only adds a continuous point. It never rewrites a past source origin.
    mutating func pinSourceZero(at time: Double) -> ControllerSegment? {
        guard abs(source(at:time)) < 0.000001 else { return nil }
        let rate=rate(at:time); revision += 1
        let point=ControllerSegment(revision:revision,effective:time,source:0,rate:rate)
        segments.append(point);return point
    }
    func sourceZeroDeadline(after now:Double) -> Double? {
        guard active else {return nil}
        let s=source(at:now),r=rate(at:now)
        guard s<0,r>0 else {return nil}
        // Future rate segments are already known and continuous.
        var cursor=now
        for segment in segments where segment.effective>now {
            if source(at:segment.effective)>=0 {return cursor-source(at:cursor)/rate(at:cursor)}
            cursor=segment.effective
        }
        return cursor-source(at:cursor)/rate(at:cursor)
    }
}
struct PhaseMonitor {
    private(set) var consecutive=0
    private(set) var latest:Double?
    mutating func sample(error:Double,uncertainty:Double)->Bool {
        guard error.isFinite,uncertainty.isFinite,uncertainty>=0 else{return true}
        latest=error
        let conservative=max(0,abs(error)-uncertainty)
        if conservative>0.300{return true}
        consecutive=conservative>0.150 ? consecutive+1:0
        return consecutive>=3
    }
}
struct PeerClockCalibration {
    let id:String
    let offset:Double // phone - Mac
    let uncertainty:Double
    let measuredAt:Double
    static func probe(t0:Double,t1:Double,t2:Double,t3:Double)->PeerClockCalibration? {
        guard [t0,t1,t2,t3].allSatisfy(\.isFinite),t3>=t0,t2>=t1 else{return nil}
        let rtt=(t3-t0)-(t2-t1)
        guard rtt>=0,rtt<=0.040 else{return nil}
        return .init(id:UUID().uuidString,offset:((t1-t0)+(t2-t3))/2,uncertainty:rtt/2,measuredAt:t3)
    }
    func fresh(at now:Double)->Bool {now>=measuredAt && now-measuredAt<=5 && uncertainty<=0.020}
}
struct QuarterDisplay: Decodable {
    let quarter:Double
    let measure:Int
    let quarterInMeasure:Int
    let meter:String
    let sourceSeconds:Double
    let tapNumberFromOpening:Int
}
struct ScoreDisplayManifest:Decodable {let quarterOnsets:[QuarterDisplay]}
