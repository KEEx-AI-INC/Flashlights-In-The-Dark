import Foundation

struct MacRenderSnapshot {
    var generation:UInt64=0
    var stopRequestEpoch:UInt64=0
    var stopRequestedAt=0.0
    var stopPending=false
    var stopConfirmed=false
    var nativeObservationPending=false
    var nativeProgressCount=0
    var nativeProgressAt=0.0
    var nativeProgressing=false
    var nativeEffective=0.0
    var stoppedCheckAt=0.0
    var anyNativePlaying=false
    var stoppedElectronicsSource=0.0
    var stoppedPrimerSource=0.0
    var stoppedChoirSource=0.0
    var choirPresent=false
    var choirSource=0.0
    var choirRate=1.0
    var choirObservationValid:Bool {
        !choirPresent || ([choirSource,choirRate].allSatisfy(\.isFinite) && abs(choirSource-source)<=0.150 && abs(choirRate-rate)<0.0001)
    }
    var prepared=false
    var playing=false
    var scheduled=false
    var source=0.0
    var primerSource=0.0
    var rate=1.0
    var primerRate=1.0
    var capturedAt=0.0
    var appliedAt=0.0
    var appliedRevision=0
    var localSkew=0.0
    var route:UInt32=0
    var outputName=""
    var outputUID=""
    var outputChannels=0
    var outputSampleRate=0.0
    var outputBindingsVerified=false
    var controllerHealthDeadline=0.0
    var pendingRateCount=0
    var tickRegisteredCount=0
    var tickPlayAcceptedCount=0
    var lastTickEventTime=0.0
    var lastTickCommandAt=0.0
    var lastTickVolume:Float=0
    var anyTickPlaying=false
    var locatorCount=0
    var lastLocatorEventTime=0.0
    var lastLocatorCommandAt=0.0
    var lastLocatorEffective=0.0
    var lastLocatorTargetSource=0.0
}

struct LocalTailCommit {let snapshot:MacRenderSnapshot;let deadline:Double;let rate:Double}

