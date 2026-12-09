import Foundation

final class TestClock { var time = 1000.0 }
final class TestCancellation: PhoneExplicitCancellation {
    private let lock = NSLock()
    private var epoch: UInt64 = 1, pending = 0
    var onBegin: (() -> Void)?
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return epoch }
    var hasPendingStop: Bool { lock.lock(); defer { lock.unlock() }; return pending > 0 }
    func beginStop() { lock.lock(); epoch += 1; pending += 1; lock.unlock(); onBegin?() }
    func finishStop() { lock.lock(); pending -= 1; lock.unlock() }
}
final class TestCore: PhoneExplicitCore {
    let clock: TestClock, cancellation: TestCancellation
    var reservation: UInt64 = 0
    var stopped = false, shutdowns = 0, waitsBeforeBoundary = 0
    var generation: UInt64 = 1, sequence: UInt64 = 1
    var source = 0.0, endpointTime: Double?, capturedTime: Double?, endpointGeneration: UInt64?
    var active = false, code = 0, valid = true, boundaryValid = true
    var contention = false, contentionKind = "control-only-contention", completionProof = false
    var controlAge = 0.0, nativeLease = 1180.0, nativeDeadline = 1180.0
    var metadata: [String: Any] = [:]
    var rawAuthoredSource = 100.0, processingRate = 1.1888888889
    var onSnapshot: (() -> Void)?, onPrepare: (() -> Void)?, onSchedule: (() -> Void)?
    var scheduleCalls = 0, rateCalls = 0, rejectRate = false
    init(clock: TestClock, cancellation: TestCancellation) { self.clock = clock; self.cancellation = cancellation }
    func prepare(_ urls: [URL], gains: [NSNumber], master: Double) throws { reservation = cancellation.generation; stopped = false; onPrepare?() }
    func renewLease(_ lease: Double, deadline: Double) { nativeLease = lease; nativeDeadline = deadline }
    func schedule(at: Double, rate: Double) throws { scheduleCalls += 1; onSchedule?() }
    func enqueueRate(_ rate: Double, at: Double) throws { if rejectRate { throw NSError(domain: "SimulatedLateRate", code: 1) }; rateCalls += 1 }
    func authorizeTail() {}
    func snapshot() -> [String: Any] {
        onSnapshot?()
        let end = endpointTime ?? clock.time - 0.010
        var status: [String: Any] = ["valid": valid && !contention, "controlStopped": stopped, "failureCode": code,
            "generation": generation, "controlGeneration": generation,
            "expectedCancellationGeneration": reservation, "cancellationGeneration": cancellation.generation,
            "readRequestedAtSeconds": clock.time - controlAge, "cancellationPendingStops": cancellation.hasPendingStop ? 1 : 0,
            "controlLeaseSeconds": nativeLease, "controlDeadlineSeconds": nativeDeadline,
            "nativeHostTickSeconds": 125.0 / 3 / 1e9, "renderSampleRate": 48000, "configuredIOFrames": 256]
        if contention { status["snapshotKind"] = contentionKind; return status }
        status.merge([
            "presentedBoundaryGeneration": endpointGeneration ?? generation,
            "presentedBoundaryValid": boundaryValid && waitsBeforeBoundary == 0,
            "presentedAtSeconds": end, "presentedBoundaryCaptureSeconds": capturedTime ?? end - 0.006,
            "capturedAtSeconds": clock.time - 0.002, "presentedSourceFrame": source * 48000,
            "presentedBoundarySequence": sequence, "presentedBoundaryActive": active,
            "sourceFrames": rawAuthoredSource * 48000, "commandedRate": processingRate,
            "sourceCapturedAtSeconds": clock.time - 0.001, "sequence": sequence + 100,
            "deviceOutputLatencySeconds": 0.003, "ioBufferDurationSeconds": 256.0 / 48000,
            "decodedPCMBytes": 1234, "mappingUncertaintySeconds": NSNull(),
            "engineKind": "signalsmith-explicit-count-diagnostic", "splitComputation": false,
            "decodedFramesPerTrack": 21_208_534, "blockFrames": 2304, "intervalFrames": 576,
            "inputLatencyFrames": 1152, "outputLatencyFrames": 1152
        ]) { _, new in new }
        if completionProof {
            status.merge(["observedFailureCode": 11, "observedStoppedGeneration": generation,
                "algorithmDrainProven": true, "completionPendingPresentation": true,
                "finalReturnedQuantumFrames": 256, "finalReturnedPreMasterPeak": 0,
                "finalReturnedPresentationEndSeconds": clock.time - 0.02,
                "completionPresentationObservedAtSeconds": clock.time - 0.01,
                "wholePostEOFZeroInputFrames": 5000, "sourceFrames": 21_208_534]) { _, new in new }
        }
        status.merge(metadata) { _, new in new }; return status
    }
    func stop() { stopped = true }
    func shutdown() { shutdowns += 1 }
}
final class Fixture {
    let clock = TestClock(), cancellation = TestCancellation()
    let core: TestCore
    var wrapper: PhoneExplicitRenderer!
    var waits = 0, route: () -> Bool = { true }, waitHook: (() -> Void)?
    init(lights: PhonePerformanceLights? = nil) {
        core = TestCore(clock: clock, cancellation: cancellation)
        wrapper = PhoneExplicitRenderer(cancellation: cancellation, makeCore: { [unowned self] in self.core },
            now: { [unowned self] in self.clock.time }, wait: { [unowned self] duration in
                self.waits += 1; self.clock.time += duration
                if self.core.waitsBeforeBoundary > 0 { self.core.waitsBeforeBoundary -= 1 }
                self.waitHook?()
            }, routeIsSpeaker: { [unowned self] in self.route() }, configureSession: {},
            loadAssets: { _, _ in PhoneExplicitAssets(components: ["electronics", "cantamus"], urls: [], gains: [1, 1], master: 0) }, lights: lights)
    }
    func configure() throws {
        try wrapper.configure(FlockAssignment(identity: FlockPhoneIdentity(deviceID: "synthetic-phone", seatID: "test", slot: 1),
            primerLane: "soprano_l1", primerBank: "normal", electronicsRoute: "stereo",
            contentManifestSHA256: FlockTimelineContract.contentManifestSHA256,
            mix: FlockMixerLevels(master: 0, electronics: 1, primers: 0, cantamus: 1, metronome: 0, reference: 0, strings: 0), lightsEnabled: false))
    }
    func prepare() throws { try configure(); try wrapper.prepare(resources: URL(fileURLWithPath: "/unused"), reservation: wrapper.reservation()) }
    func playing() throws {
        try prepare(); try wrapper.renew(lease: 1030, originalDeadline: 1100)
        try wrapper.schedule(sourceZeroAt: 1000.5, rate: 1)
        core.active = true
    }
}

