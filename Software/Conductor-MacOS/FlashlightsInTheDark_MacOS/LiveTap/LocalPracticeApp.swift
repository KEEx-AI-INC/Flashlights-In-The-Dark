import SwiftUI
import AppKit
import CryptoKit

@MainActor final class LocalPracticeState:ObservableObject {
    @Published var core=LocalPracticeController()
    @Published var phonesEngaged=false { didSet { core.jointScheduling=phonesEngaged } }
    private var jointLocalCompleted=false
    // Bench transport hooks enqueue immutable commands before native scheduling.
    // They must never block on socket delivery or peer acknowledgments.
    var networkControl: ((LocalPracticeController, LocalPracticeOutput, Double) -> Bool)?
    var networkStop: ((LiveTapStopCause, String, Double) -> Void)?
    @Published var local=MacRenderSnapshot()
    @Published var jointPreparationPending=false
    @Published var preparing=false
    @Published var stopping=false
    @Published var stopConfirmationNeedsRetry=false
    @Published var error=""
    @Published var electronicsGain=0.25
    @Published var primerGain=0.25
    @Published var choirGain=0.094
    @Published var tickGain=0.30
    @Published var eventSerial=0
    @Published var registeredTapHistory:[RegisteredTapDisplay]=[]
    @Published var tapAnalyzer:RevisableTapAnalyzer?
    @Published var lastRawEventTime:Double?
    @Published var lastRawRegisteredAt:Double?
    @Published var lastTickStatus="No tick requested"
    @Published var backgrounded=false
    @Published var tapInputFocused=false
    @Published var diagnosticsTruncated=false
    @Published var diagnosticsIncomplete=false
    @Published var score:[QuarterDisplay]=[]
    @Published var outputDevices:[AudioOutputDevice]=[]
    @Published var selectedOutputUID=""
    @Published var outputRefreshing=false
    private var outputRefreshID=UUID()
    private let discoveryQueue=DispatchQueue(label:"flashlights.output-discovery",qos:.userInitiated)
    var canChangeOutput:Bool{core.phase == .stopped && !preparing && !stopping && !outputRefreshing}
    var selectedOutput:AudioOutputDevice?{outputDevices.first{$0.uid==selectedOutputUID && $0.usable}}
    var outputStatus:String {
        if local.outputBindingsVerified && local.prepared {
            return "Bound: \(local.outputName) • \(local.outputChannels) ch • \(Int(local.outputSampleRate)) Hz • all 5 player UIDs verified at preparation"
        }
        return selectedOutput == nil ? "No usable selected output. Refresh and choose an available stereo device.":"Selected only; not bound until Prepare & ARM. No system-output fallback."
    }
    func refreshOutputs() {
        guard canChangeOutput else{return}
        outputRefreshing=true;let id=UUID();outputRefreshID=id
        discoveryQueue.async {[weak self] in
            let devices=AudioOutputDevices.list()
            Task{@MainActor in
                guard let self,self.outputRefreshID==id else{return}
                self.outputDevices=devices;self.outputRefreshing=false
                // Discovery never selects or substitutes a route, including first launch.
                // Keep the explicit UID even when absent; the operator must reselect while stopped.
            }
        }
    }
    func selectOutput(_ uid:String) {
        guard canChangeOutput,uid != selectedOutputUID else{return}
        preparationID=UUID();selectedOutputUID=uid
        // Even stopped selection requires fresh native cleanup before re-preparing.
        stop("Output selection changed; previous preparation discarded")
    }
    weak var tapView:LocalTapNSView?
    var hasTapInputFocus:Bool {tapInputFocused && NSApp.isActive && tapView?.window?.isKeyWindow == true}
    private let renderer=MacAudioRenderer()
    private var timer:Timer?
    private var timingActivity:NSObjectProtocol?
    private var preparationID=UUID()
    private var inputAdmission=PreparationInputGate()
    private var token:UInt64?
    private var monitorToken:UInt64?
    private var pendingStopEpoch:UInt64?
    private var stopRequestID=UUID()
    private struct PendingChartInput {let id:Int;let timestamp:Double;let receipt:Double}
    private var pendingChartInputs:[PendingChartInput]=[]
    private var pendingBeginInputs:[PendingChartInput]=[]
    private var runTag=""
    private var expectedRunGeneration:UInt64=0
    private var startLogged=false,stopLogged=false
    private var stopEventTimestamp:Double?
    private var stopRequestedAt=0.0
    private var postStopUntil=0.0
    private var lastStoppedObservation=0.0
    private lazy var diagnosticWriter:AsyncDiagnosticWriter = {
        let directory=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("FlashlightsInTheDark/LiveTapDiagnostics")
        return AsyncDiagnosticWriter(directory:directory){[weak self] status in
            Task{@MainActor in self?.receiveDiagnosticStatus(status)}
        }
    }()
    private func receiveDiagnosticStatus(_ status:DiagnosticWriterStatus) {
        guard status.run==runTag else{return}
        diagnosticsTruncated = diagnosticsTruncated || status.truncated
        diagnosticsIncomplete = diagnosticsIncomplete || status.incomplete
    }
    var now:Double{ProcessInfo.processInfo.systemUptime}
    var canPrepare:Bool{canChangeOutput && selectedOutput != nil}
    var canEditMusicMix:Bool {core.phase == .stopped && !preparing && !stopping && !jointPreparationPending && !local.prepared}
    func setMusicGain(_ component:String,_ value:Double) {
        guard canEditMusicMix,value.isFinite,(0...2).contains(value) else{return}
        switch component {
        case "electronics":electronicsGain=value
        case "primers":primerGain=value
        case "choir":choirGain=value
        default:break
        }
    }