/// Pure production eligibility, mutated only inside the renderer's hardware lock.
/// Musical silence never expires this lease; only a healthy controller refresh does.
struct NativeCommandFence {
    static let maximumHealthLease=0.750
    private(set) var generation:UInt64=0
    private(set) var permitted=false
    private(set) var preparedAt:Double?
    private(set) var healthDeadline=0.0
    private(set) var wallDeadline=0.0
    private(set) var tailDeadline:Double?
    private(set) var lastTickEvent:Double?
    private(set) var registeredTicks=0
    private(set) var lastLocatorEvent:Double?
    private(set) var locatorCount=0
    mutating func stop() {
        permitted=false;generation &+= 1;preparedAt=nil
        healthDeadline=0;wallDeadline=0;tailDeadline=nil;lastTickEvent=nil;lastLocatorEvent=nil
    }
    mutating func prepared(token expected:UInt64,now:Double)->Bool {
        guard generation==expected,!permitted,now.isFinite else{return false}
        preparedAt=now;registeredTicks=0;lastLocatorEvent=nil;locatorCount=0;return true
    }
    mutating func begin(now:Double,healthDeadline:Double,wallDeadline:Double)->UInt64? {
        guard !permitted,let preparedAt,now>=preparedAt,
              [now,healthDeadline,wallDeadline].allSatisfy(\.isFinite),
              healthDeadline>now,healthDeadline-now<=Self.maximumHealthLease+0.000001,wallDeadline>now else{return nil}
        generation &+= 1;permitted=true;self.healthDeadline=healthDeadline
        self.wallDeadline=wallDeadline;tailDeadline=nil;lastTickEvent=nil;registeredTicks=0;lastLocatorEvent=nil;locatorCount=0
        return generation
    }
    func owns(_ expected:UInt64)->Bool {permitted && generation==expected}
    func eligible(token expected:UInt64,now:Double,routeMatches:Bool)->Bool {
        guard owns(expected),routeMatches,[now,healthDeadline,wallDeadline].allSatisfy(\.isFinite),
              now<healthDeadline,now<wallDeadline else{return false}
        return tailDeadline.map{$0.isFinite && now<$0} ?? true
    }
    /// Refresh cannot revive an expired/stopped generation or lengthen wall/tail bounds.
    mutating func refresh(token expected:UInt64,now:Double,healthDeadline:Double,wallDeadline:Double,tailDeadline:Double?)->Bool {
        guard eligible(token:expected,now:now,routeMatches:true),
              [healthDeadline,wallDeadline].allSatisfy(\.isFinite),healthDeadline>now,
              healthDeadline-now<=Self.maximumHealthLease+0.000001,wallDeadline>now,
              tailDeadline.map({$0.isFinite && $0>now}) ?? true else{return false}
        self.healthDeadline=healthDeadline;self.wallDeadline=min(self.wallDeadline,wallDeadline)
        if let proposed=tailDeadline,let existing=self.tailDeadline {self.tailDeadline=min(existing,proposed,self.wallDeadline)}
        return true
    }
    /// Called ONLY by the actual-event entry point, never by a model/timer/rate path.
    /// A muted genuine event is still recorded. Rejected events cannot consume spacing.
    mutating func registerTick(eventTime:Double,volume:Float,token expected:UInt64,now:Double,routeMatches:Bool)->Bool {
        guard eligible(token:expected,now:now,routeMatches:routeMatches),let preparedAt,
              eventTime.isFinite,volume.isFinite,(0...1.0).contains(volume),
              eventTime>=preparedAt,(0...0.250).contains(now-eventTime),
              lastTickEvent.map({eventTime-$0>=0.150}) ?? true else{return false}
        lastTickEvent=eventTime;registeredTicks += 1;return true
    }
    /// Copies independently admitted monitor evidence under its short lock. This
    /// does not synthesize a tick and never resets the monitor's immutable run token.
    mutating func synchronizeTickEvidence(lastEvent:Double?,count:Int) {
        guard count>=registeredTicks,lastEvent.map({$0.isFinite}) ?? true else{return}
        lastTickEvent=lastEvent;registeredTicks=count
    }
    /// Only the controller's accepted physical-event entry point calls this.
    /// Staging never calls the renderer. New generation cancels all old callbacks,
    /// while retaining the original wall, health and actual-tap spacing/counters.
    /// Current native playback/no-tail eligibility is also checked by the adapter.
    mutating func commitLocator(token expected:UInt64,now:Double,eventTime:Double,
                                source:Double,rate:Double,routeMatches:Bool)->UInt64? {
        guard eligible(token:expected,now:now,routeMatches:routeMatches),tailDeadline==nil,
              let preparedAt,eventTime.isFinite,eventTime>=preparedAt,
              (0...NativeLocatorPolicy.maximumEventAge).contains(now-eventTime),
              lastTickEvent==eventTime,
              lastLocatorEvent.map({eventTime-$0>=0.150}) ?? true,
              TempoPolicy.acceptsNative(rate),
              NativeLocatorPolicy.canFinish(source:source,now:now,wallDeadline:wallDeadline),
              now+NativeLocatorPolicy.maximumCommandToStart+NativeLocatorPolicy.minimumSchedulingLead<healthDeadline else{return nil}
        generation &+= 1;lastLocatorEvent=eventTime;locatorCount += 1
        return generation
    }
    /// The independent monitor follows a tail bound already committed from both
    /// music voices, without changing its immutable run token or tick counters.
    mutating func adoptTailDeadline(_ deadline:Double,now:Double)->Bool {
        guard eligible(token:generation,now:now,routeMatches:true),deadline.isFinite,deadline>now,deadline<=wallDeadline else{return false}
        tailDeadline=min(tailDeadline ?? deadline,deadline);return true
    }
    /// Both fresh native sources must cross the exact boundary. No early tolerance.
    mutating func freezeTail(token expected:UInt64,now:Double,electronicsSource:Double,primerSource:Double,
                             electronicsRate:Double,primerRate:Double,routeMatches:Bool)->Double? {
        guard eligible(token:expected,now:now,routeMatches:routeMatches),tailDeadline==nil,
              [electronicsSource,primerSource,electronicsRate,primerRate].allSatisfy(\.isFinite),
              min(electronicsSource,primerSource)>=FullScoreMap.scoreEndSource,
              max(electronicsSource,primerSource)<=FullScoreMap.electronicsDuration,
              abs(electronicsSource-primerSource)<=0.150,
              abs(primerRate-electronicsRate)<0.0001,
              TempoPolicy.acceptsNative(electronicsRate),TempoPolicy.acceptsNative(primerRate) else{return nil}
        // Use each actual rate independently; no rate write or source seek at tail entry.
        let remaining=max((FullScoreMap.electronicsDuration-electronicsSource)/electronicsRate,
                          (FullScoreMap.electronicsDuration-primerSource)/primerRate)
        let bound=min(wallDeadline,now+remaining+0.250)
        guard bound.isFinite,bound>now else{return nil}
        tailDeadline=bound;return bound
    }
}

/// Every valid trajectory segment is retained until committed exactly once.
/// Later admission never supersedes an earlier segment. A callback drains in order.
struct NativeRateQueue {
    private(set) var pending:[ControllerSegment]=[]
    private(set) var appliedRevision=0
    private(set) var lastAcceptedRevision=0
    private(set) var lastAcceptedEffective = -Double.infinity
    mutating func reset(){pending.removeAll(keepingCapacity:true);appliedRevision=0;lastAcceptedRevision=0;lastAcceptedEffective = -.infinity}
    mutating func invalidate(){pending.removeAll(keepingCapacity:true)}
    mutating func admit(_ segment:ControllerSegment,now:Double)->Bool {
        guard [segment.effective,segment.source,segment.rate,now].allSatisfy(\.isFinite),
              TempoPolicy.acceptsNative(segment.rate),segment.effective>now,
              segment.revision>lastAcceptedRevision,segment.revision>appliedRevision,
              segment.effective>lastAcceptedEffective else{return false}
        pending.append(segment);lastAcceptedRevision=segment.revision;lastAcceptedEffective=segment.effective;return true
    }
    func firstDue(at now:Double)->ControllerSegment? {
        guard now.isFinite,let first=pending.first,first.effective<=now else{return nil};return first
    }
    func retryDeadline(forWakeRevision revision:Int,now:Double)->Double? {
        guard now.isFinite,let first=pending.first,first.revision<=revision,first.effective>now else{return nil}
        return first.effective
    }
    mutating func commit(_ segment:ControllerSegment,at now:Double)->Bool {
        guard pending.first==segment,now.isFinite,now>=segment.effective,now-segment.effective<=0.030,
              segment.revision>appliedRevision else{return false}
        pending.removeFirst();appliedRevision=segment.revision;return true
    }
}

