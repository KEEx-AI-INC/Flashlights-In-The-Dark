import Foundation

/// Pure musical prediction. Predictions are never inserted as tap observations.
struct MeasureGrid {
    struct Bar { let start:Double; let length:Double }
    let bars:[Bar]
    init?(rows:[QuarterDisplay]) {
        guard rows.count==535, rows.enumerated().allSatisfy({ $0.element.quarter==Double($0.offset) }) else{return nil}
        var result:[Bar]=[]
        for group in Dictionary(grouping:rows,by:{$0.measure}).values.sorted(by:{$0[0].measure<$1[0].measure}) {
            let sorted=group.sorted{$0.quarter<$1.quarter}
            guard let first=sorted.first,first.quarterInMeasure==1,
                  sorted.enumerated().allSatisfy({$0.element.quarterInMeasure==$0.offset+1}),
                  first.meter.split(separator:"/").count==2,
                  let numerator=Double(first.meter.split(separator:"/")[0]),
                  let denominator=Double(first.meter.split(separator:"/")[1]),
                  denominator>0,Double(sorted.count)==numerator*4/denominator else{return nil}
            result.append(.init(start:first.quarter,length:Double(sorted.count)))
        }
        guard result.first?.start==0,result.last.map({$0.start+$0.length})==535 else{return nil}
        bars=result
    }
    func coordinate(_ q:Double)->Double {
        if q<0{return q/4}
        if q>=535{return Double(bars.count)+(q-535)/4}
        guard let index=bars.lastIndex(where:{$0.start<=q})else{return 0}
        return Double(index)+(q-bars[index].start)/bars[index].length
    }
    func quarter(_ coordinate:Double)->Double {
        if coordinate<0{return coordinate*4}
        if coordinate>=Double(bars.count){return 535+(coordinate-Double(bars.count))*4}
        let index=Int(floor(coordinate));return bars[index].start+(coordinate-Double(index))*bars[index].length
    }
    func fourMeasureStart(endingAt q:Double)->Double{quarter(coordinate(q)-4)}
}

struct GenuineBeatObservation {let quarter:Double;let time:Double}
struct BeatAssociation {
    let accepted:Bool
    let quarter:Double?
    let residual:Double
    let explanation:String
    var tempoOnly=false
}