    init() {
        if let url=Bundle.main.url(forResource:"full-score-manifest",withExtension:"json"),let data=try? Data(contentsOf:url),SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()=="29be42bad4ac63903ee68d0f8ac9342f41abaa00a856656dc8f2ab47835c7e56",let display=try? JSONDecoder().decode(ScoreDisplayManifest.self,from:data){score=display.quarterOnsets;_ = core.configure(rows:score);if let grid=core.follower?.grid{tapAnalyzer=RevisableTapAnalyzer(grid:grid)}}
        renderer.onFailure={[weak self] reason,generation in Task{@MainActor in guard let self,self.token==generation || (self.token==nil && self.local.generation==generation && self.core.phase != .stopped) else{return};if reason == "Natural audio completion",self.phonesEngaged,self.core.phase == .tail {
            self.jointLocalCompleted=true;self.local=self.renderer.observe();self.error="Mac tail complete; waiting for the common flock deadline.";return
        };self.stop(reason)}}
        timer = MainRunLoopTimerTarget.repeating(every: 0.025, owner: self) { $0.tick() }
        refreshOutputs()
    }
    private func trace(_ event:String,_ fields:[String:Any]=[:]) {
        guard !runTag.isEmpty else{return}
        // Freeze event provenance before crossing the serial writer boundary.
        // Serialization/admission is bounded; filesystem work is never on main.
        var row=fields;row["event"]=event;row["mode"]="integrated-live-tap";row["monotonic"]=now;row["pid"]=ProcessInfo.processInfo.processIdentifier
        if DiagnosticsBudget.terminalLimits[event] != nil {
            let status=diagnosticWriter.currentStatus()
            row["routineLogRowsDropped"]=status.droppedRoutineRows;row["diagnosticTruncated"]=status.truncated;row["diagnosticIncomplete"]=status.incomplete
        }
        row["runTag"]=runTag;row["generation"]=local.generation;row["expectedRunGeneration"]=expectedRunGeneration
        guard var data=try? JSONSerialization.data(withJSONObject:row,options:.sortedKeys) else{diagnosticsIncomplete=true;return}
        data.append(10)
        receiveDiagnosticStatus(diagnosticWriter.append(run:runTag,event:event,data:data).status)
    }
    func prepare(armAdmission: (() -> Bool)? = nil) {
        guard canPrepare,let resources=Bundle.main.resourceURL else{return}
        inputAdmission.block()
        jointLocalCompleted=false;preparationID=UUID();let id=preparationID;preparing=true;error="Verifying and preparing three complete tracks silently…"
        renderer.prepare(resources:resources,outputUID:selectedOutputUID,electronicsGain:Float(electronicsGain),primerGain:Float(primerGain),choirGain:Float(choirGain)){[weak self] result in Task{@MainActor in
            guard let self,self.preparationID==id,!self.stopping else{return}
            switch result {
            case .success(let observation):
                self.local=observation
                // Keep the core stopped while prior rows drain and the new log opens.
                // STOP invalidates id immediately and never waits for this queue.
                let newRun=SHA256.hash(data:Data(UUID().uuidString.utf8)).map{String(format:"%02x",$0)}.joined()
                self.error="Tracks prepared silently; opening the bounded diagnostic log…"
                let admitted=self.diagnosticWriter.beginRun(newRun,stopped:self.core.phase == .stopped){[weak self] rotation in
                    Task{@MainActor in
                        guard let self,self.preparationID==id,self.preparing,!self.stopping,self.core.phase == .stopped else{return}
                        switch rotation {
                        case .failure(let failure):self.stop("Diagnostic log preparation failed: \(failure.localizedDescription)")
                        case .success(let status):
                            self.runTag=newRun;self.diagnosticsTruncated=status.truncated;self.diagnosticsIncomplete=status.incomplete
                            let fresh=self.renderer.observe()
                            guard fresh.generation==observation.generation,fresh.prepared,fresh.outputBindingsVerified,!fresh.stopPending else{self.stop("Output changed during preparation; reselect and prepare again");return}
                            self.local=fresh
                            guard armAdmission?() ?? true else { self.stop("Included phones no longer ready; preparation cancelled"); return }
                            guard self.core.arm(local:fresh,now:self.now) else{self.stop(self.core.message);return}
                            if !self.jointPreparationPending { self.inputAdmission.ready(at:self.now) }
                            self.preparing=false;self.token=nil;self.monitorToken=nil;self.expectedRunGeneration=observation.generation+1
                            self.startLogged=false;self.stopLogged=false;self.stopEventTimestamp=nil;self.stopRequestedAt=0;self.postStopUntil=0
                            self.registeredTapHistory=[];self.lastRawEventTime=nil;self.lastRawRegisteredAt=nil;self.tapAnalyzer?.reset()
                            self.trace("RUN_OPENED",["preparedGeneration":observation.generation,"route":observation.route,"outputUID":observation.outputUID,"outputName":observation.outputName,"outputChannels":observation.outputChannels,"outputSampleRate":observation.outputSampleRate,"allFivePlayerBindingsVerified":observation.outputBindingsVerified])
                            self.timingActivity=ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep],reason:"Keep requested local rehearsal timing responsive")
                            self.error="LOCAL READY • press Space only when you want to start the count-in. Flock readiness is separate."
                            self.focusKeys()
                        }
                    }
                }
                if !admitted{self.stop("Diagnostic rotation still pending or refused; preparation cancelled")}
            case .failure(let failure):self.preparing=false;self.error="Preparation failed: \(failure.localizedDescription)"
            }
        }}
    }
    func completeJointPreparation() {
        inputAdmission.ready(at:now); jointPreparationPending=false
    }
    func inputFocusLost(){backgrounded=true}
    func focusKeys(){backgrounded=false;if let tapView{tapView.window?.makeFirstResponder(tapView)}}
    func tap(_ event:NSEvent) {
        guard NSApp.isActive,!NSApp.isHidden,NSApp.keyWindow != nil else{return}
        registeredInput(timestamp:event.timestamp,repeated:event.isARepeat)
    }

    private func registeredInput(timestamp: Double, repeated: Bool) {
        // An early Space is ignored, never queued or consumed as performed count 1.
        guard inputAdmission.permits(eventTime:timestamp,jointPreparing:jointPreparationPending) else { return }
        if phonesEngaged { core.cancelLocator() }
        let handlerEnteredAt=now
        local=renderer.observe();let old=core.registeredTaps
        let predictionBefore=core.follower?.hasStarted == true ? core.follower?.quarter(at:timestamp):nil
        let receiptAt=now
        let nativeReadingBefore=NativePlaybackDisplay.read(local,expectedGeneration:token,now:receiptAt,stopped:core.phase == .stopped,rows:score)
        let output=core.tap(timestamp:timestamp,now:receiptAt,repeated:repeated,local:local,deferAnalysis:true)
        let modelAcceptedAt=now
        // Publish actual-event truth synchronously before native scheduling/log work.
        if core.registeredTaps>old {
            eventSerial += 1;lastRawEventTime=timestamp;lastRawRegisteredAt=modelAcceptedAt
            registeredTapHistory.append(.init(id:core.registeredTaps,eventTime:timestamp,registeredAt:modelAcceptedAt,receiptAt:receiptAt,nativeSourceAtRegistration:core.phase == .locatorPending && output.locator == nil ? nil:nativeReadingBefore.source,predictionAtRegistration:predictionBefore))
            if registeredTapHistory.count>256{registeredTapHistory.removeFirst(registeredTapHistory.count-256)}
        }
        if core.registeredTaps>old,core.phase == .beginPending,pendingBeginInputs.count<64 {
            pendingBeginInputs.append(.init(id:core.registeredTaps,timestamp:timestamp,receipt:receiptAt))
        }
        apply(output)
        if core.registeredTaps>old,core.phase == .beginPending {
            // Opening and later true inputs wait for native admission, never invented.
        }else if core.registeredTaps>old,core.phase == .locatorPending {
            if output.locator==nil,pendingChartInputs.count<64{pendingChartInputs.append(.init(id:core.registeredTaps,timestamp:timestamp,receipt:receiptAt))}
        }else if core.registeredTaps>old,let expectedNative=token {
            let expectedRun=core.fence.generation,id=core.registeredTaps,timestamp=timestamp
            let opening=output.begin,locator=output.locator
            DispatchQueue.main.async {[weak self] in
                guard let self,self.core.fence.generation==expectedRun,self.token==expectedNative else{return}
                if opening {_ = self.tapAnalyzer?.begin(id:id,timestamp:timestamp)}
                else if let locator {
                    _ = self.tapAnalyzer?.begin(id:id,timestamp:timestamp,quarter:locator.target.quarter,seedOffset:locator.offset,anchor:.operatorAnchor)
                }else{_ = self.tapAnalyzer?.record(id:id,timestamp:timestamp,now:receiptAt)}
                // Callbacks may coalesce; control evidence drains in registration order.
                while self.core.canAnalyzePendingTaps,let next=self.core.pendingAnalysisID {
                    guard self.core.fence.generation==expectedRun,self.token==expectedNative else{return}
                    self.local=self.renderer.observe()
                    let analyzed=self.core.analyzeRegisteredTap(id:next,renderGeneration:expectedNative,now:self.now,local:self.local)
                    self.apply(analyzed)
                }
                self.trace("TAP_ANALYSIS_UPDATED",["eventID":id,"analysisSequence":self.tapAnalyzer?.snapshot.analysisSequence ?? 0,"revisionCount":self.tapAnalyzer?.snapshot.revisionCount ?? 0,"status":self.tapAnalyzer?.snapshot.scoreStatus.rawValue ?? "NONE","retainedHypotheses":self.tapAnalyzer?.snapshot.hypotheses.count ?? 0,"candidateSetExhaustive":self.tapAnalyzer?.snapshot.candidateSetIsExhaustive ?? false,"controllerAcceptedRefs":self.core.acceptedTaps])
            }
        }
        if core.registeredTaps>old{trace("REGISTERED_SPACE",["tap":core.registeredTaps,"acceptedAssociations":core.acceptedTaps,"tempoOnlyReferences":core.tempoOnlyReferences,"relativePhaseReferences":core.follower?.relativePhaseCount ?? 0,"relativePhaseStatus":core.follower?.relativePhaseStatus ?? "NONE","scoreConfidence":core.follower?.scoreConfidence.rawValue ?? "NONE","scoreUncertaintyReason":core.follower?.scoreUncertaintyReason ?? "","inferredBeats":core.inferredBeats,"uncertainAssociations":core.uncertainTaps,"association":core.message,"followMode":core.followMode,"quarter":core.quarter ?? -29,"eventTime":timestamp,"eventTimeMs":timestamp*1000,"handlerEnteredAt":handlerEnteredAt,"modelAcceptedAt":modelAcceptedAt,"intervalMs":(core.rawInterval ?? 0)*1000,"sourcePhase":core.tapPhase])}
    }
    private func acceptStopObservation(_ observation:MacRenderSnapshot,requestID:UUID,requestTime:Double,stoppedGeneration:UInt64,stopEvent:Double?,attempt:Int) {
        guard stopRequestID==requestID,stopping,pendingStopEpoch==observation.stopRequestEpoch else{return}
        let arrival=now,epoch=observation.stopRequestEpoch,nativeGeneration=observation.generation
        let accepted=observation.stoppedCheckAt>=requestTime && NativeStopReceipt.accepts(observation,epoch:epoch,now:arrival)
        // This bounded local diagnostic also covers the initial mode switch,
        // before a run log exists. It contains no device or performer identity.
        NSLog("LiveTap STOP_RECEIPT attempt=%d epoch=%llu generation=%llu requested=%.6f nativeRequested=%.6f checked=%.6f arrival=%.6f ageMs=%.3f accepted=%d quiet=%d pending=%d prepared=%d playing=%d scheduled=%d native=%d tick=%d",attempt,epoch,nativeGeneration,requestTime,observation.stopRequestedAt,observation.stoppedCheckAt,arrival,(arrival-observation.stoppedCheckAt)*1000,accepted ? 1:0,observation.stopConfirmed ? 1:0,observation.stopPending || observation.nativeObservationPending ? 1:0,observation.prepared ? 1:0,observation.playing ? 1:0,observation.scheduled ? 1:0,observation.anyNativePlaying ? 1:0,observation.anyTickPlaying ? 1:0)
        local=observation
        if accepted {
            stopping=false;stopConfirmationNeedsRetry=false;pendingStopEpoch=nil;postStopUntil=arrival+10;error="Native players confirmed stopped; acoustic silence not measured."
            if !stopLogged,!runTag.isEmpty {
                stopLogged=true
                trace("STOP_LATCHED",["stoppedGeneration":stoppedGeneration,"reason":core.message,"stopEventTimestamp":stopEvent ?? 0,"stopRequestedAt":requestTime,"stopRequestEpoch":epoch,"nativeStopCheckedAt":observation.stoppedCheckAt,"anyNativePlaying":observation.anyNativePlaying,"anyTickPlaying":observation.anyTickPlaying,"nativeElectronicsSource":observation.stoppedElectronicsSource,"nativePrimerSource":observation.stoppedPrimerSource,"nativeChoirSource":observation.stoppedChoirSource,"receiptRefreshCount":attempt])
            }
            return
        }
        if observation.stoppedCheckAt>=requestTime,
           NativeStopReceipt.needsRefresh(observation,epoch:epoch,generation:nativeGeneration,now:arrival,attempt:attempt) {
            error="STOPPING • refreshing native silence observation"
            renderer.refreshStoppedObservation(epoch:epoch,generation:nativeGeneration) {[weak self] refreshed in
                Task{@MainActor in
                    guard let self,self.stopRequestID==requestID,self.stopping,self.pendingStopEpoch==epoch else{return}
                    guard let refreshed,refreshed.generation==nativeGeneration,refreshed.stopRequestEpoch==epoch else {
                        self.stopConfirmationNeedsRetry=true
                        self.error="STOPPING • native silence refresh was superseded. Press STOP again for a fresh check; rearm remains disabled."
                        return
                    }
                    self.acceptStopObservation(refreshed,requestID:requestID,requestTime:requestTime,stoppedGeneration:stoppedGeneration,stopEvent:stopEvent,attempt:1)
                }
            }
            return
        }
        stopConfirmationNeedsRetry=true
        error="STOPPING • fresh native silence could not be confirmed. Press STOP again for a fresh check; rearm remains disabled."
    }
    private func apply(_ output:LocalPracticeOutput, stopCause:LiveTapStopCause = .ordinary) {
        if output.stop {
            networkStop?(stopCause, core.message, now)
            guard !stopping || stopConfirmationNeedsRetry else{return}
            let stopped=token ?? local.generation
            stopping=true;stopConfirmationNeedsRetry=false;token=nil;monitorToken=nil;pendingChartInputs.removeAll();pendingBeginInputs.removeAll()
            if stopRequestedAt==0{stopRequestedAt=now}
            let requestTime=stopRequestedAt,stopEvent=stopEventTimestamp,id=UUID();stopRequestID=id
            error="STOPPING • native silence confirmation pending"
            pendingStopEpoch=renderer.requestStop {[weak self] observation in
                Task{@MainActor in
                    self?.acceptStopObservation(observation,requestID:id,requestTime:requestTime,stoppedGeneration:stopped,stopEvent:stopEvent,attempt:0)
                }
            }
            // Latch cancellation before activity cleanup or bounded diagnostic queue admission.
            if let activity=timingActivity {ProcessInfo.processInfo.endActivity(activity);timingActivity=nil}
            trace("STOP_REQUESTED",["stoppedGeneration":stopped,"requestedAt":requestTime])
            return
        }
        if !output.stop, networkControl?(core, output, now) == false {
            stop("Phone bench admission failed; joint STOP")
            return
        }
        if output.begin {
            error=""
            let expectedRun=core.fence.generation,expectedPrepared=core.preparedGeneration
            renderer.begin(healthDeadline:now+LocalPracticeController.controllerLease,wallDeadline:core.wallDeadline) {[weak self] generation in
                Task{@MainActor in
                    guard let self,!self.stopping,self.core.phase == .beginPending,
                          self.core.fence.generation==expectedRun,self.core.preparedGeneration==expectedPrepared else{return}
                    guard let generation,self.core.confirmNativeBegin(generation:generation)else{self.stop("Native opening admission failed");return}
                    self.token=generation;self.monitorToken=generation;self.local=self.renderer.observe()
                    let pending=self.pendingBeginInputs.sorted{$0.id<$1.id};self.pendingBeginInputs.removeAll()
                    for (index,event) in pending.enumerated() {
                        self.enqueueTick(id:event.id,eventTime:event.timestamp)
                        if index==0{_ = self.tapAnalyzer?.begin(id:event.id,timestamp:event.timestamp)}
                        else{_ = self.tapAnalyzer?.record(id:event.id,timestamp:event.timestamp,now:event.receipt)}
                    }
                }
            }
        }
        if output.registeredTap,monitorToken != nil {
            enqueueTick(id:core.registeredTaps,eventTime:core.lastTap ?? now)
        }
        if let request=output.locator {
            guard let oldToken=token,oldToken==request.oldRenderGeneration else{stop("Locator generation changed before native commit");return}
            pendingChartInputs.removeAll()
            renderer.safety(healthDeadline:now+LocalPracticeController.controllerLease,wallDeadline:core.wallDeadline,tailDeadline:nil,token:oldToken)
            renderer.commitLocator(source:request.target.source,eventTime:request.eventTime,rate:request.rate,token:oldToken) {[weak self] outcome in
                Task{@MainActor in
                    guard let self,!self.stopping,self.token==oldToken,self.core.pendingLocator==request,
                          self.core.fence.generation==request.runGeneration else{return}
                    let commit:LocalLocatorCommit
                    switch outcome {
                    case .committed(let value):commit=value
                    case .rejected(let reason,let observation):
                        self.local=observation
                        guard self.core.rejectNativeLocator(request,reason:reason,now:self.now,local:self.local) else{self.stop("Locator refusal could not verify unchanged healthy playback");return}
                        _ = self.tapAnalyzer?.record(id:request.eventID,timestamp:request.eventTime,now:request.receivedAt)
                        for event in self.pendingChartInputs.sorted(by:{$0.id<$1.id}){_ = self.tapAnalyzer?.record(id:event.id,timestamp:event.timestamp,now:event.receipt)}
                        self.pendingChartInputs.removeAll()
                        self.trace("LOCATOR_REJECTED_BEFORE_MUTATION",["eventID":request.eventID,"measure":request.target.measure,"reason":reason])
                        return
                    case .failed(let reason):self.stop("Explicit locator fault: "+reason);return
                    case .superseded:self.stop("Locator superseded; native STOP confirmation required");return
                    }
                    guard self.core.confirmNativeLocator(commit,request:request,now:self.now) else {
                        self.stop("Explicit locator completion expired or mismatched");return
                    }
                    self.token=commit.generation;self.expectedRunGeneration=commit.generation;self.local=commit.snapshot;self.startLogged=false
                    _ = self.tapAnalyzer?.begin(id:request.eventID,timestamp:request.eventTime,quarter:request.target.quarter,seedOffset:request.offset,anchor:.operatorAnchor)
                    for event in self.pendingChartInputs.sorted(by:{$0.id<$1.id}) {
                        _ = self.tapAnalyzer?.record(id:event.id,timestamp:event.timestamp,now:event.receipt)
                    }
                    self.pendingChartInputs.removeAll()
                    self.trace("EXPLICIT_LOCATOR_COMMITTED",["measure":request.target.measure,"quarter":request.target.quarter,"targetSource":commit.targetSource,"scheduledSource":commit.scheduledSource,"eventTime":commit.eventTime,"commandAt":commit.commandAt,"effective":commit.effective,"eventToScheduledStartMs":self.core.locatorRestartDelay*1000,"oldGeneration":oldToken,"newGeneration":commit.generation,"rate":commit.rate,"tempoAssumption":self.core.locatorTempoAssumption,"scoreConfidence":"OPERATOR ANCHORED"])
                }
            }
        }
        if let tail=output.jointTail,let expected=token,let deadline=core.tailDeadline {
            renderer.scheduleJointTail(tail,deadline:deadline,token:expected)
            trace("JOINT_TAIL_SCHEDULED",["revision":tail.revision,"effective":tail.effective,"source":tail.source,"rate":tail.rate,"deadline":deadline])
        }
        if output.tail {
            guard let expected=token else{stop("Tail lost native generation");return}
            renderer.freezeTail(token:expected) {[weak self] commit in
                Task{@MainActor in
                    guard let self,!self.stopping,self.token==expected,self.core.phase == .tailPending else{return}
                    guard let commit,self.core.confirmNativeTail(commit,now:self.now)else{self.stop("Native tail admission failed or expired");return}
                    self.local=commit.snapshot;self.trace("LOCAL_TAIL_FROZEN",["rate":commit.rate,"deadline":commit.deadline,"source":self.local.source])
                }
            }
        }
        if let start=output.start,let token{renderer.scheduleStart(at:start.effective,rate:start.rate,token:token);trace("LOCAL_START_SCHEDULED",["revision":start.revision,"effective":start.effective,"rate":start.rate,"source":0])}
        if let rate=output.rate,let token{renderer.scheduleRate(rate,token:token);trace("LOCAL_RATE_SCHEDULED",["revision":rate.revision,"effective":rate.effective,"rate":rate.rate,"source":rate.source])}
        if let token{renderer.safety(healthDeadline:now+LocalPracticeController.controllerLease,wallDeadline:core.wallDeadline,tailDeadline:core.tailDeadline,token:token)}
    }
    /// Queue admission is not native playback. Every receipt remains event-correlated.
    private func enqueueTick(id:Int,eventTime:Double) {
        guard let expectedMonitor=monitorToken else{lastTickStatus="Tick waiting for native admission";return}
        let expectedRunTag=runTag,requestedAt=now
        let queued=renderer.registerTapTick(eventID:id,eventTime:eventTime,volume:Float(tickGain),token:expectedMonitor) {[weak self] receipt in
            Task{@MainActor in
                guard let self,self.runTag==expectedRunTag,receipt.eventID==id,receipt.eventTime==eventTime,receipt.token==expectedMonitor else{return}
                if id==self.core.registeredTaps{self.lastTickStatus=receipt.outcome}
                self.trace("ACTUAL_TAP_TICK",["registeredTap":id,"eventTime":eventTime,"monitorToken":expectedMonitor,"queuedAt":receipt.queuedAt,"nativeCommandAt":receipt.commandAt.map{$0 as Any} ?? NSNull(),"nativeReturnedAt":receipt.returnedAt.map{$0 as Any} ?? NSNull(),"eventToNativeCommandMs":receipt.commandAt.map{($0-eventTime)*1000 as Any} ?? NSNull(),"nativeAccepted":receipt.nativeAccepted,"outcome":receipt.outcome])
            }
        }
        lastTickStatus=queued ? "Tick queued • native command not yet confirmed":"Tick queue admission rejected"
        trace("TICK_QUEUE_ADMISSION",["registeredTap":id,"eventTime":eventTime,"requestedAt":requestedAt,"queued":queued,"monitorToken":expectedMonitor])
    }
    private var lastObservationLog=0.0
    private func tick() {
        guard !preparing,!stopping else{return}
        if jointLocalCompleted {
            if now >= (core.tailDeadline ?? now) { jointLocalCompleted=false;stop("Joint natural tail complete") }
            return
        }
        if core.phase == .stopped {
            if now<postStopUntil,now-lastStoppedObservation>=0.250 {
                lastStoppedObservation=now;local=renderer.observe()
                trace("STOPPED_RENDER_OBSERVATION",["nativeCapturedAt":local.stoppedCheckAt,"anyNativePlaying":local.anyNativePlaying,"anyTickPlaying":local.anyTickPlaying,"nativeElectronicsSource":local.stoppedElectronicsSource,"nativePrimerSource":local.stoppedPrimerSource,"nativeChoirSource":local.stoppedChoirSource])
            }
            return
        }
        local=renderer.observe()
        if let token{renderer.safety(healthDeadline:now+LocalPracticeController.controllerLease,wallDeadline:core.wallDeadline,tailDeadline:core.tailDeadline,token:token)}
        apply(core.tick(now:now,local:local,jointTail:phonesEngaged))
        if core.canAnalyzePendingTaps,let expected=token {
            while let id=core.pendingAnalysisID,token==expected,core.canAnalyzePendingTaps {
                apply(core.analyzeRegisteredTap(id:id,renderGeneration:expected,now:now,local:local))
            }
        }
        if !startLogged,core.phase == .running,local.playing,local.generation==expectedRunGeneration,let start=core.startSegment {
            startLogged=true;trace("START_CONFIRMED",["revision":start.revision,"source":local.source,"actual":local.rate,"target":core.plannedRate,"primerActual":local.primerRate,"isPlaying":local.playing,"nativeCapturedAt":local.capturedAt])
        }
        if (core.phase == .running || core.phase == .tail),local.playing,now-lastObservationLog>=0.500 {
            lastObservationLog=now;trace("VALIDATED_LOCAL_RENDER_OBSERVATION",["source":local.source,"actual":local.rate,"target":core.plannedRate,"choirSource":local.choirSource,"choirActual":local.choirRate,"primerSource":local.primerSource,"primerActual":local.primerRate,"nativeCapturedAt":local.capturedAt,"isPlaying":true,"musicalPhase":core.tapPhase,"renderPhase":core.renderPhase,"predictedQuarter":core.predictedQuarter,"followMode":core.followMode,"registeredTaps":core.registeredTaps,"acceptedAssociations":core.acceptedTaps,"tempoOnlyReferences":core.tempoOnlyReferences,"relativePhaseReferences":core.follower?.relativePhaseCount ?? 0,"relativePhaseStatus":core.follower?.relativePhaseStatus ?? "NONE","scoreConfidence":core.follower?.scoreConfidence.rawValue ?? "NONE","scoreUncertaintyReason":core.follower?.scoreUncertaintyReason ?? "","inferredBeats":core.inferredBeats,"nativeTickRegisteredCount":local.tickRegisteredCount,"nativeTickPlayAcceptedCount":local.tickPlayAcceptedCount,"controllerHealthDeadline":local.controllerHealthDeadline,"pendingNativeRates":local.pendingRateCount,"appliedAt":local.appliedAt,"appliedRevision":local.appliedRevision,"nativeProgressCount":local.nativeProgressCount,"nativeProgressAt":local.nativeProgressAt,"nativeProgressing":local.nativeProgressing,"nativeObservationPending":local.nativeObservationPending])
        }
    }
    func stop(_ reason:String="Operator STOP",eventTimestamp:Double?=nil, cause:LiveTapStopCause = .ordinary) {
        inputAdmission.block()
        jointLocalCompleted=false;stopEventTimestamp=eventTimestamp;stopRequestedAt=now
        preparationID=UUID();preparing=false;apply(core.stop(reason), stopCause:cause)
    }
    func arrow(_ direction:Int){apply(core.arrow(direction))}
    func stageLocator(){
        guard !phonesEngaged else { core.cancelLocator(); error="Phone-mode measure jumps require coordinated future seek; disconnect phones for local-only locator."; return }
        let staged=core.stageLocator()
        trace(staged ? "LOCATOR_STAGED":"LOCATOR_STAGE_REJECTED",["measure":core.locator?.staged?.target.measure ?? 0,"status":core.locator?.status ?? "Unavailable"])
        if staged{focusKeys()}
    }
    var runIdentity:String {runTag.isEmpty ? "No local run armed":"Run \(runTag.prefix(12)) • target generation \(expectedRunGeneration) • native generation \(local.generation)"}
    var position:String {
        if stopping{return "STOPPING • awaiting native silence confirmation"}
        if core.phase == .locatorPending,let target=core.pendingLocator?.target{return "REQUESTED measure \(target.measure) • native result pending"}
        if core.phase == .relocating,let target=core.locatorTarget{return "OPERATOR ANCHORED • Measure \(target.measure), quarter 1 • restart pending"}
        if core.phase == .tail{return core.follower?.hasUnverifiedReentry == true ? "TAIL • CONDUCTOR SCORE UNVERIFIED":(core.follower?.operatorAnchored == true ? "TAIL • operator-anchored score complete":"TAIL • score complete")}
        let q=core.active ? floor(core.predictedQuarter):core.selectedQuarter
        if q<0{return core.registeredTaps>0 ? "Predicted count \(max(1,Int(q)+29)) / 32":"Opening • first Space = count 1"}
        if let row=score.first(where:{$0.quarter==q}){return (core.follower?.hasUnverifiedReentry == true ? "UNVERIFIED • predicted ":(core.follower?.operatorAnchored == true ? "OPERATOR ANCHORED • ":""))+"Measure \(row.measure) • quarter \(row.quarterInMeasure) • \(row.meter)"}
        return "Predicted score boundary q\(Int(q))"
    }
    var actualPlayback:NativePlaybackDisplay {
        if stopping{return .init(status:"STOPPING • native result pending",quarter:nil,measure:nil,quarterInMeasure:nil,capturedAt:nil,source:nil)}
        if core.phase == .beginPending{return .init(status:"NATIVE OPENING ADMISSION PENDING",quarter:nil,measure:nil,quarterInMeasure:nil,capturedAt:nil,source:nil)}
        if core.phase == .locatorPending{return .init(status:"LOCATOR TRANSACTION PENDING • no fresh playback claim",quarter:nil,measure:nil,quarterInMeasure:nil,capturedAt:nil,source:nil)}
        return NativePlaybackDisplay.read(local,expectedGeneration:token,now:now,stopped:core.phase == .stopped,rows:score)
    }
    var countIn:String {
        if core.registeredTaps==0{return "32 quarter counts to Here, whether tapped or inferred"}
        return "\(core.registeredTaps) actual Spaces • \(core.acceptedTaps) refs since anchor • \(core.tempoOnlyReferences) tempo refs • \(core.follower?.relativePhaseCount ?? 0) relative-phase"
    }

}
@MainActor final class LocalTapNSView:NSView {
    weak var state:LocalPracticeState?
    override var acceptsFirstResponder:Bool{true}
    override func becomeFirstResponder()->Bool {state?.tapView=self;state?.tapInputFocused=true;return true}
    override func resignFirstResponder()->Bool {state?.tapInputFocused=false;return true}
    static func routesSpace(keyCode:UInt16, modifiers:NSEvent.ModifierFlags, firstResponder:NSResponder?)->Bool {
        keyCode == 49 && modifiers.intersection([.shift,.option,.command,.control]).isEmpty && firstResponder is LocalTapNSView
    }
    override func keyDown(with event:NSEvent) {
        if Self.routesSpace(keyCode:event.keyCode,modifiers:event.modifierFlags,firstResponder:window?.firstResponder),window?.firstResponder === self {state?.tap(event);return}
        if [123,124,125,126].contains(event.keyCode),event.modifierFlags.intersection([.shift,.option,.command,.control]).isEmpty {
            if !event.isARepeat {state?.arrow([123,125].contains(event.keyCode) ? -1:1)}
            return
        }
        super.keyDown(with:event)
    }
    override func keyUp(with event:NSEvent){if event.keyCode != 49{super.keyUp(with:event)}}
}
struct LocalTapBridge:NSViewRepresentable {
    let state:LocalPracticeState
    func makeNSView(context:Context)->LocalTapNSView{let view=LocalTapNSView();view.state=state;state.tapView=view;return view}
    func updateNSView(_ nsView:LocalTapNSView,context:Context){}
}
/// The secondary in-window panel. Playback controls and STOP remain outside its
/// scroll area; switching panels never changes the transport or key ownership.
struct LiveTapPracticeView:View {
    @ObservedObject var state:LocalPracticeState
    let section:LiveTapToolSection
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            switch section {
            case .mix: mix
            case .locate: locator
            case .details: details
            case .phones: EmptyView()
            }
        }.padding(section == .mix ? 0 : 14).frame(maxWidth:.infinity,alignment:.topLeading)
    }
    private var outputSummary:String {
        if state.local.outputBindingsVerified && state.local.prepared { return "Prepared on \(state.local.outputName)." }
        if let output = state.selectedOutput { return "Selected: \(output.label). Prepare to use this output." }
        return "Choose an available stereo output, then prepare."
    }
    private var mix:some View {
        LiveTapMixerPanel(outputs:state.outputDevices.filter(\.usable).map{.init(id:$0.uid,label:$0.label)},
            selectedOutput:Binding(get:{state.selectedOutputUID},set:{state.selectOutput($0)}),
            canChangeOutput:state.canChangeOutput,refreshing:state.outputRefreshing,outputStatus:outputSummary,canPrepare:state.canPrepare,
            canEditMusic:state.canEditMusicMix,
            electronics:Binding(get:{state.electronicsGain},set:{state.setMusicGain("electronics",$0)}),
            choir:Binding(get:{state.choirGain},set:{state.setMusicGain("choir",$0)}),
            primers:Binding(get:{state.primerGain},set:{state.setMusicGain("primers",$0)}),tick:$state.tickGain,
            refresh:{state.refreshOutputs()},restoreOpening:{state.core.restoreOpening()})
    }
    private var locator:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Emergency measure realignment").font(.headline)
            Text("A staged target changes the meaning of the next genuine Space. It interrupts the current audio and restarts all three layers at that measure.").font(.caption).foregroundStyle(.orange)
            TextField("Measure 1–141",text:Binding(get:{state.core.locator?.text ?? ""},set:{state.core.editLocator($0)}))
                .textFieldStyle(.roundedBorder).onSubmit{state.stageLocator()}.disabled(state.phonesEngaged)
            HStack {
                Button("Stage · Return"){state.stageLocator()}.disabled(state.phonesEngaged)
                Button("Cancel target"){state.core.cancelLocator()}
            }
            Text(state.core.locator?.status ?? "Verified score unavailable").font(.subheadline.bold())
                .foregroundStyle(state.core.locator?.staged == nil ? Color.secondary:Color.orange)
            if state.phonesEngaged {
                Text("Unavailable with phones joined. A coordinated future seek is required; disconnect phones before using the local locator.").font(.caption).foregroundStyle(.orange)
            }
            Text("Return only stages. Click Focus Space, then press Space to commit. Running only; tail cancels staging. Backward jumps may exceed the original time limit and be refused.").font(.caption).foregroundStyle(.secondary)
            if state.core.locatorCommits>0 {
                Text(state.core.locatorTempoAssumption + String(format:" · Latest restart %.0f ms after Space; acoustic delay unmeasured",state.core.locatorRestartDelay*1000)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var details:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Status & details").font(.headline)
            Text(state.core.message).font(.subheadline)
            if !state.error.isEmpty {Text(state.error).font(.subheadline).foregroundStyle(.orange)}
            Text(state.hasTapInputFocus ? "Space input focused." : "Space input not focused. Click Focus Space after editing; playback continues inside this window.").font(.caption.bold()).foregroundStyle(.orange)
            if state.backgrounded {Text("Playback continues in the background. Return and focus Space to resume tapping.").font(.caption.bold()).foregroundStyle(.orange)}
            Text(state.outputStatus).font(.caption).foregroundStyle(.secondary)
            Text(state.actualPlayback.status).font(.caption).foregroundStyle(.secondary)
            Text(state.position).font(.subheadline.monospaced())
            Text(state.countIn).font(.caption)
            if state.core.follower?.hasUnverifiedReentry == true {
                Text("Absolute score position is uncertain. Fresh input can recover tempo and fractional beat phase, but later taps do not confirm a measure. Restart together from the opening, or explicitly locate to assert a known measure.").font(.caption.bold()).foregroundStyle(.orange)
            }
            Divider()
            Text("Timing evidence").font(.headline)
            Text(state.runIdentity).font(.caption.monospaced()).textSelection(.enabled)
            Text(state.lastTickStatus).font(.caption).foregroundStyle(.orange)
            detail("Actual key timestamp",state.lastRawEventTime.map{String(format:"%.3f ms",$0*1000)} ?? "—")
            detail("Requested / scheduled rate",String(format:"%.4f / %.4f×",state.core.requestedRate,state.core.plannedRate))
            detail("Native Core / primers / choir",String(format:"%.4f / %.4f / %.4f×",state.local.rate,state.local.primerRate,state.local.choirRate))
            detail("Source / renderer phase",String(format:"%+.1f / %+.1f ms",state.core.tapPhase*1000,state.core.renderPhase*1000))
            Text("Native position is not tap prediction or measured sound at the speakers. Raw tap registration precedes inference. Queued ticks are not proof of sound; stale ticks are dropped.").font(.caption).foregroundStyle(.secondary)
            TapAnalysisChart(state:state)
            Divider()
            Text("Rehearsal limits").font(.headline)
            Text("Live Tap is experimental. Written 102 allows 72–112 BPM; written 72 allows 42–82 BPM. Missing taps use the genuine four-measure average: coast 2 measures, then settle over 4 measures to written tempo.").font(.caption)
            Text("Extreme tempo changes can leave whole-beat or larger source errors. Ordinary taps after uncertainty cannot restore absolute score position. Model/native tests are not full-performance or acoustic acceptance.").font(.caption).foregroundStyle(.orange)
            Text("STOP/Esc, route loss, focus loss, sleep/session change and the 0.75 s controller-health watchdog stop output. The full natural tail is bounded. Output changes require stopped preparation; the selected output serves all three music layers and both click voices.").font(.caption).foregroundStyle(.secondary)
            Text("Built-in speakers and KT USB Audio are offered. USB sound/unplug behavior and acoustic sound/tick latency remain unmeasured. There is no limiter.").font(.caption).foregroundStyle(.secondary)
            if state.diagnosticsIncomplete {Text("Diagnostic evidence incomplete: a record could not be saved. Audio safety remains active.").font(.caption.bold()).foregroundStyle(.red)}
            if state.diagnosticsTruncated {Text("Diagnostic detail limit reached; routine rows dropped. STOP/final native records remain reserved.").font(.caption).foregroundStyle(.orange)}
        }.textSelection(.enabled)
    }
    private func detail(_ title:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:3){Text(title).font(.caption).foregroundStyle(.secondary);Text(value).font(.system(size:12,design:.monospaced)).lineLimit(1).minimumScaleFactor(0.8)}
    }
}