/// Explicit operator relocation only. The requested target onset is retained,
/// rather than clipping its prefix to conceal the intentional restart interval.
struct LocalLocatorCommit {
    let generation:UInt64
    let eventTime:Double
    let commandAt:Double
    let effective:Double
    let targetSource:Double
    let scheduledSource:Double
    let rate:Double
    let snapshot:MacRenderSnapshot
}

enum LocalLocatorOutcome {
    case committed(LocalLocatorCommit)
    case rejected(reason:String,snapshot:MacRenderSnapshot)
    case failed(String)
    case superseded
}

enum NativeLocatorDecision {
    case ready
    case rejected(String)
    case fault(String)
    case superseded
}
/// Production preflight: healthy request rejection leaves existing audio intact.
/// It is distinct from a real route/health/native-track fault and from any failure
/// after generation rotation or player mutation, which must fail closed.
enum NativeLocatorPreflight {
    static func assess(fence:NativeCommandFence,token:UInt64,now:Double,eventTime:Double,source:Double,rate:Double,
                       bothPlaying:Bool,scheduled:Bool,routeMatches:Bool)->NativeLocatorDecision {
        guard fence.owns(token) else{return .superseded}
        guard fence.eligible(token:token,now:now,routeMatches:routeMatches) else{return .fault("Locator encountered a real route, health or deadline fault")}
        guard bothPlaying else{return .fault("Locator lost a native playing track")}
        guard !scheduled,fence.tailDeadline==nil else{return .rejected("Locator is available only during active score playback")}
        guard let prepared=fence.preparedAt,eventTime.isFinite,eventTime>=prepared,
              (0...NativeLocatorPolicy.maximumEventAge).contains(now-eventTime),fence.lastTickEvent==eventTime,
              fence.lastLocatorEvent.map({eventTime-$0>=0.150}) ?? true else{return .rejected("Locator event expired, repeated or was not registered in this run; music continues")}
        guard TempoPolicy.acceptsNative(rate),NativeLocatorPolicy.canFinish(source:source,now:now,wallDeadline:fence.wallDeadline) else{return .rejected("Locator target, rate or original remaining-time budget is unavailable; music continues")}
        guard now+NativeLocatorPolicy.maximumCommandToStart+NativeLocatorPolicy.minimumSchedulingLead<fence.healthDeadline else{return .rejected("Locator lacks a fresh full restart lease; music continues")}
        return .ready
    }
}

enum NativeLocatorPolicy {
    static let maximumEventAge=0.100
    static let maximumSetupTime=0.080
    static let restartLead=0.120
    static let minimumSchedulingLead=0.100
    static let maximumCommandToStart=maximumSetupTime+restartLead
    static let completionSlack=2.0
    // Position getters are validated to25ms; this does not establish decoded or
    // acoustic onset precision. The exact requested source is never advanced.
    static let maximumReadbackError=0.025
    static let sourceReadbackTolerance=maximumReadbackError
    /// Conservative admission preserves room for the complete remaining file at
    /// the slowest allowed rate. It never renews the original wall deadline.
    static func canFinish(source:Double,now:Double,wallDeadline:Double)->Bool {
        guard [source,now,wallDeadline].allSatisfy(\.isFinite),source>=0,
              source<FullScoreMap.scoreEndSource,now>=0,wallDeadline>now else{return false}
        return wallDeadline-now >= (FullScoreMap.electronicsDuration-source)/TempoPolicy.nativeMinimum
            + maximumCommandToStart + completionSlack
    }
}

