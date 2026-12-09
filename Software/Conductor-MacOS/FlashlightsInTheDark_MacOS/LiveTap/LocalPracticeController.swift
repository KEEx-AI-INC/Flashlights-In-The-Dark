import Foundation

struct LocalPracticeOutput {
    var begin=false
    var start:ControllerSegment?
    var rate:ControllerSegment?
    var stop=false
    var tail=false
    var jointTail:ControllerSegment?
    var registeredTap=false
    var locator:LocatorRequest?
    var analysisID:Int?
}

/// Pure bounded lifecycle. Actual key registration is independent of score inference.
struct ResilientRunFence {
    enum Phase:String {case stopped,armed,conducting,finishingTail}
    private(set) var phase:Phase = .stopped
    private(set) var generation:UInt64=0
    private(set) var firstTap:Double?
    private(set) var lastTap:Double?
    private(set) var registeredTaps=0
    private(set) var wallDeadline=0.0
    private(set) var armDeadline=0.0
    private(set) var reason="launch-silent"
    private var lastClock=0.0
    mutating func arm(now:Double)->Bool {
        guard phase == .stopped,now.isFinite else{return false}
        generation &+= 1;phase = .armed;firstTap=nil;lastTap=nil;registeredTaps=0
        armDeadline=now+180;wallDeadline=0;lastClock=now;reason="silently-armed";return true
    }
    mutating func register(timestamp:Double,now:Double,repeated:Bool)->Bool {
        guard !repeated,timestamp.isFinite,now.isFinite,(0...0.250).contains(now-timestamp),timestamp>=lastClock-0.250 else{return false}
        tick(now:now)
        guard phase == .armed || phase == .conducting || phase == .finishingTail else{return false}
        if let lastTap,timestamp-lastTap<0.150{return false}
        if firstTap==nil{firstTap=timestamp;wallDeadline=timestamp+LocalPracticeController.duration.wallBoundFromFirstTap;phase = .conducting}
        registeredTaps += 1;lastTap=timestamp;return true
    }
    mutating func beginTail(){guard phase == .conducting else{return};phase = .finishingTail}
    mutating func tick(now:Double){
        guard now.isFinite,now>=lastClock else{stop("clock-regressed");return}
        lastClock=now
        if phase == .armed,now>=armDeadline{stop("arm-expired")}
        if (phase == .conducting || phase == .finishingTail),now>=wallDeadline{stop("finite-wall-limit")}
    }
    mutating func stop(_ why:String){generation &+= 1;phase = .stopped;reason=why}
}