/// A bounded view of immutable physical events and explicitly revisable interpretations.
/// No chart point or historical revision is a renderer command.
struct TapAnalysisChart:View {
    @ObservedObject var state:LocalPracticeState
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Text("REGISTERED TAP TIMELINE • revisable analysis").font(.headline)
            Text(state.tapAnalyzer?.snapshot.scoreStatus.rawValue ?? "NO REFERENCE").foregroundStyle(.orange)
            if let predicted=state.tapAnalyzer?.prediction(at:state.now) {
                Text(String(format:"Current ranked prediction q%.2f • provisional, not native playback",predicted)).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Canvas {context,size in
                let raw=Array(state.registeredTapHistory.suffix(48))
                guard let first=raw.first,let last=raw.last else{return}
                let span=max(4,last.eventTime-first.eventTime),origin=last.eventTime-span
                let chartRows=state.tapAnalyzer?.snapshot.rows ?? []
                let top=CGFloat(17),bottom=size.height-22
                context.draw(Text("Actual Spaces").font(.caption).foregroundColor(.cyan),at:CGPoint(x:60,y:top))
                context.draw(Text("Current estimates").font(.caption).foregroundColor(.orange),at:CGPoint(x:70,y:bottom))
                for event in raw {
                    let x=CGFloat((event.eventTime-origin)/span)*(size.width-160)+150
                    guard x>=150,x<=size.width else{continue}
                    var path=Path();path.move(to:CGPoint(x:x,y:top-7));path.addLine(to:CGPoint(x:x,y:top+9))
                    context.stroke(path,with:.color(.cyan),lineWidth:2)
                    if let row=chartRows.first(where:{$0.id==event.id}) {
                        let revised=row.revision>0
                        let label=row.selectedQuarter.map{String(Int($0))} ?? "?"
                        context.draw(Text((revised ? "↻":"")+label).font(.system(size:10,weight:.medium,design:.monospaced)).foregroundColor(revised ? .pink:.orange),at:CGPoint(x:x,y:bottom))
                    }
                }
            }.frame(height:80)
            HStack {
                Text("Cyan marks are actual immutable event times. Orange/pink labels are current ranked estimates; ↻ means revised.").font(.caption)
                Spacer()
                Text("\(state.tapAnalyzer?.snapshot.revisionCount ?? 0) revisions").font(.caption.monospaced())
            }
            if let snapshot=state.tapAnalyzer?.snapshot {
                if !snapshot.uncertaintyReason.isEmpty{Text(snapshot.uncertaintyReason).font(.caption).foregroundStyle(.orange)}
                Text("\(snapshot.hypotheses.count) retained hypotheses • \(snapshot.candidateSetIsExhaustive ? "within search limits":"bounded search, alternatives may be omitted") • estimates never rewrite rendered source history").font(.caption).foregroundStyle(.secondary)
                if let tempo=snapshot.tempoProposal {
                    Text(String(format:"Analyzed cadence %.2f BPM • %@ • %d supporting intervals",60/tempo.quarterInterval,tempo.coherent ? "coherent estimate":"provisional",tempo.supportingIntervals)).font(.caption)
                }
                ForEach(Array(snapshot.rows.suffix(6)),id:\.id) {row in
                    HStack(alignment:.top) {
                        Text("#\(row.id) • \(row.timestamp,specifier:"%.3f") s").frame(width:150,alignment:.leading).monospacedDigit()
                        Text(row.selectedQuarter.map{"q\(Int($0))"} ?? "unassigned").frame(width:85,alignment:.leading)
                        Text("\(row.disposition.rawValue) • \(row.confidence.rawValue) • revision \(row.revision)")
                    }.font(.caption)
                    Text("Original predicted q: \(row.originalPrediction.map{String(format:"%.2f",$0)} ?? "—") • Candidates: \(row.candidateQuarters.map{String(Int($0))}.joined(separator:", ")) • Roles: \(row.candidateDispositions.map{$0.rawValue}.joined(separator:", ")) • \(row.provenance)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text("Predictive ranking and retrospective revisions help interpret ambiguous tapping. They are not proof of conductor position, do not fabricate taps, and do not seek or rewrite committed audio.").font(.caption).foregroundStyle(.secondary)
        }.padding(14).background(Color.orange.opacity(0.04)).clipShape(RoundedRectangle(cornerRadius:12))
    }
}