/// Separate from the renderer hardware lock: a STOP request can cancel a native
/// relocation even while the hardware lock is waiting inside an OS audio call.
/// It cannot preempt an OS call already executing. Successful re-preparation is
/// the only operation allowed to clear the latched request.
final class NativeStopSignal {
    private let lock=NSLock()
    private var epoch:UInt64=0
    private var requested=true
    private var preparing=false
    /// The first cancellation must invalidate a pending preparation, while later
    /// fault/UI callers still join the same exact-epoch STOP receipt.
    func beginPreparation()->UInt64 {
        lock.lock();defer{lock.unlock()};epoch &+= 1;requested=true;preparing=true;return epoch
    }
    @discardableResult func request()->UInt64 {
        lock.lock();defer{lock.unlock()};epoch &+= 1;requested=true;preparing=false;return epoch
    }
    /// Multiple UI/fault callers join one pending STOP so internal cancellation
    /// cannot invalidate the UI's exact-epoch terminal waiter.
    func requestOrJoin()->UInt64 {
        lock.lock();defer{lock.unlock()}
        if preparing || !requested{epoch &+= 1;requested=true;preparing=false}
        return epoch
    }
    func currentEpoch()->UInt64 {lock.lock();defer{lock.unlock()};return epoch}
    func isRequested(_ expected:UInt64)->Bool {lock.lock();defer{lock.unlock()};return requested && epoch==expected}
    func activeEpoch()->UInt64? {lock.lock();defer{lock.unlock()};return requested ? nil:epoch}
    func matches(_ expected:UInt64)->Bool {lock.lock();defer{lock.unlock()};return !requested && epoch==expected}
    @discardableResult func arm(ifUnchanged expected:UInt64)->Bool {
        lock.lock();defer{lock.unlock()};guard epoch==expected else{return false};requested=false;preparing=false;return true
    }
}

/// The production transaction and fake-voice tests use this exact interface.
/// No real player is created by policy or transaction tests.
protocol NativeLocatorVoice:AnyObject {
    var currentTime:TimeInterval {get set}
    var deviceCurrentTime:TimeInterval {get}
    var rate:Float {get set}
    var volume:Float {get set}
    func stop()
    func prepareToPlay()->Bool
    func play(atTime time:TimeInterval)->Bool
}
struct NativeLocatorSchedule {
    let effective:Double
    let completedAt:Double
    let electronicsSource:Double
    let primerSource:Double
    let electronicsRate:Double
    let primerRate:Double
    var choirSource:Double?=nil
    var choirRate:Double?=nil
}
struct NativeLocatorFailure:Error,CustomStringConvertible {
    let description:String
    init(_ description:String){self.description=description}
}

