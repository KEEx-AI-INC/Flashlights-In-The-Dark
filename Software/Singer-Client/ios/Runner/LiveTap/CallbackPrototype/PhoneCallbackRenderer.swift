import Foundation
import AVFoundation
import CryptoKit

/// Diagnostic proof only. Production PhoneReceiverEngine keeps PhoneNativeRenderer.
/// Consumption counters are deliberately ineligible for READY until the complete
/// source/output/latency contract has been verified on hardware.
final class PhoneCallbackRenderer: PhoneRendering {
    private let lock = NSRecursiveLock()
    private let cancellation = LTCallbackCancellation()
    private var preparedCancellation: UInt64 = 0
    private var core: LTCallbackEngine?
    private var assignment: FlockAssignment?
    private var components: [String] = []
    private var generation: UInt64 = 0
    private var stopped = true
    private var reason = "Callback prototype not prepared"
    private var scheduled: Double?
    private var lease = 0.0, deadline = 0.0
    private var sourceAnchor = 0.0, anchorTime = 0.0, anchorRate = 1.0
    private var pending: [(Double, Double)] = []
    private var maximumActiveSourceAge = 0.0, maximumActiveOutputAge = 0.0, maximumConsumedTrajectoryDifference = 0.0
    private var activeObservationCount: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "phone.callback.prototype.controls", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []
    private static var now: Double { ProcessInfo.processInfo.systemUptime }
    init() {
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.stop("Audio session changed") })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver); timer?.cancel(); core?.shutdown() }
    func configure(_ assignment: FlockAssignment) throws {
        try assignment.validate()
        lock.lock(); defer { lock.unlock() }
        stop("New callback assignment requires preparation")
        self.assignment = assignment
    }
    func reservation() -> UInt64 { cancellation.generation }
    func authorizeTail() { lock.lock(); defer { lock.unlock() }; core?.authorizeTail() }
    func stop(_ why: String) {
        cancellation.beginStop() // Visible to audio callback before any output lock.
        lock.lock(); defer { lock.unlock(); cancellation.finishStop() }
        core?.stop() // Atomic gate; callback never needs this Swift lock.
        generation += 1; stopped = true; reason = why; pending = []
        timer?.cancel(); timer = nil
    }
    private var routeValid: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.count == 1 && outputs.first?.portType == .builtInSpeaker
    }
    func prepare(resources: URL, reservation: UInt64) throws {
        lock.lock()
        guard reservation == cancellation.generation, !cancellation.hasPendingStop else { lock.unlock(); throw failure("Callback preparation cancelled") }
        // Internal preparation cleanup must not capture a newer STOP epoch and
        // turn an already-cancelled queued ARM into a valid new reservation.
        core?.stop(); timer?.cancel(); timer = nil; stopped = true; pending = []
        generation += 1; reason = "Preparing callback prototype silently"
        let ticket = generation
        let selectedAssignment = assignment
        core?.shutdown(); core = nil
        lock.unlock()
        guard let assignment = selectedAssignment, !assignment.lightsEnabled else { throw failure("Prototype requires assigned content with lights off") }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        let manifestBytes = try Data(contentsOf: resources.appendingPathComponent("assets/live_tap_manifest.json"))
        guard hash(manifestBytes) == assignment.contentManifestSHA256,
              let manifest = try JSONSerialization.jsonObject(with: manifestBytes) as? [String: Any],
              let electronics = manifest["electronics"] as? [String: [String: Any]],
              let primers = manifest["primers"] as? [String: [String: [String: Any]]],
              let stems = manifest["stems"] as? [String: [String: Any]] else { throw failure("Prototype manifest verification failed") }
        var assets: [(String, [String: Any], Double)] = []
        if assignment.electronicsRoute != "off", let resource = electronics[assignment.electronicsRoute] { assets.append(("electronics", resource, assignment.mix.electronics)) }
        if let resource = primers[assignment.primerLane]?[assignment.primerBank] { assets.append(("primers", resource, assignment.mix.primers)) }
        for (name, key, gain) in [("cantamus", assignment.primerLane, assignment.mix.cantamus), ("metronome", "metronome", assignment.mix.metronome), ("reference", "reference", assignment.mix.reference)] {
            if let resource = stems[key] { assets.append((name, resource, gain)) }
        }
        assets = assets.filter { $0.2 > 0 }
        if assets.isEmpty {
            guard let clock = stems["metronome"] else { throw failure("Prototype clock resource missing") }
            assets = [("clock", clock, 0)]
        }
        var urls: [URL] = [], gains: [NSNumber] = []
        for (_, asset, gain) in assets {
            guard let file = asset["file"] as? String, let digest = asset["sha256"] as? String,
                  !file.hasPrefix("/"), !file.split(separator: "/").contains(".."),
                  (asset["sourceOriginSeconds"] as? Double) == 0 else { throw failure("Invalid original prototype resource") }
            let url = resources.appendingPathComponent(file)
            guard hash(try Data(contentsOf: url, options: .mappedIfSafe)) == digest else { throw failure("Original resource hash mismatch") }
            urls.append(url); gains.append(NSNumber(value: gain))
        }
        guard reservation == cancellation.generation, !cancellation.hasPendingStop else { throw failure("Callback preparation cancelled before native setup") }
        let prepared = LTCallbackEngine(cancellation: cancellation)
        do { try prepared.prepare(urls, gains: gains, master: assignment.mix.master) }
        catch { prepared.shutdown(); throw error }
        lock.lock(); defer { lock.unlock() }
        let route = routeValid // This native call may synchronously publish STOP.
        guard ticket == generation, reservation == cancellation.generation, !cancellation.hasPendingStop, route else { prepared.shutdown(); throw failure("Callback preparation cancelled or route changed") }
        core = prepared; components = assets.map { $0.0 }
        preparedCancellation = reservation
        lease = Self.now + 180; deadline = lease; scheduled = nil
        prepared.renewLease(lease, deadline: deadline)
        stopped = false; reason = "Callback prototype armed silently"
        maximumActiveSourceAge = 0; maximumActiveOutputAge = 0; maximumConsumedTrajectoryDifference = 0; activeObservationCount = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }; self.timer = timer; timer.resume()
    }
    func renew(lease: Double, originalDeadline: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard lease.isFinite, originalDeadline.isFinite, lease > Self.now, lease <= originalDeadline,
              scheduled == nil || originalDeadline == deadline else { throw failure("Invalid callback lease") }
        self.lease = lease; deadline = originalDeadline; core?.renewLease(lease, deadline: deadline)
    }
    func schedule(sourceZeroAt: Double, rate: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard scheduled == nil, sourceZeroAt > Self.now + 0.100, sourceZeroAt < lease,
              (FlockTimelineContract.minimumRate...FlockTimelineContract.maximumRate).contains(rate), let core else { throw failure("Invalid callback schedule") }
        try core.schedule(at: sourceZeroAt, rate: rate)
        scheduled = sourceZeroAt; sourceAnchor = 0; anchorTime = sourceZeroAt; anchorRate = rate
    }
    func enqueue(rate: Double, at: Double) throws {
        lock.lock(); defer { lock.unlock() }
        try requireLive()
        guard scheduled != nil, at.isFinite, at - Self.now >= FlockWireContract.minimumSchedulingLeadSeconds + 0.010,
              (FlockTimelineContract.minimumRate...FlockTimelineContract.maximumRate).contains(rate), pending.count < 16, let core else { throw failure("Invalid callback rate command") }
        try core.enqueueRate(rate, at: at)
        pending.append((at, rate)); pending.sort { $0.0 < $1.0 }
    }
    private func requireLive() throws {
        guard !stopped else { throw failure(reason) }
        let route = routeValid
        guard !stopped, preparedCancellation == cancellation.generation, !cancellation.hasPendingStop,
              Self.now < lease, Self.now < deadline, route else { stop("Callback lease/deadline/route lost"); throw failure(reason) }
    }
    private func tick() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        do { try requireLive() } catch { return }
        guard let raw = core?.snapshot() as? [String: Any], raw["valid"] as? Bool == true else { return }
        let code = (raw["failureCode"] as? NSNumber)?.intValue ?? 0
        if code != 0 { stop(code == 11 ? "Completed callback finite tail" : "Callback render failure code \(code)"); return }
        let now = Self.now
        if raw["completionPendingPresentation"] as? Bool == true {
            let outputCaptured = (raw["capturedAtSeconds"] as? NSNumber)?.doubleValue ?? 0
            guard now - outputCaptured <= 0.050 else { stop("Callback final output observation freshness exceeded 50ms"); return }
            reason = "Callback tail rendered; awaiting final presentation"
            return // Actual source EOF is terminal; final output still has a bounded pending presentation.
        }
        while let next = pending.first, now >= next.0 {
            sourceAnchor += (next.0 - anchorTime) * anchorRate; anchorTime = next.0; anchorRate = next.1; pending.removeFirst()
        }
        guard let start = scheduled, now >= start else { return }
        let captured = (raw["sourceCapturedAtSeconds"] as? NSNumber)?.doubleValue ?? 0
        let outputCaptured = (raw["capturedAtSeconds"] as? NSNumber)?.doubleValue ?? 0
        maximumActiveSourceAge = max(maximumActiveSourceAge, now - captured)
        maximumActiveOutputAge = max(maximumActiveOutputAge, now - outputCaptured)
        activeObservationCount += 1
        guard now - captured <= 0.050, now - outputCaptured <= 0.050 else { stop("Callback source/output observation freshness exceeded 50ms"); return }
        let frames = (raw["sourceFrames"] as? NSNumber)?.doubleValue ?? 0
        let expected = min(FlockTimelineContract.sourceEnd, sourceAnchor + max(0, captured - anchorTime) * anchorRate)
        maximumConsumedTrajectoryDifference = max(maximumConsumedTrajectoryDifference, abs(frames / 48000 - expected))
        guard abs(frames / 48000 - expected) <= 0.150 else { stop("Callback consumed source differs from trajectory by over 150ms"); return }
    }
    func sample() -> PhoneRenderSample {
        lock.lock(); defer { lock.unlock() }
        let requested = Self.now
        var raw = core?.snapshot() as? [String: Any] ?? [:]
        raw["wrapperActiveObservationCount"] = activeObservationCount
        raw["wrapperMaximumActiveSourceAgeSeconds"] = activeObservationCount > 0 ? maximumActiveSourceAge as Any : NSNull()
        raw["wrapperMaximumActiveOutputAgeSeconds"] = activeObservationCount > 0 ? maximumActiveOutputAge as Any : NSNull()
        raw["wrapperMaximumConsumedTrajectoryDifferenceSeconds"] = activeObservationCount > 0 ? maximumConsumedTrajectoryDifference as Any : NSNull()
        raw["wrapperMetricScope"] = "every active 5ms control tick; source consumption versus planned trajectory, not output source timing"
        let valid = raw["valid"] as? Bool == true
        func number(_ key: String) -> Double { (raw[key] as? NSNumber)?.doubleValue ?? 0 }
        let capture = number("sourceCapturedAtSeconds"), frames = number("sourceFrames")
        let realObservation = valid && capture > 0
        let count = realObservation ? components.count : 0
        let evidence = (try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
        return PhoneRenderSample(phoneMonotonicSeconds: capture, sourceSeconds: Array(repeating: frames / 48000, count: count),
            deviceClockSeconds: [], rates: [], nativePlaying: Array(repeating: raw["renderingSource"] as? Bool == true, count: count),
            outputLatencySeconds: number("deviceOutputLatencySeconds"), ioBufferDurationSeconds: number("ioBufferDurationSeconds"),
            scheduledPhoneSeconds: scheduled, stopped: stopped, reason: reason,
            maximumObservationBracketSeconds: number("maximumSourceBracketSeconds"),
            lastObservationBracketSeconds: Array(repeating: number("sourceBracketSeconds"), count: count),
            diagnosticReadDurationSeconds: Self.now - requested,
            sourceObservationAgeSeconds: Array(repeating: realObservation ? max(0, requested - capture) : nil, count: count),
            sourceObservationTimesSeconds: Array(repeating: realObservation ? capture : nil, count: count),
            observationSequence: UInt64(number("sequence")), observationGeneration: UInt64(number("generation")),
            readRequestedAtSeconds: requested, sampleKind: "callback-source-consumption-prototype",
            maximumTickDurationSeconds: number("maximumRenderDurationSeconds"), preparedComponents: components,
            resourceStorage: "original-hash-verified-decoded-PCM", preparedResourceBytes: Int(number("decodedPCMBytes")),
            timingAdmissible: false, callbackEvidenceJSON: evidence)
    }
    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func failure(_ text: String) -> NSError { NSError(domain: "PhoneCallbackPrototype", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
}