/// LOCAL ONLY. Native renderer has its own generation/route/control-health fence.
struct LocalPracticeController {
    enum Phase:String {case stopped="STOPPED",armed="READY • Space starts count-in",beginPending="FIRST SPACE REGISTERED • native begin pending",counting="COUNT-IN",scheduled="SOURCE ZERO SCHEDULED",running="PLAYING",locatorPending="LOCATOR COMMAND PENDING",relocating="RELOCATING • scheduled native restart",tailPending="FREEZING LOCAL TAIL",tail="TAIL • no taps required"}
    static let duration=DurationContract(assets:[AssetIdentity(role:"electronics",path:"demon-core-stereo.wav",sha256:"1e816f597c97cfcec7b47e9add92dc094855de7722148e74fcf94b6f7d7d542b",duration:FullScoreMap.electronicsDuration,sourceOrigin:0)])!
    var jointScheduling = false
    static let controllerLease=0.750
    static let maximumPendingLocatorWait=0.350
    private(set) var phase:Phase = .stopped
    private(set) var fence=ResilientRunFence()
    private(set) var trajectory=ControllerTrajectory()
    private(set) var follower:ResilientBeatFollower?
    private(set) var locator:MeasureLocator?
    private(set) var pendingLocator:LocatorRequest?
    private(set) var locatorCommits=0
    private(set) var locatorTempoAssumption=""
    private(set) var locatorRestartDelay=0.0
    private(set) var locatorEffective:Double?
    private(set) var locatorTarget:MeasureLocator.Target?
    private(set) var message="Prepare silently. First actual Space anchors the opening."
    private(set) var quarter:Double?
    private(set) var requestedRate=1.0
    private(set) var plannedRate=1.0
    private(set) var tapPhase=0.0
    private(set) var renderPhase=0.0
    private(set) var tailDeadline:Double?
    private(set) var startSegment:ControllerSegment?
    private(set) var route:UInt32=0
    private(set) var preparedGeneration:UInt64=0
    private(set) var renderGeneration:UInt64?
    private(set) var selectedQuarter = -28.0
    private(set) var registrationStatus="No Space recorded"
    private struct DeferredTap {let id:Int;let timestamp:Double;let run:UInt64;let renderer:UInt64}
    private var deferredTaps:[DeferredTap]=[]
    private var pendingLocatorTaps:[DeferredTap]=[]
    private var pendingBeginTaps:[DeferredTap]=[]
    private var armedAt=0.0
    private var lastRateUpdate=0.0
    private var lastRenderCheck=0.0
    private var renderMonitor=PhaseMonitor()
    var acceptedTaps:Int{follower?.associatedCount ?? 0}
    var registeredTaps:Int{fence.registeredTaps}
    var inferredBeats:Int{follower?.inferredCount ?? 0}
    var uncertainTaps:Int{follower?.rejectedAssociations ?? 0}
    var rawInterval:Double?{follower?.observedBeatInterval}
    var averageInterval:Double?{follower?.averageBeatInterval}
    var predictedQuarter:Double{follower?.predictedQuarter ?? selectedQuarter}
    var followMode:String{guard let follower,follower.hasStarted else{return "NO MUSICAL CLOCK"};let mode=follower.mode.rawValue;return follower.hasUnverifiedReentry ? "SCORE UNVERIFIED • "+mode:(follower.operatorAnchored ? "OPERATOR ANCHORED • "+mode:mode)}
    var tempoOnlyReferences:Int{follower?.tempoOnlyCount ?? 0}
    var timingToleranceUsed:Bool{abs(follower?.lastResidual ?? 0)>0.25}
    var active:Bool {phase == .beginPending || phase == .counting || phase == .scheduled || phase == .running || phase == .locatorPending || phase == .relocating || phase == .tailPending || phase == .tail}
    var lastTap:Double?{fence.lastTap}
    var wallDeadline:Double{fence.wallDeadline}
    mutating func configure(rows:[QuarterDisplay])->Bool {
        guard phase == .stopped,let grid=MeasureGrid(rows:rows)else{return false}
        follower=ResilientBeatFollower(grid:grid);locator=MeasureLocator(rows:rows);return locator != nil
    }
    mutating func arm(local:MacRenderSnapshot,now:Double)->Bool {
        guard phase == .stopped,let grid=follower?.grid,local.prepared,local.choirObservationValid,!local.playing,!local.scheduled,local.route>0,local.generation>max(preparedGeneration,renderGeneration ?? 0),selectedQuarter == -28 else{message="Verified score, opening and new silent native preparation are required.";return false}
        let storedLocator=locator, storedJointScheduling=jointScheduling
        self=LocalPracticeController();jointScheduling=storedJointScheduling;follower=ResilientBeatFollower(grid:grid);locator=storedLocator;locator?.clear("Opening reset; no measure staged");route=local.route;preparedGeneration=local.generation;armedAt=now
        guard fence.arm(now:now)else{return false}
        phase = .armed;message="READY. No output until first genuine Space. That Space starts count 1 and its local tick.";return true
    }
    mutating func confirmNativeBegin(generation:UInt64)->Bool {
        guard phase == .beginPending,renderGeneration==nil,generation==preparedGeneration+1 else{return false}
        renderGeneration=generation;phase = .counting
        deferredTaps=pendingBeginTaps.map{.init(id:$0.id,timestamp:$0.timestamp,run:fence.generation,renderer:generation)};pendingBeginTaps.removeAll();return true
    }
    private func validNative(_ local:MacRenderSnapshot,now:Double)->Bool {
        local.prepared && local.choirObservationValid && local.route==route && local.generation==(renderGeneration ?? preparedGeneration)
            && [local.source,local.primerSource,local.rate,local.primerRate,local.capturedAt,local.localSkew].allSatisfy(\.isFinite)
            && (!active || (local.capturedAt<=now && now-local.capturedAt<=0.100 && abs(local.localSkew)<=0.150))
    }
    mutating func tap(timestamp:Double,now:Double,repeated:Bool=false,local:MacRenderSnapshot,deferAnalysis:Bool=false)->LocalPracticeOutput {
        guard !repeated,[timestamp,now].allSatisfy(\.isFinite),(0...0.250).contains(now-timestamp),phase == .armed || active else{return .init()}
        guard timestamp>=armedAt else{registrationStatus="Pre-ready key ignored";return .init()}
        guard phase == .beginPending || phase == .locatorPending || validNative(local,now:now)else{return stop("Local generation, route or fresh native observation changed before tap")}
        if let lastTap,timestamp-lastTap<0.150{registrationStatus="Double/repeated strike ignored; no tick or beat";return .init()}
        let first=fence.firstTap==nil
        guard fence.register(timestamp:timestamp,now:now,repeated:repeated)else{return fence.phase == .stopped ? stop(fence.reason):.init()}
        registrationStatus="Actual Space \(registeredTaps) recorded"
        if first {
            guard !local.playing,!local.scheduled else{return stop("Sounding renderer before first Space")}
            follower?.begin(at:timestamp);quarter = -28;trajectory.begin(at:timestamp);phase = .beginPending
            message="First actual Space: count 1. Predicted beats may continue if later taps are missed."
            return .init(begin:true,registeredTap:true)
        }
        if phase == .beginPending {
            guard let first=fence.firstTap,now-first<=Self.maximumPendingLocatorWait else{return stop("Native begin exceeded pending deadline")}
            if pendingBeginTaps.count<64{pendingBeginTaps.append(.init(id:registeredTaps,timestamp:timestamp,run:fence.generation,renderer:0))}
            registrationStatus="Actual Space recorded while native begin is pending; monitor request waits for admission"
            return .init(registeredTap:true)
        }
        if phase == .locatorPending {
            guard let request=pendingLocator,now-request.eventTime<=Self.maximumPendingLocatorWait else{return stop("Locator command exceeded pending deadline")}
            if pendingLocatorTaps.count<64 {pendingLocatorTaps.append(.init(id:registeredTaps,timestamp:timestamp,run:fence.generation,renderer:renderGeneration ?? 0))}
            registrationStatus="Actual Space recorded during locator command; inference waits for result"
            return .init(registeredTap:true)
        }
        if let staged=locator?.staged {
            let target=locator?.consume(runGeneration:fence.generation,renderGeneration:renderGeneration ?? 0)
            guard phase == .running,local.playing,!local.scheduled,let target,
                  NativeLocatorPolicy.canFinish(source:target.source,now:now,wallDeadline:wallDeadline),
                  now-timestamp<=NativeLocatorPolicy.maximumEventAge else {
                locator?.clear("Locator refused: live playing state, fresh event or original remaining-time budget is insufficient. Music continues.")
                message=locator?.status ?? "Locator refused"
                if canAnalyzePendingTaps{return queueOrAnalyzeTap(timestamp:timestamp,now:now,local:local,deferAnalysis:deferAnalysis)}
                return .init(registeredTap:true)
            }
            let targetWritten=FullScoreMap.referenceBPM(afterQuarter:target.quarter)
            var seed=targetWritten
            if let follower,let interval=follower.observedBeatInterval,interval.isFinite,interval>0,
               let evidenceTime=follower.tempoObservations.last?.time ?? follower.latestTime,
               now-evidenceTime<=2*interval,
               follower.mode == .following || follower.mode == .tempoOnly {
                let measured=60/interval;seed=min(targetWritten+10,max(targetWritten-30,measured))
                locatorTempoAssumption=String(format:"Recent actual quarter tempo %.2f BPM, clamped to target %.2f BPM; provisional until fresh intervals",measured,seed)
            }else{locatorTempoAssumption=String(format:"No fresh real cadence: target written %.2f BPM is the provisional seed",seed)}
            let request=LocatorRequest(target:target,eventTime:timestamp,eventID:registeredTaps,receivedAt:now,rate:seed/targetWritten,offset:seed-targetWritten,oldRenderGeneration:staged.renderGeneration,runGeneration:fence.generation)
            pendingLocator=request;phase = .locatorPending;pendingLocatorTaps.removeAll();deferredTaps.removeAll()
            return .init(registeredTap:true,locator:request)
        }
        if phase == .relocating {
            message="Actual Space recorded during scheduled restart; no extra locator or inferred cadence"
            return .init(registeredTap:true)
        }
        if phase == .tail || phase == .tailPending {
            registrationStatus="Actual Space recorded in tail; no score/rate change"
            return .init(registeredTap:true)
        }
        return queueOrAnalyzeTap(timestamp:timestamp,now:now,local:local,deferAnalysis:deferAnalysis)
    }
    private mutating func queueOrAnalyzeTap(timestamp:Double,now:Double,local:MacRenderSnapshot,deferAnalysis:Bool)->LocalPracticeOutput {
        if deferAnalysis {
            let id=registeredTaps
            if deferredTaps.count>=64 {deferredTaps.removeFirst();registrationStatus += " • older timing analysis dropped"}
            deferredTaps.append(.init(id:id,timestamp:timestamp,run:fence.generation,renderer:renderGeneration ?? 0))
            return .init(registeredTap:true,analysisID:id)
        }
        var output=analyzeTap(timestamp:timestamp,now:now,local:local)
        output.registeredTap=true
        return output
    }
    /// Raw registration and native tick occur before this later, generation-fenced pass.
    var canAnalyzePendingTaps:Bool{phase == .counting || phase == .scheduled || phase == .running}
    var pendingAnalysisID:Int?{deferredTaps.first?.id}
    mutating func analyzeRegisteredTap(id:Int,renderGeneration expected:UInt64,now:Double,local:MacRenderSnapshot)->LocalPracticeOutput {
        guard canAnalyzePendingTaps,let pending=deferredTaps.first,pending.id==id,pending.renderer==expected,renderGeneration==expected else{return .init()}
        deferredTaps.removeFirst()
        guard pending.run==fence.generation,pending.renderer==renderGeneration,
              phase == .counting || phase == .scheduled || phase == .running else{return .init()}
        guard now.isFinite,(0...0.250).contains(now-pending.timestamp) else{
            message="Registered Space retained, but delayed inference did not steer playback";return .init()
        }
        guard validNative(local,now:now)else{return stop("Fresh native observation lost before deferred timing analysis")}
        return analyzeTap(timestamp:pending.timestamp,now:now,local:local)
    }
    private mutating func analyzeTap(timestamp:Double,now:Double,local:MacRenderSnapshot)->LocalPracticeOutput {
        let association=follower!.associate(at:timestamp,now:now)
        message=association.explanation
        if association.accepted,let q=association.quarter {
            quarter=q;tapPhase=trajectory.source(at:timestamp)-FullScoreMap.sourceSeconds(atQuarter:q)
            if abs(tapPhase)>0.150{message += String(format:" • source phase %+.0f source ms (audio %@); easing without a seek",tapPhase*1000,tapPhase>0 ? "ahead":"behind")}
        }
        return updateRate(now:now,local:local,force:association.accepted || association.tempoOnly)
    }
    mutating func editLocator(_ text:String){locator?.edit(text)}
    @discardableResult mutating func stageLocator()->Bool {
        locator?.stage(runGeneration:fence.generation,renderGeneration:renderGeneration ?? 0,live:phase == .running && pendingLocator==nil) ?? false
    }
    mutating func cancelLocator(){locator?.clear("Locator cancelled; playback unchanged")}
    /// Healthy validation-only refusal: no source/follower reanchor and no second tick.
    mutating func rejectNativeLocator(_ request:LocatorRequest,reason:String,now:Double,local:MacRenderSnapshot)->Bool {
        guard phase == .locatorPending,pendingLocator==request,fence.generation==request.runGeneration,
              renderGeneration==request.oldRenderGeneration,validNative(local,now:now),
              !local.scheduled,!local.nativeObservationPending,!local.stopPending else{return false}
        deferredTaps=[.init(id:request.eventID,timestamp:request.eventTime,run:fence.generation,renderer:request.oldRenderGeneration)]
            + pendingLocatorTaps.map{.init(id:$0.id,timestamp:$0.timestamp,run:fence.generation,renderer:request.oldRenderGeneration)}
        pendingLocatorTaps.removeAll();pendingLocator=nil;phase = .running
        locator?.clear("Locator cancelled: \(reason). Playback continues unchanged.")
        message=locator?.status ?? "Locator cancelled; playback continues"
        return true
    }
    /// Model state moves only after both native play commands were accepted.
    mutating func confirmNativeLocator(_ commit:LocalLocatorCommit,request:LocatorRequest,now:Double)->Bool {
        guard pendingLocator==request,phase == .locatorPending,fence.generation==request.runGeneration,
              renderGeneration==request.oldRenderGeneration,commit.generation==request.oldRenderGeneration+1,
              commit.snapshot.generation==commit.generation,commit.snapshot.prepared,commit.snapshot.route==route,
              commit.snapshot.scheduled,!commit.snapshot.playing,!commit.snapshot.stopPending,!commit.snapshot.nativeObservationPending,
              commit.snapshot.nativeEffective==commit.effective,commit.eventTime==request.eventTime,
              commit.targetSource==request.target.source,commit.scheduledSource==request.target.source,
              [now,commit.commandAt,commit.effective,commit.rate,commit.snapshot.capturedAt,commit.snapshot.source,commit.snapshot.primerSource,commit.snapshot.localSkew,commit.snapshot.rate,commit.snapshot.primerRate].allSatisfy(\.isFinite),
              commit.commandAt>=request.eventTime,commit.commandAt<=now,
              commit.commandAt-request.eventTime<=NativeLocatorPolicy.maximumEventAge,commit.effective>now,
              commit.effective-commit.commandAt<=NativeLocatorPolicy.maximumCommandToStart+0.000001,
              abs(commit.rate-request.rate)<0.000001,
              abs(commit.snapshot.rate-commit.rate)<0.000001,abs(commit.snapshot.primerRate-commit.rate)<0.000001,
              abs(commit.snapshot.source-request.target.source)<=NativeLocatorPolicy.maximumReadbackError,
              abs(commit.snapshot.primerSource-request.target.source)<=NativeLocatorPolicy.maximumReadbackError,
              abs(commit.snapshot.localSkew)<=NativeLocatorPolicy.maximumReadbackError,
              commit.snapshot.capturedAt<=now,now-commit.snapshot.capturedAt<=0.100,
              NativeLocatorPolicy.canFinish(source:request.target.source,now:commit.commandAt,wallDeadline:wallDeadline),
              var nextFollower=follower else{return false}
        var nextTrajectory=trajectory
        guard nextFollower.locate(quarter:request.target.quarter,eventTime:request.eventTime,seedOffset:request.offset),
              nextTrajectory.locate(source:commit.scheduledSource,rate:commit.rate,effective:commit.effective) else{return false}
        follower=nextFollower;trajectory=nextTrajectory;renderGeneration=commit.generation
        pendingLocator=nil;deferredTaps=pendingLocatorTaps.map{.init(id:$0.id,timestamp:$0.timestamp,run:fence.generation,renderer:commit.generation)};pendingLocatorTaps.removeAll();locatorCommits += 1;locatorTarget=request.target;locatorEffective=commit.effective
        locatorRestartDelay=commit.effective-request.eventTime
        quarter=request.target.quarter;tapPhase=0;renderPhase=0;renderMonitor=PhaseMonitor()
        requestedRate=request.rate;plannedRate=commit.rate;lastRateUpdate=now;lastRenderCheck=0
        tailDeadline=nil;startSegment=trajectory.segments.last;phase = .relocating
        locator?.clear("OPERATOR ANCHORED: measure \(request.target.measure); scheduled restart pending")
        message=String(format:"Explicit measure %d relocation accepted. Target onset preserved; scheduled restart %.0f ms after Space, acoustic latency unmeasured. %@",request.target.measure,locatorRestartDelay*1000,locatorTempoAssumption)
        return true
    }
    private mutating func updateRate(now:Double,local:MacRenderSnapshot,force:Bool=false)->LocalPracticeOutput {
        guard phase == .counting || phase == .running,let follower,follower.hasStarted,
              force || now-lastRateUpdate>=0.100 else{return .init()}
        let effective=now+(jointScheduling ? 0.500 : 0.100)
        // Avoid replacing a not-yet-applied segment. Every accepted physical key
        // still registers immediately; the next 25 ms tick applies its new model.
        guard effective>(trajectory.segments.last?.effective ?? 0)+0.000001 else{return .init()}
        let predictedQ=follower.quarter(at:effective),bpm=FullScoreMap.referenceBPM(afterQuarter:predictedQ)
        let musicalRate=(bpm+follower.currentOffset)/bpm
        requestedRate=musicalRate
        let silent=phase == .counting && startSegment==nil && !local.playing && !local.scheduled
            && trajectory.source(at:effective)<0 && FullScoreMap.sourceSeconds(atQuarter:predictedQ)<0
        let error:Double
        if follower.hasUnverifiedReentry {
            let quarterError=FullScoreMap.quarter(atSourceSeconds:trajectory.source(at:now))-follower.quarter(at:now)
            // An unknown whole-beat/measure offset is never repaired automatically.
            // Only nearest-grid fractional phase is eligible after coherent evidence.
            error=(quarterError-quarterError.rounded())*60/bpm
        }else{error=trajectory.source(at:now)-FullScoreMap.sourceSeconds(atQuarter:follower.quarter(at:now))}
        tapPhase=error
        // End the last-resort fallback at exactly the written source rate. Phase
        // correction is faded during settling, never an indefinite hidden offset.
        let correctionWeight:Double
        switch follower.mode {
        case .written:correctionWeight=0
        case .settling:
            correctionWeight=follower.hasUnverifiedReentry ? 0:(abs(follower.averageOffset)>0.000001 ? min(1,abs(follower.currentOffset/follower.averageOffset)):0)
        default:correctionWeight=follower.hasUnverifiedReentry ? (follower.relativePhaseAllowed ? 1:0):1
        }
        let correction=silent ? 0:min(0.05,max(-0.05,-error*0.35))*correctionWeight
        let range=TempoPolicy.actuatorRange(after:predictedQ)
        let target=min(range.upperBound,max(range.lowerBound,musicalRate+correction))
        let current=trajectory.rate(at:effective)
        let elapsed=effective-(trajectory.segments.last?.effective ?? now)
        let rate=current+min(0.4*elapsed,max(-0.4*elapsed,target-current))
        // An unchanged audible rate needs only lease refreshes, not a new
        // time-critical command. Silent count-in anchors remain meaningful.
        if !silent && abs(rate-current)<0.000001 {
            lastRateUpdate=now;plannedRate=current
            return .init()
        }
        let predictedSource=FullScoreMap.sourceSeconds(atQuarter:predictedQ)
        let next=silent ? trajectory.reanchorSilent(rate:rate,effective:effective,source:predictedSource):trajectory.append(rate:rate,effective:effective)
        guard let segment=next else{return stop("Invalid continuous future source trajectory")}
        lastRateUpdate=now;plannedRate=rate
        return .init(rate:phase == .running ? segment:nil)
    }
    mutating func confirmNativeTail(_ commit:LocalTailCommit,now:Double)->Bool {
        guard phase == .tailPending,commit.snapshot.generation==renderGeneration,commit.snapshot.route==route,commit.snapshot.playing,
              [commit.deadline,commit.rate,commit.snapshot.capturedAt,commit.snapshot.source,commit.snapshot.primerSource].allSatisfy(\.isFinite),
              min(commit.snapshot.source,commit.snapshot.primerSource)>=FullScoreMap.scoreEndSource,
              max(commit.snapshot.source,commit.snapshot.primerSource)<=FullScoreMap.electronicsDuration,
              abs(commit.snapshot.localSkew)<=0.150,commit.deadline>now,commit.deadline<=wallDeadline,
              commit.snapshot.capturedAt<=now,now-commit.snapshot.capturedAt<=0.100,TempoPolicy.acceptsNative(commit.rate) else{return false}
        guard trajectory.freezeTail(rate:commit.rate,at:commit.snapshot.capturedAt)else{return false}
        plannedRate=commit.rate;tailDeadline=commit.deadline;phase = .tail;fence.beginTail()
        message="Predicted final score boundary and all three native music layers reached the tail. No final tap was invented."
        return true
    }
    mutating func tick(now:Double,local:MacRenderSnapshot,jointTail:Bool=false)->LocalPracticeOutput {
        guard phase != .stopped else{return .init()}
        fence.tick(now:now)
        if fence.phase == .stopped{return stop(fence.reason)}
        if phase == .beginPending {
            guard let first=fence.firstTap,now-first<=Self.maximumPendingLocatorWait else{return stop("Native begin exceeded pending deadline")}
            return .init()
        }
        if phase == .locatorPending {
            guard let request=pendingLocator,now-request.eventTime<=Self.maximumPendingLocatorWait else{return stop("Locator command exceeded pending deadline")}
            return .init()
        }
        guard validNative(local,now:now)else{return stop("Local preparation, generation, speaker route or observation changed")}
        if phase == .armed{return .init()}
        if phase == .relocating {
            guard let effective=locatorEffective else{return stop("Missing explicit locator restart deadline")}
            if now>=effective,local.playing {phase = .running;locator?.clear("OPERATOR ANCHORED: measure \(locatorTarget?.measure ?? 0); following actual taps")}
            else if now-effective>0.200{return stop("Explicit locator restart did not begin")}
            else{return .init()}
        }
        if phase != .tail{follower?.advance(to:now)}
        if phase == .tail,now >= (tailDeadline ?? now){return stop("Bounded tail complete")}
        if phase == .counting,let deadline=trajectory.sourceZeroDeadline(after:now),deadline-now<=0.500,deadline-now>=0.200 {
            guard let segment=trajectory.pinSourceZero(at:deadline)else{return stop("Source-zero prediction invalid")}
            startSegment=segment;plannedRate=segment.rate;phase = .scheduled
            message="All three complete music layers committed to one immutable source-zero start."
            return .init(start:segment)
        }
        if phase == .counting,trajectory.source(at:now)>=0{return stop("Source zero missed; no late seek")}
        if phase == .scheduled,let startSegment,now>=startSegment.effective,local.playing{phase = .running}
        if phase == .scheduled,let startSegment,now-startSegment.effective>0.200,!local.playing{return stop("Scheduled local players did not start")}
        if (phase == .running || phase == .tail),now-lastRenderCheck>=0.250,local.playing {
            renderPhase=local.source-trajectory.source(at:local.capturedAt);lastRenderCheck=now
            if renderMonitor.sample(error:renderPhase,uncertainty:0.025) || abs(local.localSkew)>0.150{return stop("Local native source phase disagreement")}
        }
        if phase == .running,predictedQuarter>=535,local.playing,
           min(local.source,local.primerSource)>=FullScoreMap.scoreEndSource,
           !local.choirPresent || local.choirSource>=FullScoreMap.scoreEndSource {
            // Final real tap is optional in this explicitly resilient version.
            // Every present music clock must cross the boundary; no -150ms shortcut.
            locator?.clear("Locator cancelled at natural score completion")
            if jointTail {
                let effective=max(now+0.500,(trajectory.segments.last?.effective ?? now)+0.100)
                let rate=trajectory.rate(at:effective),source=trajectory.source(at:effective)
                let deadline=min(wallDeadline,effective+(Self.duration.sourceEnd-source)/rate+0.250)
                guard source>=FullScoreMap.scoreEndSource,source<Self.duration.sourceEnd,deadline>effective,
                      let frozen=trajectory.append(rate:rate,effective:effective) else { return stop("Joint tail could not preserve the finite continuous source") }
                plannedRate=rate;tailDeadline=deadline;phase = .tail;fence.beginTail()
                message="Full natural tail committed at one future instant for Mac and admitted phones."
                return .init(jointTail:frozen)
            }
            phase = .tailPending;message="Score boundary inferred and observed in all three native music layers; freezing bounded tail."
            return .init(tail:true)
        }
        return updateRate(now:now,local:local)
    }
    mutating func stop(_ reason:String)->LocalPracticeOutput {
        fence.stop(reason);phase = .stopped;pendingLocator=nil;deferredTaps.removeAll();pendingLocatorTaps.removeAll();pendingBeginTaps.removeAll();locator?.clear("Locator cleared by STOP");message=reason+". Prepare again to restart from the opening."
        return .init(stop:true)
    }
    mutating func arrow(_ direction:Int)->LocalPracticeOutput {
        if phase != .stopped{return stop("Arrow STOP; no live seek")}
        if direction == -1 || direction == 1 {selectedQuarter=min(534,max(-28,selectedQuarter+Double(direction)))}
        quarter=nil;message="Stopped inspection q\(Int(selectedQuarter)). Restore opening before preparation."
        return .init()
    }
    mutating func restoreOpening(){guard phase == .stopped else{return};selectedQuarter = -28;quarter=nil;message="Opening restored. Prepare silently before first Space."}
}