/// Shared lock held by caller. Both voices are muted/stopped before seeking.
/// Any failed check cancels both voices, including a partially accepted start.
/// Time limits are acceptance checks, NOT hard bounds on blocking OS calls or
/// measured acoustic latency. STOP is checked before and after every side effect.
enum NativeLocatorTransaction {
    static func perform(electronics:NativeLocatorVoice,primers:NativeLocatorVoice,
                        source:Double,rate:Double,commandAt:Double,
                        electronicsGain:Float,primerGain:Float,choir:NativeLocatorVoice?=nil,choirGain:Float=0,
                        healthDeadline:Double,wallDeadline:Double,
                        clock:()->Double,permitted:()->Bool)->Result<NativeLocatorSchedule,NativeLocatorFailure> {
        var succeeded=false
        var lastClock=commandAt
        defer {
            if !succeeded {
                electronics.volume=0;primers.volume=0;choir?.volume=0
                electronics.stop();primers.stop();choir?.stop()
            }
        }
        func check(_ label:String)throws {
            // Permission/route reads can themselves take time. Sample the clock
            // afterward so a delayed read cannot authorize a stale side effect.
            let permission=permitted(),now=clock()
            guard permission,now.isFinite,now>=commandAt,now>=lastClock,
                  now-commandAt<=NativeLocatorPolicy.maximumSetupTime,
                  now<healthDeadline,now<wallDeadline else {
                throw NativeLocatorFailure("Locator cancelled, stale or beyond setup acceptance window: "+label)
            }
            lastClock=now
        }
        func effect(_ label:String,_ action:()->Void)throws {
            try check("before "+label);action();try check("after "+label)
        }
        func deviceDeadline(_ voice:NativeLocatorVoice,effective:Double)throws->Double {
            try check("before device clock")
            let before=clock(),device=voice.deviceCurrentTime,after=clock()
            try check("after device clock")
            guard effective-after>=NativeLocatorPolicy.minimumSchedulingLead,
                  let deadline=LocalDeviceClockMap(monotonicSample:(before+after)/2,deviceSample:device,
                                                   sampledAt:after,uncertainty:(after-before)/2)
                    .deviceDeadline(commonLocalDeadline:effective,now:after) else {
                throw NativeLocatorFailure("Locator common clock or scheduling lead invalid")
            }
            return deadline
        }
        do {
            guard TempoPolicy.acceptsNative(rate),
                  electronicsGain.isFinite,primerGain.isFinite,
                  (0...1.0).contains(electronicsGain),(0...1.0).contains(primerGain),
                  choirGain.isFinite,(0...1.0).contains(choirGain),
                  NativeLocatorPolicy.canFinish(source:source,now:commandAt,wallDeadline:wallDeadline) else {
                throw NativeLocatorFailure("Locator source, rate, gain or complete-file budget invalid")
            }
            try effect("mute electronics"){electronics.volume=0}
            try effect("mute primers"){primers.volume=0}
            if let choir {try effect("mute choir"){choir.volume=0}}
            try effect("cancel electronics playback"){electronics.stop()}
            try effect("cancel primer playback"){primers.stop()}
            if let choir {try effect("cancel choir playback"){choir.stop()}}
            try effect("seek electronics"){electronics.currentTime=source}
            try effect("seek primers"){primers.currentTime=source}
            try effect("set electronics rate"){electronics.rate=Float(rate)}
            try effect("set primer rate"){primers.rate=Float(rate)}
            var ePrepared=false,pPrepared=false
            try effect("prepare electronics"){ePrepared=electronics.prepareToPlay()}
            guard ePrepared else{throw NativeLocatorFailure("Locator electronics preparation rejected")}
            try effect("prepare primers"){pPrepared=primers.prepareToPlay()}
            guard pPrepared else{throw NativeLocatorFailure("Locator primer preparation rejected")}
            if let choir {
                try effect("seek choir"){choir.currentTime=source}
                try effect("set choir rate"){choir.rate=Float(rate)}
                var prepared=false
                try effect("prepare choir"){prepared=choir.prepareToPlay()}
                guard prepared else{throw NativeLocatorFailure("Locator choir preparation rejected")}
            }
            let cs=choir?.currentTime,cr=choir.map{Double($0.rate)}
            if let cs,let cr {guard cs.isFinite,cr.isFinite,abs(cs-source)<=NativeLocatorPolicy.sourceReadbackTolerance,abs(cr-rate)<0.0001 else{throw NativeLocatorFailure("Locator choir readback diverged")}}
            let es=electronics.currentTime,ps=primers.currentTime,er=Double(electronics.rate),pr=Double(primers.rate)
            try check("source and rate readback")
            guard [es,ps,er,pr].allSatisfy(\.isFinite),
                  abs(es-source)<=NativeLocatorPolicy.sourceReadbackTolerance,
                  abs(ps-source)<=NativeLocatorPolicy.sourceReadbackTolerance,
                  abs(es-ps)<=NativeLocatorPolicy.sourceReadbackTolerance,
                  abs(er-rate)<0.0001,abs(pr-rate)<0.0001 else {
                throw NativeLocatorFailure("Locator native source or rate readback diverged")
            }
            let effective=clock()+NativeLocatorPolicy.restartLead
            guard effective.isFinite,effective-commandAt<=NativeLocatorPolicy.maximumCommandToStart,
                  effective+NativeLocatorPolicy.minimumSchedulingLead<healthDeadline,
                  effective+NativeLocatorPolicy.minimumSchedulingLead<wallDeadline else {
                throw NativeLocatorFailure("Locator restart cannot fit remaining health or wall deadline")
            }
            let ed=try deviceDeadline(electronics,effective:effective)
            let pd=try deviceDeadline(primers,effective:effective)
            // Both schedules are accepted while still muted. In particular, a
            // blocked/rejected second play must not expose the first voice.
            var eOK=false,pOK=false
            guard effective-clock()>=NativeLocatorPolicy.minimumSchedulingLead else{throw NativeLocatorFailure("Locator electronics start lead lost")}
            try effect("schedule electronics"){eOK=electronics.play(atTime:ed)}
            guard eOK else{throw NativeLocatorFailure("Locator electronics future start rejected")}
            guard effective-clock()>=NativeLocatorPolicy.minimumSchedulingLead else{throw NativeLocatorFailure("Locator primer start lead lost")}
            try effect("schedule primers"){pOK=primers.play(atTime:pd)}
            guard pOK else{throw NativeLocatorFailure("Locator partial future start cancelled")}
            if let choir {
                let cd=try deviceDeadline(choir,effective:effective)
                var accepted=false
                try effect("schedule choir"){accepted=choir.play(atTime:cd)}
                guard accepted else{throw NativeLocatorFailure("Locator choir future start rejected")}
            }
            let completed=clock()
            try check("final music start")
            guard effective-completed>=NativeLocatorPolicy.minimumSchedulingLead else{throw NativeLocatorFailure("Locator final common start lead lost")}
            try effect("restore electronics gain"){electronics.volume=electronicsGain}
            try effect("restore primer gain"){primers.volume=primerGain}
            if let choir {try effect("restore choir gain"){choir.volume=choirGain}}
            try check("final gain restoration")
            guard effective-clock()>=NativeLocatorPolicy.minimumSchedulingLead else{throw NativeLocatorFailure("Locator gain restoration lost common lead")}
            succeeded=true
            return .success(.init(effective:effective,completedAt:completed,electronicsSource:es,primerSource:ps,electronicsRate:er,primerRate:pr,choirSource:cs,choirRate:cr))
        }catch let failure as NativeLocatorFailure{return .failure(failure)}
        catch{return .failure(.init("Locator transaction failed: \(error)"))}
    }
}