struct ResilientBeatFollower {
    enum ScoreConfidence:String {case openingAnchored="OPENING-ANCHORED",operatorAnchored="OPERATOR ANCHORED",unverified="SCORE UNVERIFIED"}
    enum Mode:String {case following="FOLLOWING TAPS",tempoOnly="TEMPO ONLY",coasting="COASTING • 4-bar average",settling="SETTLING TO WRITTEN",written="WRITTEN TEMPO",reentry="REENTRY • awaiting tempo"}
    static let associationRadius=0.40
    static let coastMeasures=2.0
    static let settlingMeasures=4.0
    static let minimumOffset = -30.0
    static let maximumOffset = 10.0
    struct Prediction {let time:Double;let quarter:Double;let offset:Double}
    let grid:MeasureGrid
    init(grid:MeasureGrid){self.grid=grid}
    private(set) var points:[Prediction]=[]
    private(set) var observations:[GenuineBeatObservation]=[]
    private(set) var acceptedQuarters=Set<Int>()
    private(set) var latestQuarter:Double?
    private(set) var latestTime:Double?
    private(set) var rawInterval:Double?
    private(set) var observedBeatInterval:Double?
    private(set) var averageBeatInterval:Double?
    private(set) var averageOffset=0.0
    private(set) var fastOffset=0.0
    private(set) var mode:Mode = .following
    private(set) var lastAssociation="No tap registered"
    private(set) var lastResidual=0.0
    private(set) var rejectedAssociations=0
    private(set) var associatedCount=0
    private(set) var inferredCount=0
    private(set) var predictedQuarter = -28.0
    private var lastEvidenceQuarter = -28.0
    private var lastEvidenceBar = -7.0
    private var usingReentryAnchor=false
    private var pendingCadenceTime:Double?
    private var feasibleTimestamp:ClosedRange<Double>?
    private(set) var recoveredCadences=0
    private(set) var hasUnverifiedReentry=false
    private(set) var operatorAnchored=false
    private var referenceOriginQuarter = -28.0
    private(set) var scoreUncertaintyReason=""
    private(set) var tempoOnlyCount=0
    private(set) var relativePhaseCount=0
    private(set) var relativePhaseAllowed=false
    private(set) var relativePhaseStatus="Relative phase not established"
    private(set) var tempoObservations:[GenuineBeatObservation]=[]
    private var tempoFeasibleTimestamp:ClosedRange<Double>?
    private var tempoPendingTime:Double?
    var scoreConfidence:ScoreConfidence{hasUnverifiedReentry ? .unverified:(operatorAnchored ? .operatorAnchored:.openingAnchored)}
    var currentOffset:Double{points.last?.offset ?? 0}
    var hasStarted:Bool{!points.isEmpty}
    /// Integrate the two written tempo sections exactly, including a crossing of q116.
    static func advanceQuarter(_ q:Double,seconds:Double,offset:Double)->Double {
        guard seconds>=0 else{return q+seconds*(FullScoreMap.referenceBPM(afterQuarter:q)+offset)/60}
        if q<116 {
            let toBoundary=(116-q)*60/(102+offset)
            if seconds<=toBoundary{return q+seconds*(102+offset)/60}
            return 116+(seconds-toBoundary)*(72+offset)/60
        }
        return q+seconds*(72+offset)/60
    }
    static func duration(from a:Double,to b:Double,offset:Double)->Double {
        guard b>=a else{return .nan}
        let early=max(0,min(b,116)-min(a,116)),late=max(0,b-max(a,116))
        return early*60/(102+offset)+late*60/(72+offset)
    }
    static func fitOffset(from a:Double,to b:Double,duration observed:Double)->Double? {
        guard a.isFinite,b.isFinite,observed.isFinite,b>a,observed>0 else{return nil}
        let fastest=duration(from:a,to:b,offset:maximumOffset),slowest=duration(from:a,to:b,offset:minimumOffset)
        // Per-span endpoint tolerance only. The rolling estimate uses unclipped durations.
        guard observed>=fastest-0.040-1e-8,observed<=slowest+0.040+1e-8 else{return nil}
        var lo=minimumOffset,hi=maximumOffset
        for _ in 0..<48 {let mid=(lo+hi)/2;if duration(from:a,to:b,offset:mid)>observed{lo=mid}else{hi=mid}}
        return (lo+hi)/2
    }
    /// One finite endpoint allowance across the full accepted sequence. It is
    /// not renewed on each interval, so sustained out-of-range timing exhausts it.
    static func admitTimestamp(from a:Double,to b:Double,time:Double,prior:ClosedRange<Double>)->ClosedRange<Double>? {
        let lower=max(prior.lowerBound+duration(from:a,to:b,offset:maximumOffset),time-0.020)
        let upper=min(prior.upperBound+duration(from:a,to:b,offset:minimumOffset),time+0.020)
        guard lower<=upper+1e-8 else{return nil}
        return lower...max(lower,upper)
    }
    func quarter(at time:Double)->Double {
        guard let p=points.last(where:{$0.time<=time}) ?? points.first else{return -28}
        return Self.advanceQuarter(p.quarter,seconds:time-p.time,offset:p.offset)
    }
    private mutating func addPoint(time:Double,quarter:Double,offset:Double) {
        points.removeAll{$0.time>=time}
        points.append(.init(time:time,quarter:quarter,offset:min(10,max(-30,offset))))
        if points.count>800 {points.removeFirst(points.count-800)} // >19 s at native 25 ms, event age max250 ms.
        predictedQuarter=quarter
    }
    mutating func begin(at time:Double) {
        points=[.init(time:time,quarter:-28,offset:0)]
        observations=[.init(quarter:-28,time:time)];acceptedQuarters=[-28];feasibleTimestamp=(time-0.020)...(time+0.020)
        latestQuarter = -28;latestTime=time;associatedCount=1;lastEvidenceQuarter = -28;lastEvidenceBar=grid.coordinate(-28)
        predictedQuarter = -28;lastAssociation="First actual Space anchored count 1"
    }
    /// Explicit operator assertion: one real event, not an interval across the seek.
    /// The renderer anchors separately at its delayed native restart deadline.
    mutating func locate(quarter:Double,eventTime:Double,seedOffset:Double)->Bool {
        guard quarter.isFinite,eventTime.isFinite,seedOffset.isFinite,quarter>=0,quarter<535,
              grid.bars.contains(where:{$0.start==quarter}),(-30...10).contains(seedOffset) else{return false}
        self=ResilientBeatFollower(grid:grid)
        operatorAnchored=true;referenceOriginQuarter=quarter
        points=[.init(time:eventTime,quarter:quarter,offset:seedOffset)]
        observations=[.init(quarter:quarter,time:eventTime)];acceptedQuarters=[Int(quarter)]
        feasibleTimestamp=(eventTime-0.020)...(eventTime+0.020)
        latestQuarter=quarter;latestTime=eventTime;associatedCount=1
        lastEvidenceQuarter=quarter;lastEvidenceBar=grid.coordinate(quarter)
        predictedQuarter=quarter;fastOffset=seedOffset;averageOffset=seedOffset
        lastAssociation="OPERATOR ANCHORED • explicit measure assertion; tempo seed is provisional"
        return true
    }
    private func fallbackOffset(at q:Double)->(Double,Mode) {
        let gap=max(0,grid.coordinate(q)-lastEvidenceBar)
        if gap>=Self.coastMeasures+Self.settlingMeasures{return (0,.written)}
        if gap>=Self.coastMeasures {let p=(gap-Self.coastMeasures)/Self.settlingMeasures;return (averageOffset*(1-p),.settling)}
        // A missing quarter switches to the real four-measure average. No predicted
        // beat is a new measurement and no timeout extends the last observed window.
        if q-lastEvidenceQuarter>1.40{return (averageOffset,.coasting)}
        return (fastOffset,usingReentryAnchor ? .reentry:(hasUnverifiedReentry ? .tempoOnly:.following))
    }
    mutating func advance(to now:Double) {
        guard hasStarted,now.isFinite,let last=points.last,now>=last.time else{return}
        let q=quarter(at:now),state=fallbackOffset(at:q)
        if q<535,grid.coordinate(q)-lastEvidenceBar>=Self.coastMeasures {loseScoreConfidence("At least two measures without usable real references")}
        if hasUnverifiedReentry,q-lastEvidenceQuarter>1.40{relativePhaseAllowed=false;relativePhaseStatus="Relative phase coasting"}
        mode=state.1;addPoint(time:now,quarter:q,offset:state.0)
        let passed=Int(floor(min(535,q-Self.associationRadius)))
        inferredCount=passed >= Int(referenceOriginQuarter) ? max(0,passed-Int(referenceOriginQuarter)+1-acceptedQuarters.filter{$0<=passed}.count):0
    }
    mutating func associate(at timestamp:Double,now:Double)->BeatAssociation {
        guard hasStarted,timestamp.isFinite,now.isFinite,let previousTime=latestTime,let previousQuarter=latestQuarter,
              timestamp>previousTime,now>=timestamp else{return reject("Non-increasing real tap",residual:0)}
        guard previousQuarter<535 else {
            lastAssociation="Actual post-score Space recorded; no further absolute score endpoint exists"
            return .init(accepted:false,quarter:nil,residual:0,explanation:lastAssociation)
        }
        let predicted=quarter(at:timestamp)
        let gapMeasures=grid.coordinate(predicted)-lastEvidenceBar
        if hasUnverifiedReentry || gapMeasures>=Self.coastMeasures {
            loseScoreConfidence("At least two measures without usable real references")
            return observeTempoOnly(at:timestamp,now:now)
        }
        // A nearest prediction is not proof of absolute beat count. Preserve
        // every feasible integer-gap interpretation under the finite timing window.
        // If a pending real point exists, it constrains BOTH spans before promotion;
        // do not assume equal tempi merely to eliminate an otherwise valid history.
        if let window=feasibleTimestamp {
            let elapsed=timestamp-previousTime
            let maximum=min(Int(535-previousQuarter),max(1,Int(ceil(elapsed*112/60))+2))
            var interpretations=0
            if let pending=pendingCadenceTime {
                for firstGap in 1...maximum {
                    let mid=previousQuarter+Double(firstGap)
                    guard let first=Self.admitTimestamp(from:previousQuarter,to:mid,time:pending,prior:window)else{continue}
                    for endGap in (firstGap+1)...(maximum+1) where previousQuarter+Double(endGap)<=535 {
                        if Self.admitTimestamp(from:mid,to:previousQuarter+Double(endGap),time:timestamp,prior:first) != nil{interpretations += 1}
                    }
                }
            }else{
                for gap in 1...maximum {
                    if Self.admitTimestamp(from:previousQuarter,to:previousQuarter+Double(gap),time:timestamp,prior:window) != nil{interpretations += 1}
                }
            }
            if interpretations>1 {
                loseScoreConfidence("Multiple conducted-quarter gaps fit the same actual input timing")
                return observeTempoOnly(at:timestamp,now:now)
            }
        }
        if let pending=pendingCadenceTime,gapMeasures<Self.coastMeasures {
            // Require a unique feasible quarter history across both real spans.
            // Different legal tempi do not invalidate an otherwise unique history.
            // The exhaustive ambiguity check above and cumulative endpoint window
            // still apply; timing slack is never renewed for each interval.
            var fits:[(Int,Int,Double,ClosedRange<Double>)]=[]
            for firstGap in 1...4 {for secondGap in 1...4 {
                let mid=previousQuarter+Double(firstGap),end=mid+Double(secondGap)
                if end<=535,
                   Self.fitOffset(from:previousQuarter,to:mid,duration:pending-previousTime) != nil,
                   Self.fitOffset(from:mid,to:end,duration:timestamp-pending) != nil,
                   let both=Self.fitOffset(from:previousQuarter,to:end,duration:timestamp-previousTime),
                   let prior=feasibleTimestamp,
                   let firstWindow=Self.admitTimestamp(from:previousQuarter,to:mid,time:pending,prior:prior),
                   let secondWindow=Self.admitTimestamp(from:mid,to:end,time:timestamp,prior:firstWindow) {
                    fits.append((firstGap,secondGap,both,secondWindow))
                }
            }}
            if fits.count==1,let fit=fits.first {
                let mid=previousQuarter+Double(fit.0),end=mid+Double(fit.1)
                if abs(predicted-end)<=2.25 {
                    observations.append(.init(quarter:mid,time:pending));observations.append(.init(quarter:end,time:timestamp))
                    acceptedQuarters.insert(Int(mid));acceptedQuarters.insert(Int(end));associatedCount += 2
                    rejectedAssociations=max(0,rejectedAssociations-1);recoveredCadences += 1
                    rawInterval=timestamp-pending;observedBeatInterval=(timestamp-pending)/Double(fit.1)
                    updateAverage(at:end);feasibleTimestamp=fit.3;fastOffset=fit.2;usingReentryAnchor=false;pendingCadenceTime=nil
                    latestQuarter=end;latestTime=timestamp;lastEvidenceQuarter=end;lastEvidenceBar=grid.coordinate(end)
                    lastResidual=predicted-end;addPoint(time:timestamp,quarter:end,offset:fastOffset);advance(to:now)
                    lastAssociation="CADENCE RECOVERED from two real intervals • q\(Int(end)) • audio slews without seeking"
                    return .init(accepted:true,quarter:end,residual:lastResidual,explanation:lastAssociation)
                }
            }
            // The pending recovery failed to explain the very next actual event.
            // Keeping it alive could later promote a stray by silently skipping
            // this contradictory event. Continue bounded tempo following without
            // claiming that a selected cadence restored absolute score position.
            pendingCadenceTime=nil
            loseScoreConfidence("Pending cadence cannot explain the next real input; absolute score remains unverified")
            return observeTempoOnly(at:timestamp,now:now)
        }
        if gapMeasures>=Self.coastMeasures{pendingCadenceTime=nil}
        var candidate=predicted.rounded()
        // Before any tempo has been measured, a unique feasible first span can
        // establish the permitted slow/fast tempo without a nominal-tempo bias.
        // Overlapping one/multiple-beat explanations remain explicitly uncertain.
        let initialAcquisition=associatedCount==1 && predicted-previousQuarter<8
        if initialAcquisition {
            let candidates=(1...8).map{previousQuarter+Double($0)}.filter {
                Self.fitOffset(from:previousQuarter,to:$0,duration:timestamp-previousTime) != nil
            }
            guard candidates.count==1,let only=candidates.first else{
                pendingCadenceTime=timestamp
                return reject("Initial tempo ambiguous; retained real input awaits another interval",residual:predicted-candidate)
            }
            candidate=only
        }
        let residual=predicted-candidate
        lastResidual=residual
        guard candidate>=(-27),candidate<=535 else{return reject("Outside conducted score boundary",residual:residual)}
        let plausibleOne=Self.fitOffset(from:previousQuarter,to:previousQuarter+1,duration:timestamp-previousTime) != nil
        if !initialAcquisition,gapMeasures<Self.coastMeasures,plausibleOne,
           (candidate>previousQuarter+1 || abs(residual)>Self.associationRadius) {
            pendingCadenceTime=timestamp
            return reject("Possible abrupt tempo change versus missed beat; awaiting another real interval",residual:residual)
        }
        guard initialAcquisition || abs(residual)<=Self.associationRadius else{return retainUnverifiedReference(at:timestamp,now:now,reason:"A real input cannot be assigned within the absolute beat window")}
        guard candidate>previousQuarter,!acceptedQuarters.contains(Int(candidate)) else{return retainUnverifiedReference(at:timestamp,now:now,reason:"An increasing real input would repeat or reverse the predicted absolute beat")}
                let elapsed=timestamp-previousTime
        // After a long silence the sole fresh tap establishes phase, not a new
        // tempo measurement based on self-generated intermediate predictions.
        let fitted=Self.fitOffset(from:previousQuarter,to:candidate,duration:elapsed)
        guard let fitted else{return retainUnverifiedReference(at:timestamp,now:now,reason:"A real input span cannot fit the permitted absolute beat history")}
        let nextFeasible:ClosedRange<Double>?
        if let prior=feasibleTimestamp{nextFeasible=Self.admitTimestamp(from:previousQuarter,to:candidate,time:timestamp,prior:prior)}
        else{nextFeasible=nil}
        guard let nextFeasible else{return retainUnverifiedReference(at:timestamp,now:now,reason:"The absolute beat history exhausted its finite timestamp allowance")}
        feasibleTimestamp=nextFeasible
        rawInterval=elapsed
        do {
            observations.append(.init(quarter:candidate,time:timestamp))
            observedBeatInterval=elapsed/(candidate-previousQuarter)
            updateAverage(at:candidate)
            // Two genuine intervals cancel alternating endpoint jitter. A fresh
            // anchor or one observed span gives a direct initial tempo estimate.
            let index=max(0,observations.count-3),start=observations[index]
            let fast=Self.fitOffset(from:start.quarter,to:candidate,duration:timestamp-start.time) ?? fitted
            fastOffset=observations.count<=2 ? fast:0.25*fastOffset+0.75*fast
            usingReentryAnchor=false
        }
        latestQuarter=candidate;latestTime=timestamp;associatedCount += 1;acceptedQuarters.insert(Int(candidate))
        lastEvidenceQuarter=candidate;lastEvidenceBar=grid.coordinate(candidate)
        addPoint(time:timestamp,quarter:candidate,offset:fastOffset)
        advance(to:now)
        lastAssociation="Actual Space associated with q\(Int(candidate)) • gap \(Int(candidate-previousQuarter)) quarter(s)"
        return .init(accepted:true,quarter:candidate,residual:residual,explanation:lastAssociation)
    }
    /// Do not silently discard an increasing physical input, then promote later
    /// intervals as though that excluded event proved the old absolute lineage.
    /// Raw registration is retained separately; this event becomes a real relative
    /// reference. Only a new opening/operator assertion can restore an anchor.
    private mutating func retainUnverifiedReference(at timestamp:Double,now:Double,reason:String)->BeatAssociation {
        pendingCadenceTime=nil
        loseScoreConfidence(reason)
        return observeTempoOnly(at:timestamp,now:now)
    }
    /// Once absolute position is unobservable, real timing can still drive tempo,
    /// but it cannot silently become another confirmed score anchor. These samples
    /// use a relative quarter coordinate in predicted meter, never acceptedQuarters.
    private mutating func observeTempoOnly(at timestamp:Double,now:Double)->BeatAssociation {
        let predicted=quarter(at:timestamp)
        pendingCadenceTime=nil
        if tempoObservations.isEmpty || (tempoObservations.last.map{timestamp-$0.time>Self.duration(from:$0.quarter,to:$0.quarter+8,offset:averageOffset)} ?? true) {
            tempoObservations=[.init(quarter:predicted,time:timestamp)]
            tempoFeasibleTimestamp=(timestamp-0.020)...(timestamp+0.020);tempoPendingTime=nil
            tempoOnlyCount += 1;usingReentryAnchor=true;relativePhaseAllowed=false;relativePhaseStatus="Relative phase awaiting coherent cadence"
            fastOffset=currentOffset;averageOffset=currentOffset
            rawInterval=nil;observedBeatInterval=nil;averageBeatInterval=nil
            lastEvidenceQuarter=predicted;lastEvidenceBar=grid.coordinate(predicted)
            advance(to:now)
            lastAssociation="SCORE UNVERIFIED • real tempo reference recorded; another point is needed. No absolute beat assigned."
            return .init(accepted:false,quarter:nil,residual:0,explanation:lastAssociation,tempoOnly:true)
        }
        guard let prior=tempoObservations.last,let priorWindow=tempoFeasibleTimestamp,timestamp>prior.time else {
            return reject("SCORE UNVERIFIED • non-increasing tempo input",residual:0)
        }
        if let pending=tempoPendingTime {
            var pairs:[(Double,Double,Double,ClosedRange<Double>)]=[]
            for a in 1...4 {for b in 1...4 {
                let mid=prior.quarter+Double(a),end=mid+Double(b)
                if let x=Self.fitOffset(from:prior.quarter,to:mid,duration:pending-prior.time),
                   let y=Self.fitOffset(from:mid,to:end,duration:timestamp-pending),
                   let both=Self.fitOffset(from:prior.quarter,to:end,duration:timestamp-prior.time),abs(x-y)<=8,
                   let w1=Self.admitTimestamp(from:prior.quarter,to:mid,time:pending,prior:priorWindow),
                   let w2=Self.admitTimestamp(from:mid,to:end,time:timestamp,prior:w1){pairs.append((mid,end,both,w2))}
            }}
            if pairs.count==1,let pair=pairs.first {
                tempoPendingTime=nil;rejectedAssociations=max(0,rejectedAssociations-1)
                return commitTempo([.init(quarter:pair.0,time:pending),.init(quarter:pair.1,time:timestamp)],offset:pair.2,window:pair.3,predicted:predicted,now:now)
            }
            relativePhaseAllowed=false;relativePhaseStatus="Relative phase ambiguous"
            return reject("SCORE UNVERIFIED • relative cadence still ambiguous; bounded fallback continues",residual:0)
        }
        let fits=(1...4).compactMap{gap -> (Double,Double,ClosedRange<Double>)? in
            let q=prior.quarter+Double(gap)
            guard let offset=Self.fitOffset(from:prior.quarter,to:q,duration:timestamp-prior.time),
                  let window=Self.admitTimestamp(from:prior.quarter,to:q,time:timestamp,prior:priorWindow) else{return nil}
            return (q,offset,window)
        }
        guard fits.count==1,let fit=fits.first else {
            if fits.count>1{tempoPendingTime=timestamp}
            relativePhaseAllowed=false;relativePhaseStatus="Relative phase awaiting cadence"
            return reject("SCORE UNVERIFIED • tempo span ambiguous; awaiting another real interval",residual:0)
        }
        return commitTempo([.init(quarter:fit.0,time:timestamp)],offset:fit.1,window:fit.2,predicted:predicted,now:now)
    }
    private mutating func commitTempo(_ samples:[GenuineBeatObservation],offset:Double,window:ClosedRange<Double>,predicted:Double,now:Double)->BeatAssociation {
        guard let latest=samples.last else{return reject("No real tempo sample",residual:0)}
        tempoObservations.append(contentsOf:samples);tempoFeasibleTimestamp=window;tempoOnlyCount += samples.count
        let prior=tempoObservations[tempoObservations.count-2]
        rawInterval=latest.time-prior.time;observedBeatInterval=(latest.time-prior.time)/(latest.quarter-prior.quarter)
        updateAverage(at:latest.quarter,using:tempoObservations)
        let cutoff=grid.fourMeasureStart(endingAt:latest.quarter)
        while tempoObservations.count>2,tempoObservations[1].quarter<cutoff{tempoObservations.removeFirst()}
        let start=tempoObservations[max(0,tempoObservations.count-3)]
        let fast=Self.fitOffset(from:start.quarter,to:latest.quarter,duration:latest.time-start.time) ?? offset
        fastOffset=usingReentryAnchor ? fast:0.25*fastOffset+0.75*fast;usingReentryAnchor=false
        lastEvidenceQuarter=predicted;lastEvidenceBar=grid.coordinate(predicted)
        // Absolute score remains unassigned. After two coherent real intervals,
        // only modulo-quarter phase may lock to the nearest predicted grid point.
        var relativeQ=predicted
        relativePhaseAllowed=false
        if tempoObservations.count>=3 {
            let a=tempoObservations[tempoObservations.count-3],b=tempoObservations[tempoObservations.count-2]
            if let first=Self.fitOffset(from:a.quarter,to:b.quarter,duration:b.time-a.time),
               let second=Self.fitOffset(from:b.quarter,to:latest.quarter,duration:latest.time-b.time),
               abs(first-second)<=8,abs(predicted-predicted.rounded())<=Self.associationRadius {
                relativeQ=predicted.rounded();relativePhaseCount += 1;relativePhaseAllowed=true
            }
        }
        relativePhaseStatus=relativePhaseAllowed ? "Relative quarter phase following • absolute score unverified":"Relative phase uncertain • tempo only"
        addPoint(time:latest.time,quarter:relativeQ,offset:fastOffset);advance(to:now)
        lastAssociation="SCORE UNVERIFIED • \(relativePhaseStatus). No absolute score anchor assigned."
        return .init(accepted:false,quarter:nil,residual:0,explanation:lastAssociation,tempoOnly:true)
    }
    private mutating func loseScoreConfidence(_ reason:String) {
        if !hasUnverifiedReentry{scoreUncertaintyReason=reason}
        hasUnverifiedReentry=true
    }
    private mutating func reject(_ reason:String,residual:Double)->BeatAssociation {
        rejectedAssociations += 1;lastAssociation=reason
        return .init(accepted:false,quarter:nil,residual:residual,explanation:reason)
    }
    private mutating func updateAverage(at q:Double,using alternate:[GenuineBeatObservation]?=nil) {
        let samples=alternate ?? observations
        let cutoff=max(-28,grid.fourMeasureStart(endingAt:q))
        var spans:[(Double,Double,Double)]=[]
        for (a,b) in zip(samples,samples.dropFirst()) where b.quarter>cutoff {
            let lo=max(a.quarter,cutoff),hi=b.quarter
            guard hi>lo,let d=Self.fitOffset(from:a.quarter,to:b.quarter,duration:b.time-a.time)else{continue}
            let fraction=Self.duration(from:lo,to:hi,offset:d)/Self.duration(from:a.quarter,to:b.quarter,offset:d)
            spans.append((lo,hi,(b.time-a.time)*fraction))
        }
        guard !spans.isEmpty else{return}
        let observed=spans.reduce(0){$0+$1.2},quarters=spans.reduce(0){$0+$1.1-$1.0}
        var lo = -30.0,hi=10.0
        for _ in 0..<48{let mid=(lo+hi)/2,expected=spans.reduce(0){$0+Self.duration(from:$1.0,to:$1.1,offset:mid)};if expected>observed{lo=mid}else{hi=mid}}
        averageOffset=(lo+hi)/2;averageBeatInterval=observed/quarters
        // Keep the one real endpoint preceding the moving measure boundary.
        if alternate==nil {while observations.count>2,observations[1].quarter<cutoff{observations.removeFirst()}}
    }
}
