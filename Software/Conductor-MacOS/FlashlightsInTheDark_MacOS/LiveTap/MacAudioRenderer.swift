import Foundation
import AVFoundation
import CoreAudio
import CryptoKit

/// Every output operation and synchronous STOP shares one lock and generation.
/// Preparation is silent. Only an explicit accepted physical-Space locator may
/// relocate source positions; regular following never seeks.
extension AVAudioPlayer:NativeLocatorVoice {}
final class MacAudioRenderer {
    private let queue=DispatchQueue(label:"resilient-follower.renderer",qos:.userInteractive)
    private let lock=NSLock()
    private let stopSignal=NativeStopSignal()
    private let cache=NativeSnapshotCache()
    private let tickLock=NSLock()
    private let tickQueue=DispatchQueue(label:"resilient-follower.actual-ticks",qos:.userInteractive)
    private let receiptQueue=DispatchQueue(label:"resilient-follower.tick-receipts",qos:.userInitiated)
    private let tickQueueGate=NativeTickQueueGate()
    private var tickFence=NativeCommandFence()
    private var tickSnapshot=MacRenderSnapshot()
    private var tickOutput:AudioOutputDevice?
    private var tickLease:AudioOutputLease?
    private let routeLock=NSLock()
    private var outputLease:AudioOutputLease?
    private var activeRouteID:UUID?
    private var progress=NativeProgressGate()
    private var fence=NativeCommandFence()
    private var rates=NativeRateQueue()
    private var electronics:AVAudioPlayer?
    private var primers:AVAudioPlayer?
    private var choir:AVAudioPlayer?
    private var tapTicks:TapTickRenderer?
    private var outputDeviceUID:String?
    private var timer:DispatchSourceTimer?
    private var snapshot=MacRenderSnapshot()
    private var startTime:Double?
    private var lastSource=0.0
    private var electronicsGain:Float=0
    private var primerGain:Float=0
    private var choirGain:Float=0
    // Retain temporary boosted assets through the entire frozen preparation/run.
    private var preparedGainAssets:[MacPreparedGainAsset]=[]
    var onFailure:((String,UInt64)->Void)?
    private static var now:Double {ProcessInfo.processInfo.systemUptime}
    /// Only explicit device UIDs are bound. OS default changes are never followed.
    private func routeMatches()->Bool {
        guard let uid=outputDeviceUID,let lease=outputLease,lease.isValid,AudioOutputDevices.matches(lease.device) else{return false}
        tickLock.lock();let tickOkay=tapTicks?.routeMatches==true;tickLock.unlock()
        return electronics?.currentDevice==uid && primers?.currentDevice==uid && choir?.currentDevice==uid && tickOkay
    }
    private func routeChanged(_ id:UUID) {
        routeLock.lock()
        guard activeRouteID==id else{routeLock.unlock();return}
        let epoch=stopSignal.requestOrJoin(),at=Self.now
        tickQueueGate.cancel();cache.markStop(epoch:epoch,at:at)
        routeLock.unlock()
        queue.async {[self] in
            lock.lock();routeLock.lock();let current=activeRouteID==id;routeLock.unlock()
            guard current else{lock.unlock();return}
            let generation=fence.generation
            stopOutputLocked(epoch:epoch,requestedAt:at);lock.unlock()
            onFailure?("Audio device list or selected output configuration changed. STOPPED; select the output and prepare again. No fallback is requested.",generation)
        }
    }
    /// Caller owns the hardware lock. Failure invalidation is atomic with detection,
    /// so no output command can slip between a detected fault and its STOP.
    private func stopOutputLocked(epoch explicitEpoch:UInt64?=nil,requestedAt:Double?=nil) {
        // A transaction noticing an already-latched UI STOP must preserve its
        // epoch so that the pending UI terminal callback can still be delivered.
        let epoch=explicitEpoch ?? (stopSignal.activeEpoch()==nil ? stopSignal.currentEpoch():stopSignal.request())
        let prior=cache.read(now:Self.now)
        tickQueueGate.cancel()
        routeLock.lock();activeRouteID=nil;routeLock.unlock()
        outputLease?.cancel();outputLease=nil
        fence.stop();rates.invalidate();timer?.cancel();timer=nil;progress.reset()
        electronics?.volume=0;primers?.volume=0;choir?.volume=0
        tickLock.lock();tickFence.stop();tapTicks?.stop();tickLease=nil;tickOutput=nil
        tickSnapshot.anyTickPlaying=tapTicks?.anyPlaying ?? false;tickSnapshot.stopRequestEpoch=epoch
        cache.publishTick(tickSnapshot);tickLock.unlock()
        electronics?.stop();primers?.stop();choir?.stop()
        snapshot.generation=fence.generation;snapshot.stoppedCheckAt=Self.now
        snapshot.stopRequestEpoch=epoch;snapshot.stopRequestedAt=requestedAt ?? (prior.stopRequestEpoch==epoch && prior.stopPending ? prior.stopRequestedAt:snapshot.stoppedCheckAt)
        snapshot.anyTickPlaying=cache.read(now:Self.now).anyTickPlaying
        snapshot.anyNativePlaying=(electronics?.isPlaying ?? false)||(primers?.isPlaying ?? false)||(choir?.isPlaying ?? false)||snapshot.anyTickPlaying
        snapshot.stoppedElectronicsSource=electronics?.currentTime ?? 0;snapshot.stoppedPrimerSource=primers?.currentTime ?? 0;snapshot.stoppedChoirSource=choir?.currentTime ?? 0
        snapshot.stoppedCheckAt=Self.now
        snapshot.playing=false;snapshot.scheduled=false;snapshot.prepared=false;snapshot.outputBindingsVerified=false
        snapshot.pendingRateCount=0;snapshot.controllerHealthDeadline=0;startTime=nil
        snapshot.nativeProgressing=false;snapshot.nativeProgressCount=0;snapshot.nativeProgressAt=0
        snapshot.nativeObservationPending=false;snapshot.stopPending=false
        snapshot.stopConfirmed = !snapshot.anyNativePlaying && !snapshot.anyTickPlaying
        cache.publish(snapshot)
    }
    /// Failure notification is deliberately outside the hardware lock.
    private func finishLocked(_ failure:String?,token expected:UInt64) {
        let shouldReport=failure != nil && fence.generation==expected
        if shouldReport{stopOutputLocked()}
        else{cache.publish(snapshot)}
        lock.unlock()
        if shouldReport,let failure{onFailure?(failure,expected)}
    }
    /// Synchronous internal preparation helper. The UI uses requestStop below.
    private func stop(){let epoch=stopSignal.request();let at=Self.now;cache.markStop(epoch:epoch,at:at);lock.lock();stopOutputLocked(epoch:epoch,requestedAt:at);lock.unlock()}
    /// Return means intent only, never confirmed quiet. Completion is off-main
    /// after native cleanup and supplies a fresh exact-epoch terminal receipt.
    /// Superseded cleanup does nothing and does not deliver an obsolete receipt.
    @discardableResult func requestStop(completion:@escaping(MacRenderSnapshot)->Void)->UInt64 {
        let epoch=stopSignal.requestOrJoin(),at=Self.now
        tickQueueGate.cancel()
        cache.markStop(epoch:epoch,at:at)
        queue.async {[self] in
            // The independent monitor finishes or rejects all queued work before
            // terminal quiet is observed. This wait never occupies the main actor.
            tickQueue.sync {}
            lock.lock()
            guard stopSignal.isRequested(epoch) else{lock.unlock();return}
            stopOutputLocked(epoch:epoch,requestedAt:at)
            let receipt=cache.read(now:Self.now);lock.unlock()
            guard stopSignal.isRequested(epoch) else{return}
            completion(receipt)
        }
        return epoch
    }
    /// Read-only terminal re-observation after a delayed UI receipt. It neither
    /// repeats STOP nor changes the generation, lease, gain or playback state.
    /// Superseded requests cannot publish or receive an obsolete quiet receipt.
    func refreshStoppedObservation(epoch:UInt64,generation:UInt64,completion:@escaping(MacRenderSnapshot?)->Void) {
        queue.async {[self] in
            lock.lock()
            func stillStopped()->Bool {
                stopSignal.isRequested(epoch) && !fence.permitted && fence.generation==generation
                    && snapshot.generation==generation && snapshot.stopRequestEpoch==epoch
                    && NativeStopReceipt.accepts(snapshot,epoch:epoch,now:snapshot.stoppedCheckAt)
            }
            guard stillStopped() else{lock.unlock();completion(nil);return}
            // Every value is a new native read. In particular, observing cached
            // quiet again must never manufacture a newer native timestamp.
            let electronicsPlaying=electronics?.isPlaying ?? false
            let primersPlaying=primers?.isPlaying ?? false
            let choirPlaying=choir?.isPlaying ?? false
            let electronicsSource=electronics?.currentTime ?? 0
            let primerSource=primers?.currentTime ?? 0
            let choirSource=choir?.currentTime ?? 0
            tickLock.lock();let tickPlaying=tapTicks?.anyPlaying ?? false;tickLock.unlock()
            let checkedAt=Self.now
            guard stillStopped() else{lock.unlock();completion(nil);return}
            snapshot.anyTickPlaying=tickPlaying
            snapshot.anyNativePlaying=electronicsPlaying || primersPlaying || choirPlaying || tickPlaying
            snapshot.stoppedElectronicsSource=electronicsSource;snapshot.stoppedPrimerSource=primerSource;snapshot.stoppedChoirSource=choirSource
            snapshot.stoppedCheckAt=checkedAt;snapshot.stopConfirmed = !snapshot.anyNativePlaying
            tickLock.lock();tickSnapshot.anyTickPlaying=tickPlaying;cache.publishTick(tickSnapshot);tickLock.unlock()
            cache.publish(snapshot)
            let receipt=snapshot;lock.unlock()
            completion(stopSignal.isRequested(epoch) ? receipt:nil)
        }
    }
    func prepare(resources:URL,outputUID:String,electronicsGain:Float,primerGain:Float,choirGain:Float=0,completion:@escaping(Result<MacRenderSnapshot,Error>)->Void) {
        let preparingStopEpoch=stopSignal.beginPreparation(),requestedAt=Self.now
        cache.markStop(epoch:preparingStopEpoch,at:requestedAt)
        queue.async {[self] in
            lock.lock()
            guard stopSignal.isRequested(preparingStopEpoch) else{lock.unlock();completion(.failure(NSError(domain:"PrepareCancelled",code:4)));return}
            stopOutputLocked(epoch:preparingStopEpoch,requestedAt:requestedAt)
            let preparingToken=fence.generation;lock.unlock()
            // Retire previous temporary assets only after STOP, outside the output lock.
            preparedGainAssets=[]
            var newGainAssets:[MacPreparedGainAsset]=[]
            var newPlayers:[AVAudioPlayer]=[]
            var newTicks:TapTickRenderer?
            var newLease:AudioOutputLease?
            var committed=false
            defer {
                if !committed {
                    for player in newPlayers{player.volume=0;player.stop()}
                    newTicks?.stop();newLease?.cancel()
                    routeLock.lock();if activeRouteID==newLease?.id{activeRouteID=nil};routeLock.unlock()
                }
            }
            do {
                guard [electronicsGain,primerGain,choirGain].allSatisfy({$0.isFinite && (0...MacPreparedGainAsset.maximumGain).contains($0)}) else{throw NSError(domain:"PrepareGain",code:1)}
                func verify(_ url:URL,_ expected:String)throws {
                    let data=try Data(contentsOf:url,options:.mappedIfSafe)
                    let hash=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
                    guard hash==expected else{throw NSError(domain:"AssetHash",code:1,userInfo:[NSLocalizedDescriptionKey:"Pinned audio hash mismatch: \(url.lastPathComponent)"])}
                }
                let e=resources.appendingPathComponent("demon-core-stereo.wav"),p=resources.appendingPathComponent("primers-normal.m4a")
                try verify(e,"1e816f597c97cfcec7b47e9add92dc094855de7722148e74fcf94b6f7d7d542b")
                try verify(p,"e13d3c4ba92f3a300d51040d20d9bd81f259230cdaca6dbf248eab42aa34a368")
                let c=resources.appendingPathComponent(CantamusChoirAsset.file)
                try verify(c,CantamusChoirAsset.sha256)
                guard let device=AudioOutputDevices.resolve(uid:outputUID),device.usable else {
                    throw NSError(domain:"Route",code:3,userInfo:[NSLocalizedDescriptionKey:"Selected output is missing, disconnected or not stereo. Choose an available output; no fallback is used."])
                }
                let uid=device.uid,route=device.id
                let lease=try AudioOutputLease(device:device){[weak self] id in self?.routeChanged(id)}
                newLease=lease
                routeLock.lock();activeRouteID=lease.id;routeLock.unlock()
                guard lease.isValid,AudioOutputDevices.matches(device) else{throw NSError(domain:"RouteChanged",code:4)}
                // Always start from the freshly hash-verified original assets: no stacked boost.
                let permitted = { [self] in stopSignal.isRequested(preparingStopEpoch) && lease.isValid }
                let eg=try MacPreparedGainAsset.prepare(source:e,gain:electronicsGain,permitted:permitted);newGainAssets.append(eg)
                let pg=try MacPreparedGainAsset.prepare(source:p,gain:primerGain,permitted:permitted);newGainAssets.append(pg)
                let cg=try MacPreparedGainAsset.prepare(source:c,gain:choirGain,permitted:permitted);newGainAssets.append(cg)
                let ep=try AVAudioPlayer(contentsOf:eg.url);newPlayers.append(ep)
                let pp=try AVAudioPlayer(contentsOf:pg.url);newPlayers.append(pp)
                let cp=try AVAudioPlayer(contentsOf:cg.url);newPlayers.append(cp)
                for player in [ep,pp,cp] {
                    player.volume=0;player.currentDevice=uid;player.enableRate=true;player.rate=1;player.currentTime=0
                    guard player.prepareToPlay(),player.currentDevice==uid,abs(player.duration-FullScoreMap.electronicsDuration)<0.020 else{throw NSError(domain:"Prepare",code:2)}
                }
                let ticks=try TapTickRenderer(deviceUID:uid);newTicks=ticks
                ep.volume=eg.nativeGain;pp.volume=pg.nativeGain;cp.volume=cg.nativeGain
                lock.lock()
                guard lease.isValid,AudioOutputDevices.matches(device),ep.currentDevice==uid,pp.currentDevice==uid,cp.currentDevice==uid,ticks.routeMatches,
                      fence.prepared(token:preparingToken,now:Self.now),stopSignal.arm(ifUnchanged:preparingStopEpoch) else {
                    lock.unlock();ep.stop();pp.stop();cp.stop();ticks.stop();throw NSError(domain:"PrepareCancelled",code:4)
                }
                preparedGainAssets=newGainAssets
                electronics=ep;primers=pp;choir=cp;outputDeviceUID=uid;outputLease=lease
                tickLock.lock();tapTicks=ticks;tickFence=fence;tickOutput=device;tickLease=lease
                tickSnapshot=MacRenderSnapshot(generation:fence.generation,stopRequestEpoch:preparingStopEpoch);cache.publishTick(tickSnapshot,reset:true);tickLock.unlock()
                self.electronicsGain=ep.volume;self.primerGain=pp.volume;self.choirGain=cp.volume
                rates.reset();lastSource=0;startTime=nil
                progress.reset()
                snapshot=MacRenderSnapshot(generation:fence.generation,stopRequestEpoch:preparingStopEpoch,prepared:true,capturedAt:Self.now,route:route)
                snapshot.choirPresent=true;snapshot.choirSource=cp.currentTime;snapshot.choirRate=Double(cp.rate);snapshot.outputName=device.name;snapshot.outputUID=uid;snapshot.outputChannels=device.channels;snapshot.outputSampleRate=device.sampleRate;snapshot.outputBindingsVerified=true
                committed=true
                cache.publish(snapshot)
                let ready=cache.read(now:Self.now);lock.unlock();completion(.success(ready))
            }catch{completion(.failure(error))}
        }
    }
    /// Off-main diagnostic getters only. This does not start or schedule audio.
    func inspectOutput(completion:@escaping(NativeOutputInspection)->Void) {
        queue.async {[self] in
            lock.lock()
            let valid=routeMatches()
            tickLock.lock()
            let result=NativeOutputInspection(selectedUID:outputDeviceUID ?? "",musicUIDs:[electronics?.currentDevice ?? "",primers?.currentDevice ?? "",choir?.currentDevice ?? ""],musicDeviceTimes:[electronics?.deviceCurrentTime ?? .nan,primers?.deviceCurrentTime ?? .nan,choir?.deviceCurrentTime ?? .nan],tickUIDs:tapTicks?.deviceUIDReadbacks ?? [],anyPlaying:(electronics?.isPlaying ?? false)||(primers?.isPlaying ?? false)||(choir?.isPlaying ?? false)||(tapTicks?.anyPlaying ?? false),prepared:snapshot.prepared,routeValid:valid)
            tickLock.unlock();lock.unlock();completion(result)
        }
    }
    func begin(healthDeadline:Double,wallDeadline:Double,completion:@escaping(UInt64?)->Void) {
        queue.async {[self] in completion(performBegin(healthDeadline:healthDeadline,wallDeadline:wallDeadline))}
    }
    private func performBegin(healthDeadline:Double,wallDeadline:Double)->UInt64? {
        lock.lock();defer{lock.unlock()}
        guard let beginEpoch=stopSignal.activeEpoch(),snapshot.prepared,electronics != nil,primers != nil,choir != nil,tapTicks != nil,routeMatches(),
              stopSignal.matches(beginEpoch),
              let current=fence.begin(now:Self.now,healthDeadline:healthDeadline,wallDeadline:wallDeadline) else{return nil}
        snapshot.generation=current;snapshot.controllerHealthDeadline=fence.healthDeadline
        snapshot.capturedAt=Self.now;rates.reset();startTime=nil;progress.reset()
        tickLock.lock();tickFence=fence;tickSnapshot=MacRenderSnapshot(generation:current,stopRequestEpoch:stopSignal.currentEpoch());cache.publishTick(tickSnapshot,reset:true);tickLock.unlock()
        tickQueueGate.arm(fence:fence,stopEpoch:beginEpoch)
        guard stopSignal.matches(beginEpoch) else{stopOutputLocked();return nil}
        cache.publish(snapshot)
        queue.async {[self] in startWatchdog(token:current)}
        return current // In particular, begin does NOT play a monitor tick.
    }
    /// Caller supplies the currently committed generation. Stale refresh is a no-op.
    func safety(healthDeadline:Double,wallDeadline:Double,tailDeadline:Double?,token expected:UInt64) {
        // Pure monitor lease refresh never waits for a music seek/preparation.
        let current=cache.read(now:Self.now)
        if current.generation==expected,!current.stopPending,let stopEpoch=stopSignal.activeEpoch() {
            tickQueueGate.refresh(healthDeadline:healthDeadline,wallDeadline:wallDeadline,tailDeadline:tailDeadline,stopEpoch:stopEpoch,now:Self.now)
        }
        queue.async {[self] in
            lock.lock();guard fence.owns(expected) else{lock.unlock();return}
            let okay=routeMatches() && fence.refresh(token:expected,now:Self.now,healthDeadline:healthDeadline,wallDeadline:wallDeadline,tailDeadline:tailDeadline)
            snapshot.controllerHealthDeadline=fence.healthDeadline
            if okay {
                tickLock.lock()
                _=tickFence.refresh(token:tickFence.generation,now:Self.now,healthDeadline:healthDeadline,wallDeadline:wallDeadline,tailDeadline:tailDeadline)
                tickLock.unlock()
            }
            finishLocked(okay ? nil:"Controller health, finite deadline or selected output route invalid",token:expected)
        }
    }
    /// Pure queue admission only. No native player, route or music/tick hardware
    /// lock is touched on the caller. Every attempt has an event-correlated receipt.
    @discardableResult func registerTapTick(eventID:Int,eventTime:Double,volume:Float,token expected:UInt64,completion:@escaping(NativeTickReceipt)->Void)->Bool {
        let queuedAt=Self.now
        guard let stopEpoch=stopSignal.activeEpoch(),
              let work=tickQueueGate.admit(eventID:eventID,eventTime:eventTime,volume:volume,token:expected,stopEpoch:stopEpoch,now:queuedAt) else {
            let receipt=NativeTickReceipt(eventID:eventID,eventTime:eventTime,token:expected,queuedAt:queuedAt,commandAt:nil,returnedAt:nil,nativeAccepted:false,outcome:"queue admission rejected: stale, repeated, full, stopped or wrong run")
            receiptQueue.async{completion(receipt)};return false
        }
        tickQueue.async {[self] in
            let receipt=performTapTick(work)
            tickQueueGate.finish(work)
            receiptQueue.async{completion(receipt)}
        }
        return true
    }
    private func performTapTick(_ work:NativeTickWork)->NativeTickReceipt {
        func receipt(_ result:Bool,_ outcome:String,_ command:Double?=nil,_ returned:Double?=nil)->NativeTickReceipt {
            .init(eventID:work.eventID,eventTime:work.eventTime,token:work.token,queuedAt:work.queuedAt,commandAt:command,returnedAt:returned,nativeAccepted:result,outcome:outcome)
        }
        guard stopSignal.matches(work.stopEpoch),tickQueueGate.eligible(work,now:Self.now) else{return receipt(false,"queued click dropped before native access: stale or stopped")}
        tickLock.lock()
        guard stopSignal.matches(work.stopEpoch),tickQueueGate.eligible(work,now:Self.now),tickFence.owns(work.token) else{tickLock.unlock();return receipt(false,"queued click dropped after monitor wait: stale or stopped")}
        let routeOkay=tickLease?.isValid==true && tickOutput.map{AudioOutputDevices.matches($0)}==true && tapTicks?.routeMatches==true
        let now=Self.now
        guard stopSignal.matches(work.stopEpoch),tickQueueGate.eligible(work,now:now) else{tickLock.unlock();return receipt(false,"queued click dropped after route check: stale or stopped")}
        guard tickFence.eligible(token:work.token,now:now,routeMatches:routeOkay) else {
            tickLock.unlock();_ = requestStop{_ in};return receipt(false,"native monitor route or health fault")
        }
        guard let tapTicks,tickFence.registerTick(eventTime:work.eventTime,volume:work.volume,token:work.token,now:now,routeMatches:routeOkay) else{tickLock.unlock();return receipt(false,"native event admission rejected")}
        // Never reuse a previous event's timing for a failed attempt.
        tickSnapshot.tickRegisteredCount=tickFence.registeredTicks;tickSnapshot.lastTickEventTime=work.eventTime
        tickSnapshot.lastTickCommandAt=now;tickSnapshot.lastTickVolume=work.volume
        guard stopSignal.matches(work.stopEpoch),tickQueueGate.eligible(work,now:Self.now) else {
            tickSnapshot.lastTickCommandAt=0;cache.publishTick(tickSnapshot);tickLock.unlock()
            return receipt(false,"queued click cancelled before play")
        }
        let result=tapTicks.play(volume:work.volume,clock:{Self.now},permitted:{[self] in
            stopSignal.matches(work.stopEpoch) && tickQueueGate.eligible(work,now:Self.now)
        })
        let stillCurrent=stopSignal.matches(work.stopEpoch)
        tickSnapshot.lastTickCommandAt=result.commandAt ?? 0
        if result.nativeAccepted{tickSnapshot.tickPlayAcceptedCount += 1}
        if result.needsStop || !stillCurrent{tapTicks.stop()}
        tickSnapshot.anyTickPlaying=tapTicks.anyPlaying;cache.publishTick(tickSnapshot)
        tickLock.unlock()
        if result.needsStop || !stillCurrent{_ = requestStop{_ in}}
        let outcome=stillCurrent ? result.outcome:"STOP intervened; "+result.outcome
        return receipt(result.nativeAccepted,outcome,result.commandAt,result.returnedAt)
    }
    func scheduleStart(at monotonic:Double,rate:Double,token expected:UInt64) {
        queue.async {[self] in
            lock.lock();guard fence.owns(expected) else{lock.unlock();return}
            var failure:String?;let now=Self.now
            if stopSignal.activeEpoch()==nil || !fence.eligible(token:expected,now:now,routeMatches:routeMatches()) || !monotonic.isFinite ||
                monotonic-now<0.100 || !TempoPolicy.acceptsNative(rate) || startTime != nil ||
                monotonic+0.100>=fence.healthDeadline || monotonic+0.100>=fence.wallDeadline || fence.tailDeadline != nil {
                failure="Local START lost scheduling lead or safety eligibility"
            }else if let ep=electronics,let pp=primers,let cp=choir,let stopEpoch=stopSignal.activeEpoch() {
                let result=NativePairStartTransaction.perform(electronics:ep,primers:pp,effective:monotonic,rate:rate,
                    electronicsGain:electronicsGain,primerGain:primerGain,choir:cp,choirGain:choirGain,clock:{Self.now},permitted:{[self] in
                        guard self.stopSignal.matches(stopEpoch) else{return false}
                        let routeOkay=self.routeMatches()
                        return self.stopSignal.matches(stopEpoch) && self.fence.eligible(token:expected,now:Self.now,routeMatches:routeOkay)
                            && monotonic+NativeLocatorPolicy.minimumSchedulingLead<self.fence.healthDeadline
                            && monotonic+NativeLocatorPolicy.minimumSchedulingLead<self.fence.wallDeadline
                    })
                switch result {
                case .failure(let error):failure=error.description
                case .success(let committed):
                    guard stopSignal.matches(stopEpoch) else{finishLocked("STOP before initial START publication",token:expected);return}
                    startTime=monotonic;progress.reset(effective:monotonic);snapshot.nativeEffective=monotonic
                    snapshot.scheduled=true;snapshot.rate=committed.electronicsRate;snapshot.primerRate=committed.primerRate;snapshot.choirRate=committed.choirRate ?? 1
                }
            }else{failure="Prepared Mac players missing"}
            finishLocked(failure,token:expected)
        }
    }
    #if DEBUG
    /// XCTest-only muted native fixture. Not compiled into distributed Release.
    /// This does not test or bypass the production locator/Space path.
    func startMutedTailFixture(source:Double,token expected:UInt64,completion:@escaping(Bool)->Void) {
        guard NSClassFromString("XCTestCase") != nil else { completion(false);return }
        queue.async {[self] in
            lock.lock()
            guard fence.owns(expected),snapshot.prepared,startTime==nil,electronicsGain==0,primerGain==0,choirGain==0,
                  source>=FullScoreMap.scoreEndSource-2,source<FullScoreMap.scoreEndSource,
                  stopSignal.activeEpoch() != nil,routeMatches(),let ep=electronics,let pp=primers,let cp=choir else { lock.unlock();completion(false);return }
            ep.volume=0;pp.volume=0;cp.volume=0;ep.currentTime=source;pp.currentTime=source;cp.currentTime=source
            ep.rate=1;pp.rate=1;cp.rate=1
            let effective=Self.now+0.300
            guard fence.eligible(token:expected,now:Self.now,routeMatches:routeMatches()),effective+0.100<fence.healthDeadline,
                  ep.play(atTime:ep.deviceCurrentTime+(effective-Self.now)),
                  pp.play(atTime:pp.deviceCurrentTime+(effective-Self.now)),
                  cp.play(atTime:cp.deviceCurrentTime+(effective-Self.now)),effective-Self.now>0.100,
                  stopSignal.activeEpoch() != nil else {
                finishLocked("Muted test fixture scheduling failed",token:expected);completion(false);return
            }
            startTime=effective;progress.reset(effective:effective);snapshot.nativeEffective=effective
            snapshot.scheduled=true;snapshot.rate=1;snapshot.primerRate=1;snapshot.choirRate=1;cache.publish(snapshot)
            lock.unlock();completion(true)
        }
    }
    #endif
    func scheduleRate(_ segment:ControllerSegment,token expected:UInt64) {
        queue.async {[self] in
            lock.lock();guard fence.owns(expected),fence.tailDeadline==nil else{lock.unlock();return}
            let now=Self.now
            guard fence.eligible(token:expected,now:now,routeMatches:routeMatches()),let startTime,
                  segment.effective>startTime,segment.effective<fence.healthDeadline,segment.effective<fence.wallDeadline,
                  rates.admit(segment,now:now) else {
                finishLocked("Local ordered rate schedule invalid",token:expected);return
            }
            snapshot.pendingRateCount=rates.pending.count;cache.publish(snapshot);lock.unlock()
            queue.asyncAfter(deadline:.now()+max(0,segment.effective-Self.now)) {[self] in applyDueRates(token:expected,wakeRevision:segment.revision)}
        }
    }
    /// Freeze only at a future committed revision, after earlier ordered rates.
    /// The same immutable revision/deadline is sent to admitted phones first.
    func scheduleJointTail(_ segment:ControllerSegment,deadline:Double,token expected:UInt64) {
        guard segment.effective-Self.now>=0.150,deadline>segment.effective else {
            requestStop(completion:{ _ in });onFailure?("Joint tail lost future scheduling lead",expected);return
        }
        scheduleRate(segment,token:expected)
        queue.asyncAfter(deadline:.now()+max(0,segment.effective-Self.now)) {[self] in
            applyDueRates(token:expected,wakeRevision:segment.revision)
            lock.lock()
            guard fence.owns(expected) else { lock.unlock(); return }
            let now=Self.now
            guard stopSignal.activeEpoch() != nil,routeMatches(),rates.appliedRevision==segment.revision,
                  now-segment.effective<=0.100,let ep=electronics,let pp=primers,let cp=choir,ep.isPlaying,pp.isPlaying,cp.isPlaying,
                  cp.currentTime>=FullScoreMap.scoreEndSource,abs(cp.currentTime-segment.position(at:now))<=0.150,abs(Double(cp.rate)-segment.rate)<0.0001,
                  min(ep.currentTime,pp.currentTime)>=FullScoreMap.scoreEndSource,
                  abs(ep.currentTime-segment.position(at:now))<=0.150,
                  abs(pp.currentTime-segment.position(at:now))<=0.150,
                  abs(Double(ep.rate)-segment.rate)<0.0001,abs(Double(pp.rate)-segment.rate)<0.0001,
                  fence.adoptTailDeadline(deadline,now:now) else {
                finishLocked("Joint tail native commitment failed",token:expected);return
            }
            tickLock.lock();let tickOkay=tickFence.adoptTailDeadline(deadline,now:now);tickLock.unlock()
            guard tickOkay else { finishLocked("Joint tail monitor deadline failed",token:expected);return }
            tickQueueGate.adoptTailDeadline(deadline,now:now)
            rates.invalidate();snapshot.pendingRateCount=0;capture(now:now);cache.publish(snapshot);lock.unlock()
        }
    }
    private func applyDueRates(token expected:UInt64,wakeRevision:Int) {
        lock.lock();guard fence.owns(expected),fence.tailDeadline==nil else{lock.unlock();return}
        var failure:String?
        while let segment=rates.firstDue(at:Self.now) {
            guard let stopEpoch=stopSignal.activeEpoch() else{failure="STOP before rate apply";break}
            let routeOkay=routeMatches(),actual=Self.now
            guard stopSignal.matches(stopEpoch),fence.eligible(token:expected,now:actual,routeMatches:routeOkay),
                  let ep=electronics,let pp=primers,let cp=choir,ep.isPlaying,pp.isPlaying,cp.isPlaying,
                  TempoPolicy.acceptsNative(segment.rate),rates.commit(segment,at:actual) else {
                failure="Local rate apply missed deadline, player, health or output route fence";break
            }
            guard stopSignal.matches(stopEpoch) else{failure="STOP before electronics rate";break}
            ep.rate=Float(segment.rate)
            guard stopSignal.matches(stopEpoch) else{failure="STOP before primer rate";break}
            pp.rate=Float(segment.rate)
            guard stopSignal.matches(stopEpoch) else{failure="STOP before choir rate";break}
            cp.rate=Float(segment.rate)
            guard stopSignal.matches(stopEpoch) else{failure="STOP during rate apply";break}
            snapshot.appliedAt=actual;snapshot.appliedRevision=rates.appliedRevision
            snapshot.rate=Double(ep.rate);snapshot.primerRate=Double(pp.rate);snapshot.choirRate=Double(cp.rate)
            snapshot.pendingRateCount=rates.pending.count
        }
        // Dispatch and event clocks are distinct samplings. An early wake must not
        // lose its segment and then apply it >30 ms late at the next fallback tick.
        let retry=rates.retryDeadline(forWakeRevision:wakeRevision,now:Self.now)
        finishLocked(failure,token:expected)
        if failure==nil,let retry {
            queue.asyncAfter(deadline:.now()+max(0.0002,retry-Self.now)) {[self] in applyDueRates(token:expected,wakeRevision:wakeRevision)}
        }
    }
    /// A semantic three-track transaction, not a sample-atomic hardware seek.
    /// Dispatched only for one accepted, nonrepeat physical Space after
    /// an operator staged a measure. Return/typing never calls this method.
    /// Preserve the exact requested onset at a new common future start, including
    /// primer attacks. The intentional restart gap is disclosed to the operator.
    func commitLocator(source:Double,eventTime:Double,rate:Double,token expected:UInt64,completion:@escaping(LocalLocatorOutcome)->Void) {
        cache.markLocator(generation:expected)
        queue.async {[self] in
            // The caller records genuine input in the pure tick gate before this
            // dispatch. Its click may be muted/dropped: playback success is not
            // operator authorization and music never waits for a tick OS call.
            completion(performLocator(source:source,eventTime:eventTime,rate:rate,token:expected))
        }
    }
    private func performLocator(source:Double,eventTime:Double,rate:Double,token expected:UInt64)->LocalLocatorOutcome {
        lock.lock()
        guard fence.owns(expected),let stopEpoch=stopSignal.activeEpoch() else{lock.unlock();return .superseded}
        if let evidence=tickQueueGate.evidence(stopEpoch:stopEpoch) {
            fence.synchronizeTickEvidence(lastEvent:evidence.lastEvent,count:evidence.count)
        }
        let nativePlaying=(electronics?.isPlaying ?? false) && (primers?.isPlaying ?? false) && (choir?.isPlaying ?? false)
        let routeOkay=routeMatches(),commandAt=Self.now
        guard stopSignal.matches(stopEpoch) else{lock.unlock();return .superseded}
        let decision=NativeLocatorPreflight.assess(fence:fence,token:expected,now:commandAt,eventTime:eventTime,
            source:source,rate:rate,bothPlaying:nativePlaying,scheduled:snapshot.scheduled || startTime==nil || (startTime ?? .infinity)>commandAt,routeMatches:routeOkay)
        switch decision {
        case .superseded:lock.unlock();return .superseded
        case .rejected(let reason):
            cache.cancelLocator(generation:expected);snapshot.nativeObservationPending=false
            capture(now:Self.now);cache.publish(snapshot);let observation=cache.read(now:Self.now);lock.unlock();return .rejected(reason:reason,snapshot:observation)
        case .fault(let reason):finishLocked(reason,token:expected);return .failed(reason)
        case .ready:break
        }
        guard let ep=electronics,let pp=primers,let cp=choir,
              let current=fence.commitLocator(token:expected,now:commandAt,eventTime:eventTime,source:source,rate:rate,routeMatches:routeOkay) else {
            let reason="Locator validation changed before mutation; music continues"
            cache.cancelLocator(generation:expected);snapshot.nativeObservationPending=false
            capture(now:Self.now);cache.publish(snapshot);let observation=cache.read(now:Self.now);lock.unlock();return .rejected(reason:reason,snapshot:observation)
        }
        // Generation changes BEFORE any player operation. Old queued START, rate,
        // tail and watchdog closures can no longer affect this or a later run.
        rates.reset();timer?.cancel();timer=nil;startTime=nil;progress.reset()
        snapshot.generation=current;snapshot.pendingRateCount=0;snapshot.playing=false;snapshot.scheduled=false
        snapshot.nativeObservationPending=true;snapshot.nativeProgressing=false;snapshot.nativeProgressCount=0;snapshot.nativeProgressAt=0
        cache.publish(snapshot)
        let result=NativeLocatorTransaction.perform(electronics:ep,primers:pp,source:source,rate:rate,
            commandAt:commandAt,electronicsGain:electronicsGain,primerGain:primerGain,choir:cp,choirGain:choirGain,
            healthDeadline:fence.healthDeadline,wallDeadline:fence.wallDeadline,
            clock:{Self.now},permitted:{[self] in
                guard stopSignal.matches(stopEpoch) else{return false}
                let routeOkay=routeMatches()
                return stopSignal.matches(stopEpoch) && fence.eligible(token:current,now:Self.now,routeMatches:routeOkay)
            })
        switch result {
        case .failure(let failure):
            finishLocked(failure.description,token:current);return .failed(failure.description)
        case .success(let scheduled):
            // Close the interval between the transaction's final check and its
            // published result. A concurrently requested STOP must fail closed.
            guard stopSignal.matches(stopEpoch),fence.eligible(token:current,now:Self.now,routeMatches:routeMatches()) else {
                finishLocked("STOP, route or deadline changed before locator publication",token:current);return .failed("STOP, route or deadline changed before locator publication")
            }
            startTime=scheduled.effective;progress.reset(effective:scheduled.effective);snapshot.nativeEffective=scheduled.effective
            snapshot.nativeObservationPending=false
            lastSource=min(scheduled.electronicsSource,scheduled.primerSource)
            snapshot.source=scheduled.electronicsSource;snapshot.primerSource=scheduled.primerSource;snapshot.choirSource=scheduled.choirSource ?? source
            snapshot.rate=scheduled.electronicsRate;snapshot.primerRate=scheduled.primerRate;snapshot.choirRate=scheduled.choirRate ?? rate
            snapshot.capturedAt=scheduled.completedAt;snapshot.localSkew=scheduled.primerSource-scheduled.electronicsSource
            snapshot.playing=false;snapshot.scheduled=true;snapshot.appliedAt=0;snapshot.appliedRevision=0
            snapshot.controllerHealthDeadline=fence.healthDeadline
            snapshot.locatorCount=fence.locatorCount;snapshot.lastLocatorEventTime=eventTime
            snapshot.lastLocatorCommandAt=commandAt;snapshot.lastLocatorEffective=scheduled.effective
            snapshot.lastLocatorTargetSource=source
            snapshot.anyTickPlaying=cache.read(now:Self.now).anyTickPlaying
            snapshot.anyNativePlaying=ep.isPlaying || pp.isPlaying || cp.isPlaying || snapshot.anyTickPlaying
            cache.publish(snapshot)
            let commit=LocalLocatorCommit(generation:current,eventTime:eventTime,commandAt:commandAt,
                effective:scheduled.effective,targetSource:source,scheduledSource:source,rate:scheduled.electronicsRate,snapshot:cache.read(now:Self.now))
            // The actual tick was already admitted with the immutable monitor
            // token. Successful relocation never touches or restarts that voice.
            queue.async {[self] in startWatchdog(token:current)}
            lock.unlock();return .committed(commit)
        }
    }
    /// Fresh sources and queue invalidation are atomic. Health still applies in tail.
    func freezeTail(token expected:UInt64,completion:@escaping(LocalTailCommit?)->Void) {
        queue.async {[self] in completion(performFreezeTail(token:expected))}
    }
    private func performFreezeTail(token expected:UInt64)->LocalTailCommit? {
        lock.lock()
        // A late callback from an old run must never stop the current generation.
        guard fence.owns(expected) else{lock.unlock();return nil}
        guard let stopEpoch=stopSignal.activeEpoch(),let ep=electronics,let pp=primers,let cp=choir,ep.isPlaying,pp.isPlaying,cp.isPlaying else {
            finishLocked("Atomic local tail lost a playing native track",token:expected);return nil
        }
        let now=Self.now,es=ep.currentTime,ps=pp.currentTime,rate=Double(ep.rate),primerRate=Double(pp.rate)
        guard cp.currentTime.isFinite,cp.currentTime>=FullScoreMap.scoreEndSource,abs(cp.currentTime-es)<=0.150,abs(Double(cp.rate)-rate)<0.0001,
              stopSignal.matches(stopEpoch),let bound=fence.freezeTail(token:expected,now:now,electronicsSource:es,primerSource:ps,
                                         electronicsRate:rate,primerRate:primerRate,routeMatches:routeMatches()) else {
            finishLocked("Atomic local tail source, rate, health, deadline or route validation failed",token:expected);return nil
        }
        guard stopSignal.matches(stopEpoch) else{finishLocked("STOP during native tail observation",token:expected);return nil}
        tickLock.lock();let monitorBoundOkay=tickFence.adoptTailDeadline(bound,now:Self.now);tickLock.unlock()
        guard monitorBoundOkay else{finishLocked("Actual-tap monitor tail bound invalid",token:expected);return nil}
        tickQueueGate.adoptTailDeadline(bound,now:Self.now)
        rates.invalidate();snapshot.pendingRateCount=0
        snapshot.source=es;snapshot.primerSource=ps;snapshot.choirSource=cp.currentTime;snapshot.rate=rate;snapshot.primerRate=primerRate;snapshot.choirRate=Double(cp.rate)
        snapshot.capturedAt=now;snapshot.playing=true;snapshot.localSkew=ps-es
        cache.publish(snapshot)
        let commit=LocalTailCommit(snapshot:cache.read(now:Self.now),deadline:bound,rate:rate)
        lock.unlock();return commit
    }
    private func capture(now:Double) {
        tickLock.lock();tickSnapshot.anyTickPlaying=tapTicks?.anyPlaying ?? false
        cache.publishTick(tickSnapshot);tickLock.unlock()
        snapshot.anyTickPlaying=cache.read(now:now).anyTickPlaying
        snapshot.anyNativePlaying=(electronics?.isPlaying ?? false)||(primers?.isPlaying ?? false)||(choir?.isPlaying ?? false)||snapshot.anyTickPlaying
        if !fence.permitted {return}
        snapshot.capturedAt=now;snapshot.controllerHealthDeadline=fence.healthDeadline
        if let start=startTime,let ep=electronics,let pp=primers,let cp=choir {
            snapshot.scheduled=now<start
            if now>=start {
                // AVAudioPlayer may reset currentTime at natural EOF. Preserve the
                // known file endpoint only after a bounded, observed tail approach.
                let completing=fence.tailDeadline != nil && lastSource>=FullScoreMap.electronicsDuration-0.250
                let es = completing && !ep.isPlaying ? FullScoreMap.electronicsDuration : ep.currentTime
                let ps = completing && !pp.isPlaying ? FullScoreMap.electronicsDuration : pp.currentTime
                let cs = completing && !cp.isPlaying ? CantamusChoirAsset.duration : cp.currentTime
                snapshot.source=es;snapshot.primerSource=ps;snapshot.choirSource=cs;snapshot.choirRate=Double(cp.rate);snapshot.localSkew=ps-es
                snapshot.rate=Double(ep.rate);snapshot.primerRate=Double(pp.rate)
                snapshot.playing=progress.sample(now:now,electronics:es,primers:ps,bothPlaying:ep.isPlaying && pp.isPlaying && cp.isPlaying)
                snapshot.nativeProgressing=snapshot.playing;snapshot.nativeProgressCount=progress.count;snapshot.nativeProgressAt=progress.advancedAt
                if es.isFinite,ps.isFinite,cs.isFinite{lastSource=max(lastSource,min(es,ps,cs))}
            }else{snapshot.playing=false;snapshot.nativeProgressing=false}
        }
    }
    /// Never waits for the music lock and never touches a native audio object.
    func observe()->MacRenderSnapshot {cache.read(now:Self.now)}
    private func startWatchdog(token expected:UInt64) {
        lock.lock();guard fence.owns(expected) else{lock.unlock();return};timer?.cancel()
        let source=DispatchSource.makeTimerSource(queue:queue)
        source.schedule(deadline:.now(),repeating:.milliseconds(20),leeway:.milliseconds(1))
        source.setEventHandler {[weak self] in
            guard let self else{return};self.lock.lock()
            guard self.fence.owns(expected) else{self.lock.unlock();return}
            let now=Self.now;var failure:String?
            if self.stopSignal.activeEpoch()==nil{failure="STOP intent latched"}
            else if !self.routeMatches(){failure="Selected output route changed"}
            else if !self.fence.eligible(token:expected,now:now,routeMatches:true){
                let completed=self.snapshot.choirSource>=CantamusChoirAsset.duration-0.250 && NativeTailCompletionPolicy.completed(now:now,tailDeadline:self.fence.tailDeadline,
                    healthDeadline:self.fence.healthDeadline,wallDeadline:self.fence.wallDeadline,
                    capturedAt:self.snapshot.capturedAt,electronicsSource:self.snapshot.source,primerSource:self.snapshot.primerSource,
                    routeValid:true,stopStillActive:self.stopSignal.activeEpoch() != nil)
                failure=completed ? "Natural audio completion":"Mac controller-health, tail or wall safety deadline expired"
            }
            else if let ep=self.electronics,let pp=self.primers,let cp=self.choir {
                self.capture(now:now)
                if let start=self.startTime,now>=start {
                    if ![self.snapshot.source,self.snapshot.primerSource,self.snapshot.choirSource,self.snapshot.rate,self.snapshot.primerRate,self.snapshot.choirRate].allSatisfy(\.isFinite) || abs(self.snapshot.localSkew)>0.150 || abs(self.snapshot.choirSource-self.snapshot.source)>0.150 || abs(self.snapshot.choirRate-self.snapshot.rate)>0.0001 {
                        failure="Mac native source/rate observation invalid or tracks diverged"
                    }else if now-start>0.100 && (!ep.isPlaying || !pp.isPlaying || !cp.isPlaying) {
                        if self.fence.tailDeadline != nil && self.lastSource>=FullScoreMap.electronicsDuration-0.250 {
                            // One native EOF is not permission to truncate its peer.
                            if !ep.isPlaying && !pp.isPlaying && !cp.isPlaying { failure="Natural audio completion" }
                        } else { failure="Mac player unexpectedly stopped" }
                    }else if self.progress.stalled(at:now) {
                        failure="Both native source clocks failed to demonstrate fresh progress"
                    }
                }
            }else{failure="Mac prepared player missing"}
            self.finishLocked(failure,token:expected)
        }
        timer=source;source.resume();lock.unlock()
    }
}