/// Production source-advancement evidence. Prepared positions and native
/// isPlaying flags alone never establish actual progress after either start.
struct NativeProgressGate {
    static let maximumAge=0.100
    private(set) var effective:Double?
    private(set) var count=0
    private(set) var advancedAt=0.0
    private(set) var progressing=false
    private var previous:(time:Double,electronics:Double,primers:Double)?
    mutating func reset(effective:Double?=nil) {
        self.effective=effective;count=0;advancedAt=0;progressing=false;previous=nil
    }
    @discardableResult mutating func sample(now:Double,electronics:Double,primers:Double,bothPlaying:Bool)->Bool {
        guard let effective,[effective,now,electronics,primers].allSatisfy(\.isFinite),now>=effective,bothPlaying else {
            count=0;progressing=false;previous=nil;return false
        }
        if let old=previous,now>old.time,now-old.time<=Self.maximumAge,
           electronics>old.electronics+0.000001,primers>old.primers+0.000001 {
            count += 1;advancedAt=now;progressing=count>=2
        }else{count=1;progressing=false}
        previous=(now,electronics,primers);return progressing
    }
    func fresh(at now:Double)->Bool {
        progressing && now.isFinite && now>=advancedAt && now-advancedAt<=Self.maximumAge
    }
    /// Audio may need its first two postdeadline captures, but native playing
    /// flags cannot keep a frozen source clock alive indefinitely.
    func stalled(at now:Double)->Bool {
        guard let effective,now.isFinite,now-effective>0.200 else{return false}
        return advancedAt==0 || now<advancedAt || now-advancedAt>Self.maximumAge
    }
}

/// A terminal receipt proves observed native quiet only for this exact STOP
/// request. It never treats mere cancellation intent or old cached data as quiet.
enum NativeStopReceipt {
    static func accepts(_ snapshot:MacRenderSnapshot,epoch:UInt64,now:Double)->Bool {
        snapshot.stopRequestEpoch==epoch && snapshot.stopConfirmed && !snapshot.stopPending && !snapshot.nativeObservationPending
            && !snapshot.prepared && !snapshot.playing && !snapshot.scheduled
            && !snapshot.anyNativePlaying && !snapshot.anyTickPlaying
            && [now,snapshot.stopRequestedAt,snapshot.stoppedCheckAt,snapshot.stoppedElectronicsSource,snapshot.stoppedPrimerSource].allSatisfy(\.isFinite)
            && (!snapshot.choirPresent || snapshot.stoppedChoirSource.isFinite)
            && snapshot.stoppedCheckAt>=snapshot.stopRequestedAt && now>=snapshot.stoppedCheckAt
            && now-snapshot.stoppedCheckAt<=0.100
    }
    /// A delayed main-actor delivery may request one new native observation.
    /// No state failure, identity mismatch, future timestamp or second attempt
    /// qualifies. The replacement must pass the original acceptance bound.
    static func needsRefresh(_ snapshot:MacRenderSnapshot,epoch:UInt64,generation:UInt64,now:Double,attempt:Int)->Bool {
        attempt==0 && snapshot.generation==generation && now.isFinite
            && now-snapshot.stoppedCheckAt>0.100
            && accepts(snapshot,epoch:epoch,now:snapshot.stoppedCheckAt)
    }
}

/// Only plain value copies occur under this lock: no AVAudioPlayer, route read,
/// queue wait, callback or other OS audio operation. Used by the real UI path.
final class NativeSnapshotCache {
    private let lock=NSLock()
    private var value=MacRenderSnapshot()
    private var monitorGeneration:UInt64=0
    private var pendingLocatorGeneration:UInt64?
    func read(now:Double)->MacRenderSnapshot {
        lock.lock();var result=value;lock.unlock()
        if !now.isFinite || now<result.nativeProgressAt || now-result.nativeProgressAt>NativeProgressGate.maximumAge {
            result.nativeProgressing=false;result.playing=false
        }
        return result
    }
    func markStop(epoch:UInt64,at time:Double) {
        lock.lock();defer{lock.unlock()}
        guard epoch>=value.stopRequestEpoch else{return}
        pendingLocatorGeneration=nil
        value.stopRequestEpoch=epoch;value.stopRequestedAt=time;value.stopPending=true;value.stopConfirmed=false
        value.nativeObservationPending=true;value.nativeProgressing=false;value.playing=false
    }
    func markLocator(generation:UInt64) {
        lock.lock();defer{lock.unlock()}
        guard value.generation==generation,!value.stopPending else{return}
        pendingLocatorGeneration=generation
        value.nativeObservationPending=true;value.nativeProgressing=false;value.playing=false
    }
    func cancelLocator(generation:UInt64) {
        lock.lock();defer{lock.unlock()}
        guard pendingLocatorGeneration==generation,value.generation==generation,!value.stopPending else{return}
        pendingLocatorGeneration=nil;value.nativeObservationPending=false
    }
    func publish(_ snapshot:MacRenderSnapshot) {
        lock.lock();defer{lock.unlock()}
        guard snapshot.stopRequestEpoch>=value.stopRequestEpoch,snapshot.generation>=value.generation else{return}
        let ticks=value
        value=snapshot
        value.tickRegisteredCount=ticks.tickRegisteredCount;value.tickPlayAcceptedCount=ticks.tickPlayAcceptedCount
        value.lastTickEventTime=ticks.lastTickEventTime;value.lastTickCommandAt=ticks.lastTickCommandAt
        value.lastTickVolume=ticks.lastTickVolume;value.anyTickPlaying=ticks.anyTickPlaying
        value.anyNativePlaying=snapshot.anyNativePlaying || ticks.anyTickPlaying
        if let pending=pendingLocatorGeneration {
            if snapshot.generation>pending{pendingLocatorGeneration=nil}
            else{value.nativeObservationPending=true;value.nativeProgressing=false;value.playing=false}
        }
    }
    func publishTick(_ tick:MacRenderSnapshot,reset:Bool=false) {
        lock.lock();defer{lock.unlock()}
        guard tick.stopRequestEpoch>=value.stopRequestEpoch else{return}
        if reset{guard tick.generation>=monitorGeneration else{return};monitorGeneration=tick.generation}
        else{guard tick.generation==monitorGeneration,tick.tickRegisteredCount>=value.tickRegisteredCount else{return}}
        value.tickRegisteredCount=tick.tickRegisteredCount;value.tickPlayAcceptedCount=tick.tickPlayAcceptedCount
        value.lastTickEventTime=tick.lastTickEventTime;value.lastTickCommandAt=tick.lastTickCommandAt
        value.lastTickVolume=tick.lastTickVolume;value.anyTickPlaying=tick.anyTickPlaying
    }
}