final class TestLights: PhonePerformanceLights {
    var source: Double?, level = 0.0, blackouts = 0
    let plan = try! PhoneSourceLightPlan(raw: [[0.25, 1], [0.75, 0]])
    func prepare(resources: URL, assignment: FlockAssignment) throws { level = 0 }
    func update(sourceSeconds: Double) throws { source = sourceSeconds; level = plan.level(at: sourceSeconds) }
    func blackout() throws { level = 0; blackouts += 1 }
}
@main struct WrapperTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1; if !value() { fatalError("FAIL: \(message)") }
    }
    static func rejects(_ message: String, _ action: () throws -> Void) {
        do { try action(); fatalError("FAIL: \(message) did not reject") } catch { checks += 1 }
    }
    static func evidence(_ sample: PhoneRenderSample) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: Data(sample.callbackEvidenceJSON!.utf8))) as! [String: Any]
    }
    static func main() throws {
        let plan = try PhoneSourceLightPlan(raw: [[0.25, 1], [0.75, 0], [1.0, 0.5]])
        expect(plan.level(at: 0.249) == 0 && plan.level(at: 0.25) == 1, "light attack follows exact source crossing")
        expect(plan.level(at: 0.749) == 1 && plan.level(at: 0.75) == 0, "light release follows exact source crossing")
        expect(plan.level(at: .nan) == 0 && plan.level(at: FlockTimelineContract.sourceEnd) == 0, "invalid source and EOF stay dark")
        rejects("unordered light cues") { _ = try PhoneSourceLightPlan(raw: [[1,1],[0,0]]) }
        rejects("duplicate light cues") { _ = try PhoneSourceLightPlan(raw: [[1,1],[1,0]]) }
        rejects("invalid light level") { _ = try PhoneSourceLightPlan(raw: [[1,2]]) }
        do {
            let lights = TestLights(), f = Fixture(lights: nil)
            _ = f // Existing no-light wrapper remains supported.
            let g = Fixture(lights: lights)
            try g.playing()
            g.clock.time = 1001; g.core.source = 0.49; g.core.sequence += 1
            g.wrapper.poll()
            expect(lights.level == 1 && lights.source == 0.49, "torch uses actual presented audio endpoint")
            g.clock.time = 1001.5; g.core.source = 0.99; g.core.sequence += 1
            g.wrapper.poll()
            expect(lights.level == 0, "torch advances to release from audio progress")
            g.core.endpointTime = 1000
            g.wrapper.poll()
            let stale = g.wrapper.sample()
            expect(!stale.stopped && !stale.timingAdmissible && stale.sourceSeconds.isEmpty, "stale observation does not stop audio or claim fresh timing")
            g.core.endpointTime = nil; g.core.sequence += 1
            expect(!g.wrapper.sample().stopped, "fresh observations recover without replaying audio")
            g.wrapper.stop("Local Stop")
            expect(g.wrapper.sample().stopped && lights.level == 0, "explicit Stop still silences audio and torch")
        }
        do {
            let f = Fixture(); f.core.metadata["configuredIOFrames"] = 480
            f.core.metadata["ioBufferDurationSeconds"] = 0.010
            try f.prepare(); let value=f.wrapper.sample()
            expect(value.timingAdmissible && value.programCoordinateEvidence?.outputQuantumFrames == 480, "480-frame endpoint uses measured hardware quantum")
            f.core.code=11;f.core.stopped=true;f.core.completionProof=true
            f.core.metadata["finalReturnedQuantumFrames"]=480
            expect(f.wrapper.sample().reason == "Completed assigned finite tail", "480-frame terminal zero quantum qualifies")
        }
        do {
            let f=Fixture();f.core.metadata["configuredIOFrames"]=480
            try f.prepare();expect(!f.wrapper.sample().timingAdmissible, "session and configured quantum mismatch cannot qualify READY")
        }
        do {
            let f=Fixture();f.core.metadata["configuredIOFrames"]=512;f.core.metadata["ioBufferDurationSeconds"]=512.0/48000
            try f.prepare();expect(!f.wrapper.sample().timingAdmissible, "unsupported quantum cannot qualify READY")
        }
        do {
            let f=Fixture();f.core.metadata["configuredIOFrames"]=480;f.core.metadata["ioBufferDurationSeconds"]=0.010
            try f.prepare();f.core.code=11;f.core.stopped=true;f.core.completionProof=true
            expect(f.wrapper.sample().reason != "Completed assigned finite tail", "wrong terminal quantum cannot qualify")
        }

        do {
            let f = Fixture(); f.core.waitsBeforeBoundary = 3; try f.prepare()
            expect(f.waits == 3, "preparation waits for actual past native boundary")
            let s = f.wrapper.sample()
            expect(!s.stopped && s.sourceSeconds == [0, 0], "prepared silent endpoint is reported")
            expect(s.rates.isEmpty && s.deviceClockSeconds.isEmpty, "no invented played-rate or device-clock readback")
            expect(s.timingAdmissible && s.readyNativeUncertainty(at: f.clock.time)! < 0.000271, "pinned program/native-clock evidence qualifies only its bounded domain")
            expect(s.programCoordinateEvidence?.contract == PhoneProgramCoordinateEvidence.version, "typed program coordinate evidence is explicit")
        }
        do {
            let f = Fixture(); f.core.waitsBeforeBoundary = 10000
            rejects("bounded initial wait") { try f.prepare() }
            expect(f.clock.time <= 1001.003 && f.waits <= 501 && f.core.shutdowns == 1, "timeout is finite and shuts native output down")
        }
        do {
            let f = Fixture(); f.core.waitsBeforeBoundary = 10
            f.waitHook = { [unowned f] in f.wrapper.stop("Cancelled during preparation") }
            rejects("cancel during initial native wait") { try f.prepare() }
            expect(f.waits == 1 && f.core.shutdowns == 1 && f.wrapper.sample().stopped, "wait cancellation prevents publication")
        }
        do {
            let f = Fixture(); try f.configure(); let old = f.wrapper.reservation(); f.wrapper.stop("STOP")
            rejects("old reservation cannot arm") { try f.wrapper.prepare(resources: URL(fileURLWithPath: "/unused"), reservation: old) }
        }
        do {
            let f = Fixture(); f.route = { [unowned f] in f.wrapper.stop("Route callback STOP"); return true }
            rejects("synchronous STOP in prepare route getter") { try f.prepare() }
            expect(f.core.shutdowns == 1 && f.wrapper.sample().stopped, "preparation checks STOP after route query")
        }
        do {
            let f = Fixture(); f.route = { [unowned f] in f.clock.time += 0.060; return true }
            rejects("route delay cannot make old endpoint ready") { try f.prepare() }
            expect(f.core.shutdowns == 1, "post-route stale prepare closed")
        }
        do {
            let f = Fixture(); try f.playing()
            try f.wrapper.enqueue(rate: FlockTimelineContract.minimumRate, at: 1002)
            f.clock.time = 1002.01; f.core.endpointTime = 1001.99; f.core.source = 1.49
            f.core.processingRate = FlockTimelineContract.minimumRate; f.core.rawAuthoredSource = 400
            let a = f.wrapper.sample()
            expect(!a.stopped && abs(a.sourceSeconds[0] - 1.49) < 1e-10, "past source ignores far-ahead authored cursor")
            expect(a.phoneMonotonicSeconds == 1001.99 && a.sourceObservationTimesSeconds[0] == 1001.99, "position retains output endpoint timestamp")
            expect(a.rates.isEmpty, "future processing rate is never played rate")
            f.clock.time = 1002.04; f.core.endpointTime = 1002.02
            f.core.source = 1.5 + 0.02 * FlockTimelineContract.minimumRate; f.core.sequence += 1
            expect(!f.wrapper.sample().stopped, "retained accepted history evaluates endpoint after rate boundary")
        }
        do {
            let f = Fixture(); try f.playing(); f.clock.time = 1001; f.core.source = 0.49
            let a = f.wrapper.sample(), b = f.wrapper.sample()
            expect(a.observationSequence == b.observationSequence, "duplicate endpoint is not relabeled fresh")
            expect((evidence(b)["wrapperUniquePresentedEndpoints"] as? NSNumber)?.intValue == 1, "duplicate samples count once")
            expect(a.phoneMonotonicSeconds == b.phoneMonotonicSeconds, "duplicate endpoint retains its time")
        }
        do {
            let f = Fixture(); try f.playing(); f.clock.time = 1001; f.core.source = 0.49 + 0.149
            expect(!f.wrapper.sample().stopped, "149ms phase difference stays within existing bound")
            f.core.source = 0.49 + 0.151; f.core.sequence += 1
            let s = f.wrapper.sample()
            expect(!s.stopped && !s.sourceSeconds.isEmpty, "temporary phase difference preserves playing audio")
        }
        do {
            let f = Fixture(); try f.playing()
            f.core.rejectRate = true
            rejects("late update is rejected") { try f.wrapper.enqueue(rate: 0.9, at: 1001) }
            expect(!f.wrapper.sample().stopped, "rejected rate update preserves playing audio")
            f.core.rejectRate = false
            try f.wrapper.enqueue(rate: 0.9, at: 1001.2)
            expect(f.core.rateCalls == 1 && !f.wrapper.sample().stopped, "next usable rate reference recovers without restart")
        }
        for failure in [4, 9, 14] {
            let f = Fixture(); try f.prepare(); f.core.code = failure
            let s = f.wrapper.sample()
            expect(s.stopped && s.sourceSeconds.isEmpty, "native failure \(failure) invalidates without timer")
        }
        do {
            let f = Fixture(); try f.prepare(); f.core.code = 11; f.core.stopped = true; f.core.completionProof = true
            let s = f.wrapper.sample()
            expect(s.stopped && s.reason == "Completed assigned finite tail", "exact receiver completion contract")
            expect(s.sourceSeconds.isEmpty, "completion is not a live source observation")
        }
        do {
            let f = Fixture(); try f.prepare(); f.core.code = 11; f.core.stopped = true
            expect(f.wrapper.sample().reason != "Completed assigned finite tail", "code11 alone is not completed output proof")
        }
        do {
            let f = Fixture(); try f.prepare(); var reads = 0
            f.core.onSnapshot = { [unowned f] in reads += 1; if reads == 5 { f.core.code = 9 } }
            let result = f.wrapper.sample()
            expect(reads >= 5 && result.stopped && result.sourceSeconds.isEmpty && !result.timingAdmissible,
                "fresh final controls catch native failure after serialization")
        }
        do {
            let f = Fixture(); try f.prepare(); var reads = 0
            f.core.onSnapshot = { [unowned f] in reads += 1; if reads == 5 { f.core.contention = true } }
            let result = f.wrapper.sample()
            expect(!result.stopped && result.timingAdmissible, "fresh control-only final read preserves original valid endpoint")
        }
        do {
            let f = Fixture(); try f.prepare(); let first = f.wrapper.sample()
            f.core.contention = true; f.clock.time += 0.020
            let cached = f.wrapper.sample()
            expect(!cached.stopped && cached.timingAdmissible, "recognized copy contention can reuse a fresh authorized endpoint")
            expect(cached.phoneMonotonicSeconds == first.phoneMonotonicSeconds && cached.sourceSeconds == first.sourceSeconds && cached.observationSequence == first.observationSequence, "cache never refreshes source/time/sequence")
            expect((evidence(cached)["wrapperUsedCachedEndpoint"] as? Bool) == true, "cached evidence identified")
            expect((evidence(cached)["wrapperUniquePresentedEndpoints"] as? NSNumber)?.intValue == 1, "contention does not invent observations")
            f.clock.time = 1000.041
            expect(f.wrapper.sample().stopped, "repeated contention expires at original50ms age")
        }
        for kind in ["failure", "generation", "pending", "old-controls", "unobserved", "route-delay"] {
            let f = Fixture(); try f.prepare(); _ = f.wrapper.sample(); f.core.contention = true
            if kind == "failure" { f.core.code = 9 }
            if kind == "generation" { f.core.generation = 2 }
            if kind == "pending" { f.cancellation.beginStop() }
            if kind == "old-controls" { f.core.controlAge = 0.011 }
            if kind == "unobserved" { f.core.contentionKind = "control-only-not-yet-observed" }
            if kind == "route-delay" { f.route = { [unowned f] in f.clock.time += 0.060; return true } }
            let sample = f.wrapper.sample()
            expect(sample.stopped && sample.sourceSeconds.isEmpty && !sample.timingAdmissible, "contention cache rejects \(kind)")
            if kind == "pending" { f.cancellation.finishStop() }
        }
        for (key, bad): (String, Any) in [("blockFrames",4096),("outputLatencyFrames",2048),("renderSampleRate",44100),
            ("nativeHostTickSeconds",0.0),("decodedFramesPerTrack",1000),("splitComputation",true),("ioBufferDurationSeconds",1024.0/48000)] {
            let f = Fixture(); try f.prepare(); f.core.metadata[key] = bad
            let sample = f.wrapper.sample()
            expect(!sample.timingAdmissible && sample.readyNativeUncertainty(at: f.clock.time) == nil, "READY rejects unqualified \(key)")
        }
        do {
            let f = Fixture(); try f.prepare()
            let changed = FlockMixerLevels(master: 0.2, electronics: 1, primers: 0, cantamus: 1, metronome: 0, reference: 0, strings: 0)
            try f.wrapper.setMix(changed)
            expect(f.wrapper.sample().stopped, "mix change stops and requires preparation")
            try f.wrapper.prepare(resources: URL(fileURLWithPath: "/unused"), reservation: f.wrapper.reservation())
            expect(!f.wrapper.sample().stopped, "changed assigned mix can prepare under fresh reservation")
        }
        for kind in ["future", "stale", "generation", "invalid", "native-stop", "nan", "regression", "duplicate-mutation"] {
            let f = Fixture(); try f.prepare()
            if kind == "future" { f.core.endpointTime = f.clock.time + 0.001 }
            if kind == "stale" { f.core.endpointTime = f.clock.time - 0.051 }
            if kind == "generation" { f.core.endpointGeneration = 2 }
            if kind == "invalid" { f.core.valid = false }
            if kind == "native-stop" { f.core.stopped = true }
            if kind == "nan" { f.core.source = .nan }
            if kind == "regression" { f.core.sequence = 2; _ = f.wrapper.sample(); f.core.sequence = 1 }
            if kind == "duplicate-mutation" { _ = f.wrapper.sample(); f.core.source = 0.001 }
            let s = f.wrapper.sample()
            expect(s.stopped && s.sourceSeconds.isEmpty, "\(kind) endpoint refused")
        }
        do {
            let f = Fixture(); try f.prepare()
            f.route = { [unowned f] in f.clock.time = 1200; return true }
            let s = f.wrapper.sample()
            expect(s.stopped && s.sourceSeconds.isEmpty, "post-route lease/time check survives slow getter")
        }
        do {
            let f = Fixture(); try f.prepare(); f.core.generation = 2
            rejects("native generation changed before schedule") { try f.wrapper.schedule(sourceZeroAt: 1001, rate: 1) }
            expect(f.core.scheduleCalls == 0, "generation mismatch prevents native mutation")
        }
        do {
            let f = Fixture(); try f.prepare()
            f.core.onSchedule = { [unowned f] in f.wrapper.stop("Synchronous start cancellation") }
            rejects("STOP during native schedule") { try f.wrapper.schedule(sourceZeroAt: 1001, rate: 1) }
            expect(f.wrapper.sample().scheduledPhoneSeconds == nil, "cancelled start never commits Swift schedule")
        }
        do {
            let f = Fixture(); try f.prepare(); f.core.code = 11
            f.core.onSnapshot = { [unowned f] in f.cancellation.beginStop(); f.cancellation.finishStop(); f.core.onSnapshot = nil }
            let s = f.wrapper.sample()
            expect(s.stopped && s.reason != "Completed assigned finite tail", "concurrent cancellation wins over completion")
        }
        do {
            let f = Fixture(); try f.prepare()
            let routeEntered = DispatchSemaphore(value: 0), routeRelease = DispatchSemaphore(value: 0)
            let stopIntent = DispatchSemaphore(value: 0), readDone = DispatchSemaphore(value: 0), stopDone = DispatchSemaphore(value: 0)
            f.route = { routeEntered.signal(); _ = routeRelease.wait(timeout: .now() + 2); return true }
            DispatchQueue.global().async { _ = f.wrapper.sample(); readDone.signal() }
            expect(routeEntered.wait(timeout: .now() + 2) == .success, "sample holds wrapper lock inside route read")
            f.cancellation.onBegin = { stopIntent.signal() }
            DispatchQueue.global().async { f.wrapper.stop("External STOP"); stopDone.signal() }
            expect(stopIntent.wait(timeout: .now() + 2) == .success && f.cancellation.hasPendingStop, "STOP intent published before contended wrapper lock")
            routeRelease.signal()
            expect(readDone.wait(timeout: .now() + 2) == .success && stopDone.wait(timeout: .now() + 2) == .success, "contended STOP and read finish")
            expect(f.wrapper.sample().stopped, "contended read cannot revive stopped wrapper")
        }
        var legacy = PhoneRenderSample(phoneMonotonicSeconds: 1, sourceSeconds: [0], deviceClockSeconds: [], rates: [], nativePlaying: [false],
            outputLatencySeconds: 0, ioBufferDurationSeconds: 0, scheduledPhoneSeconds: nil, stopped: false, reason: "Legacy fixture",
            lastObservationBracketSeconds: [0.002], sourceObservationTimesSeconds: [1])
        expect(legacy.readyNativeUncertainty(at: 1.01) == 0.001, "legacy measured getter branch unchanged")
        expect(legacy.readyNativeUncertainty(at: 1.051) == nil, "legacy freshness remains50ms")
        legacy.timingAdmissible = false
        expect(legacy.readyNativeUncertainty(at: 1.01) == nil, "legacy false admission remains false")
        do {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let outputLock = NSLock()
            var values: [Double] = []
            let commands = PhoneLightCommandQueue { level in
                if level == 1 { entered.signal(); _ = release.wait(timeout: .now() + 2) }
                outputLock.lock(); values.append(level); outputLock.unlock()
            }
            try commands.request(1)
            expect(entered.wait(timeout: .now() + 1) == .success, "hardware call starts on independent queue")
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<1000 { try commands.request(0.5) }
            expect(ProcessInfo.processInfo.systemUptime - start < 0.050, "slow torch cannot block 1000 native observations")
            let stopped = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { try? commands.blackout(); stopped.signal() }
            // The in-flight call may finish, but STOP must fence queued flashes
            // and return only after the final hardware blackout.
            Thread.sleep(forTimeInterval: 0.020)
            release.signal()
            expect(stopped.wait(timeout: .now() + 1) == .success, "STOP completes after in-flight hardware")
            outputLock.lock(); let result = values; outputLock.unlock()
            expect(result == [1, 0], "pending flashes cancelled and final state dark")
        }
        print("PASS \(checks) explicit-wrapper checks; mocked native peer/clock only; no device validation")
    }
}