struct NativeTickReceipt {
    let eventID:Int
    let eventTime:Double
    let token:UInt64
    let queuedAt:Double
    let commandAt:Double?
    let returnedAt:Double?
    let nativeAccepted:Bool
    let outcome:String
}
struct NativeTickWork:Equatable {
    let eventID:Int
    let eventTime:Double
    let token:UInt64
    let stopEpoch:UInt64
    let queuedAt:Double
    let volume:Float
}
/// Pure admission/cancellation lock, never held around a native audio call.
/// Queued admission is not native playback acceptance. Only the original event
/// may consume its ticket; an expired ticket is dropped rather than replayed.
final class NativeTickQueueGate {
    static let maximumPending=2
    static let maximumEventAge=0.050
    private let lock=NSLock()
    private var fence=NativeCommandFence()
    private var stopEpoch:UInt64=0
    private var pending:[Int:NativeTickWork]=[:]
    private var lastEventID=0
    func arm(fence:NativeCommandFence,stopEpoch:UInt64) {
        lock.lock();defer{lock.unlock()};self.fence=fence;self.stopEpoch=stopEpoch;pending.removeAll();lastEventID=0
    }
    func cancel() {lock.lock();defer{lock.unlock()};fence.stop();pending.removeAll()}
    func refresh(healthDeadline:Double,wallDeadline:Double,tailDeadline:Double?,stopEpoch expected:UInt64,now:Double) {
        lock.lock();defer{lock.unlock()};guard stopEpoch==expected else{return}
        _=fence.refresh(token:fence.generation,now:now,healthDeadline:healthDeadline,wallDeadline:wallDeadline,tailDeadline:tailDeadline)
    }
    func adoptTailDeadline(_ deadline:Double,now:Double) {
        lock.lock();defer{lock.unlock()};_=fence.adoptTailDeadline(deadline,now:now)
    }
    func admit(eventID:Int,eventTime:Double,volume:Float,token:UInt64,stopEpoch expected:UInt64,now:Double)->NativeTickWork? {
        lock.lock();defer{lock.unlock()}
        guard expected==stopEpoch,eventID>lastEventID,
              eventTime.isFinite,now.isFinite,(0...0.250).contains(now-eventTime),
              fence.registerTick(eventTime:eventTime,volume:volume,token:token,now:now,routeMatches:true) else{return nil}
        // Genuine input is recorded independently of monitor queue capacity and
        // native playback. A dropped click does not erase operator authorization.
        lastEventID=eventID
        guard pending.count<Self.maximumPending else{return nil}
        let work=NativeTickWork(eventID:eventID,eventTime:eventTime,token:token,stopEpoch:expected,queuedAt:now,volume:volume)
        pending[eventID]=work;return work
    }
    func eligible(_ work:NativeTickWork,now:Double)->Bool {
        lock.lock();defer{lock.unlock()}
        return pending[work.eventID]==work && work.stopEpoch==stopEpoch && now.isFinite
            && (0...Self.maximumEventAge).contains(now-work.eventTime)
            && fence.eligible(token:work.token,now:now,routeMatches:true)
    }
    func finish(_ work:NativeTickWork) {lock.lock();defer{lock.unlock()};if pending[work.eventID]==work{pending.removeValue(forKey:work.eventID)}}
    func evidence(stopEpoch expected:UInt64)->(lastEvent:Double?,count:Int)? {
        lock.lock();defer{lock.unlock()}
        guard stopEpoch==expected,fence.permitted else{return nil}
        return (fence.lastTickEvent,fence.registeredTicks)
    }
    var pendingCount:Int {lock.lock();defer{lock.unlock()};return pending.count}
}

struct NativePairStartSchedule {let electronicsRate:Double;let primerRate:Double;var choirRate:Double?=nil}
/// Initial file-zero START uses the same mute-until-both-accepted principle as
/// relocation. It preserves the precomputed count-in deadline, never seeks or
/// starts late to catch up, and returns no sample-atomic/acoustic guarantee.
enum NativePairStartTransaction {
    static func perform(electronics:NativeLocatorVoice,primers:NativeLocatorVoice,effective:Double,rate:Double,
                        electronicsGain:Float,primerGain:Float,choir:NativeLocatorVoice?=nil,choirGain:Float=0,clock:()->Double,permitted:()->Bool)->Result<NativePairStartSchedule,NativeLocatorFailure> {
        var succeeded=false
        defer{if !succeeded{electronics.volume=0;primers.volume=0;choir?.volume=0;electronics.stop();primers.stop();choir?.stop()}}
        var lastClock=clock()
        func check(_ label:String)throws {
            let permission=permitted(),now=clock()
            guard permission,[now,effective].allSatisfy(\.isFinite),now>=lastClock,
                  effective-now>=NativeLocatorPolicy.minimumSchedulingLead else{throw NativeLocatorFailure("Initial START lost STOP/route/health/lead fence: "+label)}
            lastClock=now
        }
        func effect(_ label:String,_ action:()->Void)throws{try check("before "+label);action();try check("after "+label)}
        func map(_ voice:NativeLocatorVoice)throws->Double {
            try check("before device clock")
            let before=clock(),device=voice.deviceCurrentTime,after=clock()
            try check("after device clock")
            guard let result=LocalDeviceClockMap(monotonicSample:(before+after)/2,deviceSample:device,sampledAt:after,uncertainty:(after-before)/2)
                .deviceDeadline(commonLocalDeadline:effective,now:after) else{throw NativeLocatorFailure("Initial START device clock invalid")}
            return result
        }
        do {
            guard TempoPolicy.acceptsNative(rate),electronicsGain.isFinite,primerGain.isFinite,
                  (0...1.0).contains(electronicsGain),(0...1.0).contains(primerGain),
                  choirGain.isFinite,(0...1.0).contains(choirGain),
                  electronics.currentTime==0,primers.currentTime==0,(choir?.currentTime ?? 0)==0 else{throw NativeLocatorFailure("Initial START rate/gain/file-zero validation failed")}
            try effect("mute electronics"){electronics.volume=0}
            try effect("mute primers"){primers.volume=0}
            try effect("electronics rate"){electronics.rate=Float(rate)}
            try effect("primer rate"){primers.rate=Float(rate)}
            if let choir {try effect("mute choir"){choir.volume=0};try effect("choir rate"){choir.rate=Float(rate)}}
            let ed=try map(electronics),pd=try map(primers)
            var eOK=false,pOK=false
            try effect("schedule electronics"){eOK=electronics.play(atTime:ed)}
            guard eOK else{throw NativeLocatorFailure("Initial electronics START rejected")}
            try effect("schedule primers"){pOK=primers.play(atTime:pd)}
            guard pOK else{throw NativeLocatorFailure("Initial partial START rejected")}
            if let choir {
                let cd=try map(choir);var accepted=false
                try effect("schedule choir"){accepted=choir.play(atTime:cd)}
                guard accepted else{throw NativeLocatorFailure("Initial choir START rejected")}
            }
            try effect("restore electronics gain"){electronics.volume=electronicsGain}
            try effect("restore primer gain"){primers.volume=primerGain}
            if let choir {try effect("restore choir gain"){choir.volume=choirGain}}
            let cr=choir.map{Double($0.rate)}
            let er=Double(electronics.rate),pr=Double(primers.rate)
            try check("final dual START")
            guard abs(er-rate)<0.0001,abs(pr-rate)<0.0001,cr.map({$0.isFinite && abs($0-rate)<0.0001}) ?? true else{throw NativeLocatorFailure("Initial START native rate readback diverged")}
            succeeded=true;return .success(.init(electronicsRate:er,primerRate:pr,choirRate:cr))
        }catch let failure as NativeLocatorFailure{return .failure(failure)}
        catch{return .failure(.init("Initial START failed: \(error)"))}
    }
}

/// Classifies only expiration of an already-authorized natural tail. This never
/// extends output lifetime or turns a route, STOP, health or wall failure into success.
enum NativeTailCompletionPolicy {
    static func completed(now:Double,tailDeadline:Double?,healthDeadline:Double,wallDeadline:Double,
                          capturedAt:Double,electronicsSource:Double,primerSource:Double,
                          routeValid:Bool,stopStillActive:Bool)->Bool {
        guard routeValid,stopStillActive,let tailDeadline,
              [now,tailDeadline,healthDeadline,wallDeadline,capturedAt,electronicsSource,primerSource].allSatisfy(\.isFinite),
              now>=tailDeadline,now<healthDeadline,now<wallDeadline,
              capturedAt<=now,now-capturedAt<=0.100,
              min(electronicsSource,primerSource)>=FullScoreMap.electronicsDuration-0.250,
              max(electronicsSource,primerSource)<=FullScoreMap.referenceDuration+0.001 else { return false }
        return true
    }
}
