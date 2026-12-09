import Flutter
import UIKit
import XCTest
import Darwin
import CryptoKit
import AVFoundation
@testable import Runner

// Host-only memory evidence: no memory query is added to the production audio
// watchdog. Samples are taken at preparation boundaries and retained log points.
private final class NativeHostMemoryEvidence {
  static let shared = NativeHostMemoryEvidence()
  private let lock = NSLock()
  private var baseline: UInt64?
  private var peak: UInt64 = 0
  private var pressureEvents = 0
  private var warningEvents = 0
  private var pressure: DispatchSourceMemoryPressure?
  private var warning: NSObjectProtocol?
  private init() {
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self] in
      guard let self else { return }; self.lock.lock(); self.pressureEvents += 1; self.lock.unlock()
    }
    source.resume(); pressure = source
    warning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self else { return }; self.lock.lock(); self.warningEvents += 1; self.lock.unlock()
    }
  }
  private func footprint() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : nil
  }
  func reset() {
    lock.lock(); defer { lock.unlock() }
    baseline = footprint(); peak = baseline ?? 0; pressureEvents = 0; warningEvents = 0
  }
  func snapshot() -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    let current = footprint(); peak = max(peak, current ?? 0)
    return ["measurement": "task_vm_info.phys_footprint; sampled peak, not continuous maximum",
            "capturedAtSeconds": ProcessInfo.processInfo.systemUptime,
            "baselineBytes": baseline.map { $0 as Any } ?? NSNull(), "currentBytes": current.map { $0 as Any } ?? NSNull(),
            "baselineAndCurrentMeasurementValid": baseline != nil && current != nil,
            "sampledPeakBytes": peak, "memoryPressureWarningOrCriticalEvents": pressureEvents,
            "applicationMemoryWarningEvents": warningEvents]
  }
}

class RunnerTests: XCTestCase {

  @MainActor
  func testSceneOwnsFlutterWindowAndRegistersPlugins() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let delegate = try XCTUnwrap(scene.delegate as? SceneDelegate)
    let controller = try XCTUnwrap(delegate.window?.rootViewController as? FlutterViewController)
    XCTAssertNil((UIApplication.shared.delegate as? AppDelegate)?.window)
    for plugin in ["AudioSessionPlugin", "FPPPackageInfoPlusPlugin",
                   "ScreenBrightnessIosPlugin", "SharedPreferencesPlugin",
                   "TorchLightPlugin", "WakelockPlusPlugin"] {
      XCTAssertTrue(controller.hasPlugin(plugin), "Missing scene engine plugin: \(plugin)")
    }
  }

  @MainActor
  func testSceneSafetyCancelsTicketsAndActivationDoesNotResume() throws {
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let delegate = try XCTUnwrap(scene.delegate as? SceneDelegate)
    let engine = app.electronicsAudio
    let callbacks: [(UIScene) -> Void] = [delegate.sceneWillResignActive,
                                        delegate.sceneDidEnterBackground,
                                        delegate.sceneDidDisconnect]
    for callback in callbacks {
      let before = try XCTUnwrap(engine.diagnosticsPayload()["electronicsGeneration"] as? Int)
      callback(scene)
      let after = engine.diagnosticsPayload()
      XCTAssertGreaterThan(try XCTUnwrap(after["electronicsGeneration"] as? Int), before)
      XCTAssertEqual(after["electronicsPlayers"] as? Int, 0)
      delegate.sceneDidBecomeActive(scene)
      XCTAssertEqual(engine.diagnosticsPayload()["electronicsPlayers"] as? Int, 0)
    }
  }

  func testNativeQueueDropsStartBeyondLatenessLimit() {
    XCTAssertTrue(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 10.250))
    XCTAssertFalse(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 10.251))
    XCTAssertTrue(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 9.8))
    XCTAssertFalse(ElectronicsClipEngine.startIsTimely(deadline: .nan, now: 10))
  }

  func testStopInvalidatesEveryPreviouslyCapturedTicket() {
    let generation = PlaybackGeneration()
    let first = generation.current
    let second = generation.cancel()
    XCTAssertNotEqual(first, generation.current)
    XCTAssertEqual(second, generation.current)
    generation.cancel()
    XCTAssertNotEqual(second, generation.current)
  }

  func testUnpreparedAssetCannotStartOrAllocateAVoice() {
    let engine = ElectronicsClipEngine()
    let reply = engine.play(assetKey: "missing.mp3", gain: 0.1, startDelayMs: 500)
    XCTAssertEqual(reply["mode"] as? String, "failed")
    XCTAssertEqual(engine.diagnosticsPayload()["electronicsPlayers"] as? Int, 0)
    XCTAssertNotNil(reply["error"] as? String)
  }

  func testStopWorksBeforeInitialization() {
    let engine = ElectronicsClipEngine()
    let before = engine.diagnosticsPayload()["electronicsGeneration"] as? Int
    engine.stopAll()
    let after = engine.diagnosticsPayload()
    XCTAssertEqual(after["electronicsGeneration"] as? Int, (before ?? 0) + 1)
    XCTAssertEqual(after["electronicsPlayers"] as? Int, 0)
    XCTAssertEqual(after["electronicsStatus"] as? String, "failed")
  }

  func testWindowRejectsMoreThanCurrentAndNextWithExactMissingKeys() {
    let engine = ElectronicsClipEngine()
    let finished = expectation(description: "Window reply")
    let keys = ["current.mp3", "next.mp3", "third.mp3"]
    engine.prepareWindow(keys) { reply in
      XCTAssertEqual(reply["status"] as? String, "failed")
      XCTAssertEqual(reply["count"] as? Int, 0)
      XCTAssertEqual(Set(reply["missing"] as? [String] ?? []), Set(keys))
      finished.fulfill()
    }
    wait(for: [finished], timeout: 3)
  }

  func testWindowCannotClaimReadyBeforeInventoryVerification() {
    let engine = ElectronicsClipEngine()
    let finished = expectation(description: "Window reply")
    engine.prepareWindow(["unverified.mp3"]) { reply in
      XCTAssertEqual(reply["status"] as? String, "failed")
      XCTAssertEqual(reply["assets"] as? [String], [])
      XCTAssertEqual(reply["missing"] as? [String], ["unverified.mp3"])
      finished.fulfill()
    }
    wait(for: [finished], timeout: 3)
  }

}

// Explicitly selected host tests only. These methods are not in the released
// application target and never start from an application launch argument.
extension RunnerTests {
  @MainActor
  private func preparedMutedTapRenderer(components: Set<String> = ["electronics", "primers", "cantamus", "metronome", "reference"], callbackPrototype: Bool = false,
      beforePreparation: (() throws -> Void)? = nil) async throws -> PhoneRendering {
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap = expectation(description: "Actual Flutter native bootstrap completed")
    app.whenNativeBootstrapFinished { bootstrap.fulfill() }
    await fulfillment(of: [bootstrap], timeout: 30)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      app.enterLiveTap { continuation.resume(with: $0) }
    }
    try beforePreparation?()
    NativeHostMemoryEvidence.shared.reset()
    let renderer: PhoneRendering = callbackPrototype ? PhoneCallbackRenderer() : PhoneNativeRenderer()
    let identity = FlockPhoneIdentity(deviceID: "native-host-test", seatID: "r1c1", slot: 1)
    let mix = FlockMixerLevels(master: 0, electronics: components.contains("electronics") ? 1 : 0, primers: components.contains("primers") ? 1 : 0, cantamus: components.contains("cantamus") ? 1 : 0, metronome: components.contains("metronome") ? 1 : 0, reference: components.contains("reference") ? 1 : 0, strings: 0)
    try renderer.configure(FlockAssignment(identity: identity, primerLane: "alto_l1", primerBank: "normal", electronicsRoute: "left", contentManifestSHA256: FlockTimelineContract.contentManifestSHA256, mix: mix, lightsEnabled: false))
    let roots = [Bundle.main.bundleURL.appendingPathComponent("Frameworks/App.framework/flutter_assets"), Bundle.main.bundleURL.appendingPathComponent("flutter_assets")]
    let resources = try XCTUnwrap(roots.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("assets/live_tap_manifest.json").path) })
    try renderer.prepare(resources: resources, reservation: renderer.reservation())
    if callbackPrototype {
      let observationDeadline = ProcessInfo.processInfo.systemUptime + 0.5
      while renderer.sample().sourceSeconds.isEmpty && ProcessInfo.processInfo.systemUptime < observationDeadline {
        try await Task.sleep(nanoseconds: 1_000_000)
      }
      XCTAssertNil(renderer.sample().readyNativeUncertainty(at: ProcessInfo.processInfo.systemUptime))
    }
    print("LIVE_TAP_NATIVE_HOST_MEMORY " + String(decoding: try JSONSerialization.data(withJSONObject: NativeHostMemoryEvidence.shared.snapshot(), options: .sortedKeys), as: UTF8.self))
    XCTAssertFalse(renderer.sample().stopped)
    XCTAssertEqual(renderer.sample().sourceSeconds.count, max(1, components.count))
    XCTAssertEqual(Set(renderer.sample().preparedComponents), components.isEmpty ? ["clock"] : components)
    return renderer
  }

  private func logTapSample(_ sample: PhoneRenderSample) throws {
    let data = try JSONEncoder().encode(sample)
    print("LIVE_TAP_NATIVE_HOST_TEST " + String(decoding: data, as: UTF8.self))
    print("LIVE_TAP_NATIVE_HOST_MEMORY " + String(decoding: try JSONSerialization.data(withJSONObject: NativeHostMemoryEvidence.shared.snapshot(), options: .sortedKeys), as: UTF8.self))
  }

  private func attachTapSamples(_ samples: [PhoneRenderSample], name: String, expected: (Double) -> Double?) {
    let callbackPrototype = samples.contains { !$0.timingAdmissible }
    var maximumError = 0.0
    let observations: [[String: Any]] = samples.compactMap { sample in
      guard let bytes = try? JSONEncoder().encode(sample),
            var object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return nil }
      if !sample.stopped, let source = expected(sample.phoneMonotonicSeconds) {
        let errors: [Double?] = sample.sourceSeconds.enumerated().map { index, value in
          guard sample.sourceObservationTimesSeconds.indices.contains(index),
                let captured = sample.sourceObservationTimesSeconds[index], captured.isFinite,
                let expectedAtCapture = expected(captured) else { return nil }
          return value - expectedAtCapture
        }
        maximumError = max(maximumError, errors.compactMap { $0 }.map { abs($0) }.max() ?? 0)
        object["expectedSourceSeconds"] = source
        object[callbackPrototype ? "perTrackConsumedSourceTrajectoryDifferenceSeconds" : "perTrackSourceErrorsSeconds"] = errors.map { value -> Any in value.map { $0 as Any } ?? NSNull() }
      }
      return object
    }
    let report: [String: Any] = ["schema": callbackPrototype ? "callback-render-prototype-v1" : "native-player-observations-v2",
      "scope": callbackPrototype ? "Diagnostic source-consumption/output-render evidence only; not admitted playback timing, acoustic, pitch, LAN, or production receiver evidence." : "Explicit Release-testable host, not upload binary. Muted native API observations only; not acoustic, pitch or LAN evidence.",
      callbackPrototype ? "maximumConsumedSourceTrajectoryDifferenceSeconds" : "maximumObservedAbsoluteSourceErrorSeconds": maximumError,
      "observations": observations, "hostMemoryEvidence": NativeHostMemoryEvidence.shared.snapshot()]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
  }

  @MainActor
  func testLiveTapMutedCancelledStart() async throws {
    executionTimeAllowance = 30
    let renderer = try await preparedMutedTapRenderer()
    defer { renderer.stop("Host test cleanup") }
    let now = ProcessInfo.processInfo.systemUptime
    try renderer.renew(lease: now + 0.7, originalDeadline: now + 5)
    try renderer.schedule(sourceZeroAt: now + 0.3, rate: 1)
    renderer.stop("Host test cancels future start")
    try await Task.sleep(nanoseconds: 650_000_000)
    let sample = renderer.sample()
    try logTapSample(sample)
    attachTapSamples([sample], name: "LiveTap-cancelled-start-native-observations", expected: { _ in nil })
    XCTAssertTrue(sample.stopped)
    XCTAssertTrue(sample.nativePlaying.allSatisfy { !$0 })
    XCTAssertTrue(sample.sourceSeconds.allSatisfy { $0 == 0 })
  }

  @MainActor
  func testLiveTapMutedRateAndStop() async throws {
    executionTimeAllowance = 30
    let renderer = try await preparedMutedTapRenderer()
    defer { renderer.stop("Host test cleanup") }
    let start = ProcessInfo.processInfo.systemUptime + 0.3
    let deadline = start + 8
    try renderer.renew(lease: start + 0.35, originalDeadline: deadline)
    try renderer.schedule(sourceZeroAt: start, rate: 1)
    var changed = false
    var rateAt: Double?
    var observations: [PhoneRenderSample] = []
    defer {
      attachTapSamples(observations, name: "LiveTap-rate-STOP-native-observations") { time in
        let elapsed = max(0, time - start)
        guard let rateAt else { return elapsed }
        return max(0, min(time, rateAt) - start) + max(0, time - rateAt) * 1.1
      }
    }
    while ProcessInfo.processInfo.systemUptime < start + 2 {
      let now = ProcessInfo.processInfo.systemUptime
      try renderer.renew(lease: now + 0.65, originalDeadline: deadline)
      if now >= start + 0.5 && !changed {
        try renderer.enqueue(rate: 1.1, at: now + 0.2)
        rateAt = now + 0.2
        changed = true
      }
      try await Task.sleep(nanoseconds: 100_000_000)
      let sample = renderer.sample()
      observations.append(sample)
      try logTapSample(sample)
      XCTAssertFalse(sample.stopped, sample.reason)
    }
    let playing = renderer.sample()
    XCTAssertTrue(playing.nativePlaying.allSatisfy { $0 })
    XCTAssertTrue(playing.rates.allSatisfy { abs($0 - 1.1) < 0.001 })
    renderer.stop("Host test playing STOP")
    let sources = renderer.sample().sourceSeconds
    try await Task.sleep(nanoseconds: 500_000_000)
    let stopped = renderer.sample()
    observations.append(stopped)
    try logTapSample(stopped)
    XCTAssertTrue(stopped.stopped)
    XCTAssertTrue(stopped.nativePlaying.allSatisfy { !$0 })
    XCTAssertEqual(stopped.sourceSeconds, sources)
  }

  @MainActor
  private func runMutedFullFiniteTail(components: Set<String>, preparedRenderer: PhoneRendering? = nil,
      tailAuthoritySeconds: Double = 2, completionToleranceSeconds: Double = 0.3) async throws {
    executionTimeAllowance = 450
    let renderer: PhoneRendering
    if let preparedRenderer { renderer = preparedRenderer }
    else { renderer = try await preparedMutedTapRenderer(components: components) }
    defer { renderer.stop("Host test cleanup") }
    let start = ProcessInfo.processInfo.systemUptime + 0.3
    let rate = FlockTimelineContract.maximumRate
    let expectedEnd = start + FlockTimelineContract.sourceEnd / rate
    let deadline = expectedEnd + tailAuthoritySeconds
    try renderer.renew(lease: start + 0.35, originalDeadline: deadline)
    renderer.authorizeTail()
    try renderer.schedule(sourceZeroAt: start, rate: rate)
    var lastLog = 0.0
    var lastRetained = 0.0
    var observations: [PhoneRenderSample] = []
    defer { attachTapSamples(observations, name: "LiveTap-full-tail-native-observations", expected: { time in min(FlockTimelineContract.sourceEnd, max(0, time - start) * rate) }) }
    while ProcessInfo.processInfo.systemUptime < deadline {
      let sample = renderer.sample()
      let repeated = renderer.sample() // Production health/completion polling uses two reads per10ms.
      if sample.observationGeneration == repeated.observationGeneration && sample.observationSequence == repeated.observationSequence && !sample.stopped && !repeated.stopped {
        XCTAssertEqual(sample.phoneMonotonicSeconds, repeated.phoneMonotonicSeconds)
        XCTAssertEqual(sample.sourceObservationTimesSeconds, repeated.sourceObservationTimesSeconds)
        XCTAssertEqual(sample.sourceSeconds, repeated.sourceSeconds)
      }
      if sample.stopped { break }
      let now = ProcessInfo.processInfo.systemUptime
      do {
        try renderer.renew(lease: min(now + 0.65, deadline), originalDeadline: deadline)
      } catch {
        let terminal = renderer.sample()
        observations.append(terminal)
        try logTapSample(terminal)
        guard terminal.stopped, terminal.reason == "Completed assigned finite tail" else { throw error }
        break
      }
      if now - lastRetained >= 0.050 { observations.append(sample); lastRetained = now }
      if now - lastLog >= 1 { try logTapSample(sample); lastLog = now }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let final = renderer.sample()
    observations.append(final)
    try logTapSample(final)
    XCTAssertTrue(final.stopped)
    XCTAssertEqual(final.reason, "Completed assigned finite tail")
    XCTAssertTrue(final.nativePlaying.allSatisfy { !$0 })
    XCTAssertLessThanOrEqual(abs(ProcessInfo.processInfo.systemUptime - expectedEnd), completionToleranceSeconds)
  }
  @MainActor func testLiveTapMutedFullFiniteTail() async throws {
    try await runMutedFullFiniteTail(components: ["electronics", "primers", "cantamus", "metronome", "reference"])
  }
  @MainActor func testLiveTapMutedFullFiniteTailWithVoice() async throws {
    try await runMutedFullFiniteTail(components: ["electronics", "primers", "cantamus"])
  }

  @MainActor
  private func withSmallQuantumNativeRenderer(_ body: (PhoneRendering) async throws -> Void) async throws {
    let session = AVAudioSession.sharedInstance()
    var originalPreference: TimeInterval?
    var renderer: PhoneRendering?
    defer {
      renderer?.stop("Small IO native test cleanup")
      if let terminal = renderer?.sample() {
        XCTAssertTrue(terminal.stopped)
        XCTAssertTrue(terminal.nativePlaying.allSatisfy { !$0 }) // Actual post-STOP getters.
      }
      renderer = nil // Drop ownership after verifying that every player stopped.
      if let originalPreference {
        do {
          try session.setActive(false)
          try session.setPreferredIOBufferDuration(originalPreference)
          try session.setActive(true)
          XCTAssertEqual(session.preferredIOBufferDuration,originalPreference,accuracy:0.000001)
          let restoration: [String:Any] = ["expectedPreferredSeconds":originalPreference,
            "restoredPreferredSeconds":session.preferredIOBufferDuration,"actualAfterRestoreSeconds":session.ioBufferDuration]
          print("LIVE_TAP_NATIVE_IO_RESTORE "+String(decoding:try JSONSerialization.data(withJSONObject:restoration,options:.sortedKeys),as:UTF8.self))
        } catch { XCTFail("Could not restore native test IO preference: \(error)") }
      }
    }
    renderer = try await preparedMutedTapRenderer(components:["electronics","primers","cantamus"],beforePreparation: {
      originalPreference = session.preferredIOBufferDuration
      try session.setActive(false)
      try session.setPreferredIOBufferDuration(256.0/48_000)
      try session.setActive(true)
    })
    let prepared = try XCTUnwrap(renderer).sample()
    let sessionFrames = Int((session.ioBufferDuration * session.sampleRate).rounded())
    let preparedFrames = Int((prepared.ioBufferDurationSeconds * session.sampleRate).rounded())
    XCTAssertEqual(session.sampleRate,48_000)
    XCTAssertEqual(sessionFrames,256)
    XCTAssertEqual(preparedFrames,256)
    XCTAssertTrue(prepared.timingAdmissible)
    guard session.sampleRate == 48_000, sessionFrames == 256, preparedFrames == 256, !prepared.stopped else {
      throw NSError(domain:"NativeHostIO",code:1,userInfo:[NSLocalizedDescriptionKey:"Native renderer did not prepare with measured 256-frame session IO"])
    }
    print("LIVE_TAP_NATIVE_IO_CONFIGURATION "+String(decoding:try JSONSerialization.data(withJSONObject:[
      "requestedSeconds":256.0/48_000,"actualSessionSeconds":session.ioBufferDuration,
      "preparedSessionSeconds":prepared.ioBufferDurationSeconds,"sampleRate":session.sampleRate,
      "scope":"AVAudioPlayer prepared-session measurement; no callback-size or acoustic claim"],options:.sortedKeys),as:UTF8.self))
    try await body(try XCTUnwrap(renderer))
  }

  @MainActor func testLiveTapSmallQuantumThreeCancelledStart() async throws {
    executionTimeAllowance = 30
    try await withSmallQuantumNativeRenderer { renderer in
      let now = ProcessInfo.processInfo.systemUptime
      try renderer.renew(lease:now+0.7,originalDeadline:now+5)
      try renderer.schedule(sourceZeroAt:now+0.3,rate:1)
      renderer.stop("Small IO native future-start cancellation")
      try await Task.sleep(nanoseconds:650_000_000)
      let sample = renderer.sample();try logTapSample(sample)
      attachTapSamples([sample],name:"LiveTap-small-IO-three-cancelled-start",expected:{_ in nil})
      XCTAssertTrue(sample.stopped)
      XCTAssertTrue(sample.nativePlaying.allSatisfy { !$0 })
      XCTAssertTrue(sample.sourceSeconds.allSatisfy { $0 == 0 })
    }
  }

  @MainActor func testLiveTapSmallQuantumThreeRateAndStop() async throws {
    executionTimeAllowance = 60
    try await withSmallQuantumNativeRenderer { renderer in
      let start = ProcessInfo.processInfo.systemUptime+0.3, deadline = start+18
      let plan = [(start,1.0),(start+1,FlockTimelineContract.maximumRate),(start+5,FlockTimelineContract.minimumRate),(start+10,1.0)]
      var observations: [PhoneRenderSample] = []
      defer {
        attachTapSamples(observations,name:"LiveTap-small-IO-three-rate-STOP") { time in
          var source = 0.0
          for i in plan.indices {
            let end = i+1 < plan.count ? plan[i+1].0 : time
            source += max(0,min(time,end)-plan[i].0)*plan[i].1
          }
          return source
        }
      }
      try renderer.renew(lease:start+0.35,originalDeadline:deadline)
      try renderer.schedule(sourceZeroAt:start,rate:1)
      for command in plan.dropFirst() { try renderer.enqueue(rate:command.1,at:command.0) }
      var lastRetained = 0.0, lastLog = 0.0
      while ProcessInfo.processInfo.systemUptime < start+15 {
        let sample = renderer.sample();_ = renderer.sample()
        if sample.stopped { observations.append(sample);break }
        let now = ProcessInfo.processInfo.systemUptime
        do { try renderer.renew(lease:now+0.65,originalDeadline:deadline) }
        catch {
          let terminal = renderer.sample();observations.append(terminal);try logTapSample(terminal)
          throw error
        }
        if now-lastRetained >= 0.050 {observations.append(sample);lastRetained=now}
        if now-lastLog >= 1 {try logTapSample(sample);lastLog=now}
        try await Task.sleep(nanoseconds:10_000_000)
      }
      let playing = renderer.sample();observations.append(playing);try logTapSample(playing)
      XCTAssertFalse(playing.stopped,playing.reason)
      XCTAssertTrue(playing.nativePlaying.allSatisfy { $0 })
      XCTAssertTrue(playing.rates.allSatisfy { abs($0-1)<0.001 })
      renderer.stop("Small IO native playing STOP")
      let sources = renderer.sample().sourceSeconds
      try await Task.sleep(nanoseconds:500_000_000)
      let stopped = renderer.sample();observations.append(stopped);try logTapSample(stopped)
      XCTAssertTrue(stopped.stopped)
      XCTAssertTrue(stopped.nativePlaying.allSatisfy { !$0 })
      XCTAssertEqual(stopped.sourceSeconds,sources)
    }
  }

  @MainActor func testLiveTapSmallQuantumThreeFullFiniteTail() async throws {
    try await withSmallQuantumNativeRenderer { renderer in
      try await runMutedFullFiniteTail(components:["electronics","primers","cantamus"],preparedRenderer:renderer,
        tailAuthoritySeconds:0.250,completionToleranceSeconds:0.250)
    }
  }

  @MainActor
  private func runMutedComponentProbe(_ selected: Set<String>, rate: Double) async throws {
    executionTimeAllowance = 60
    let renderer = try await preparedMutedTapRenderer(components: selected)
    defer { renderer.stop("Bounded component probe cleanup") }
    let start = ProcessInfo.processInfo.systemUptime + 0.3
    let deadline = start + 18
    try renderer.renew(lease: start + 0.35, originalDeadline: deadline)
    try renderer.schedule(sourceZeroAt: start, rate: rate)
    var observations: [PhoneRenderSample] = []
    var lastRetained = 0.0, lastLog = 0.0
    defer {
      attachTapSamples(observations, name: "LiveTap-bounded-" + selected.sorted().joined(separator: "-") + "-rate-" + String(rate), expected: { max(0, $0 - start) * rate })
    }
    while ProcessInfo.processInfo.systemUptime < start + 15 {
      let sample = renderer.sample()
      _ = renderer.sample() // Same production-like health/completion request pressure.
      let now = ProcessInfo.processInfo.systemUptime
      if sample.stopped { observations.append(sample); break }
      do { try renderer.renew(lease: min(now + 0.65, deadline), originalDeadline: deadline) }
      catch { observations.append(renderer.sample()); break }
      if now - lastRetained >= 0.050 { observations.append(sample); lastRetained = now }
      if now - lastLog >= 1 { try logTapSample(sample); lastLog = now }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let final = renderer.sample(); observations.append(final); try logTapSample(final)
    XCTAssertFalse(final.stopped, final.reason)
    XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 15)
    renderer.stop("Completed bounded component probe")
    try await Task.sleep(nanoseconds: 250_000_000)
    let stopped = renderer.sample(); observations.append(stopped); try logTapSample(stopped)
    XCTAssertTrue(stopped.stopped); XCTAssertTrue(stopped.nativePlaying.allSatisfy { !$0 })
  }
  @MainActor func testLiveTapProbe1PCMRate1() async throws { try await runMutedComponentProbe(["electronics"], rate: 1) }
  @MainActor func testLiveTapProbe1PCMRateMax() async throws { try await runMutedComponentProbe(["electronics"], rate: FlockTimelineContract.maximumRate) }
  @MainActor func testLiveTapProbe2PCMRate1() async throws { try await runMutedComponentProbe(["electronics", "primers"], rate: 1) }
  @MainActor func testLiveTapProbe2PCMRateMax() async throws { try await runMutedComponentProbe(["electronics", "primers"], rate: FlockTimelineContract.maximumRate) }
  @MainActor func testLiveTapProbe3VoiceRate1() async throws { try await runMutedComponentProbe(["electronics", "primers", "cantamus"], rate: 1) }
  @MainActor func testLiveTapProbe3VoiceRateMax() async throws { try await runMutedComponentProbe(["electronics", "primers", "cantamus"], rate: FlockTimelineContract.maximumRate) }
  @MainActor func testLiveTapProbe5AllRate1() async throws { try await runMutedComponentProbe(["electronics", "primers", "cantamus", "metronome", "reference"], rate: 1) }
  @MainActor func testLiveTapProbe5AllRateMax() async throws { try await runMutedComponentProbe(["electronics", "primers", "cantamus", "metronome", "reference"], rate: FlockTimelineContract.maximumRate) }

  func testCallbackPrototypeKnownNonzeroStopGate() {
    let evidence = LTCallbackEngine.testFinalBufferGate()
    XCTAssertEqual(evidence["stopBeforeRenderZeros"] as? Bool, true)
    XCTAssertEqual(evidence["generationFlipAfterRenderZeros"] as? Bool, true)
    XCTAssertEqual(evidence["expiredLeaseZeros"] as? Bool, true)
    if let bytes = try? JSONSerialization.data(withJSONObject: evidence, options: .sortedKeys) {
      let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
      attachment.name = "Callback-known-nonzero-memory-gate"; attachment.lifetime = .keepAlways; add(attachment)
    }
  }
  @MainActor
  private func runCallbackProbe(components: Set<String>, rate: Double, changing: Bool = false, cancelled: Bool = false, fullTail: Bool = false) async throws {
    executionTimeAllowance = fullTail ? 450 : 60
    let renderer = try await preparedMutedTapRenderer(components: components, callbackPrototype: true)
    defer { renderer.stop("Callback prototype cleanup") }
    let start = ProcessInfo.processInfo.systemUptime + 0.3
    let expectedEnd = start + (fullTail ? FlockTimelineContract.sourceEnd / rate : 15)
    let deadline = fullTail ? expectedEnd + 2 : start + 20
    try renderer.renew(lease: start + 0.35, originalDeadline: deadline)
    if fullTail { renderer.authorizeTail() }
    try renderer.schedule(sourceZeroAt: start, rate: rate)
    var observations: [PhoneRenderSample] = [], changed = false, changeAt: Double?
    defer {
      attachTapSamples(observations, name: "Callback-prototype-source-consumption") { time in
        guard let changeAt else { return max(0,time-start)*rate }
        return max(0,min(time,changeAt)-start)*rate + max(0,time-changeAt)*0.75
      }
    }
    if cancelled { renderer.stop("Callback future start cancelled") }
    let until = cancelled ? start + 0.35 : (fullTail ? deadline : start + 15)
    var lastRetained = 0.0, lastLog = 0.0
    while ProcessInfo.processInfo.systemUptime < until {
      let now = ProcessInfo.processInfo.systemUptime
      let sample = renderer.sample()
      if !cancelled && sample.stopped { observations.append(sample); break }
      if !cancelled {
        do { try renderer.renew(lease: min(now+0.65,deadline), originalDeadline: deadline) }
        catch { observations.append(renderer.sample()); break }
        if changing && !changed && now>=start+5 {
          changeAt=now+0.2; try renderer.enqueue(rate:0.75,at:changeAt!); changed=true
        }
      }
      if now-lastRetained>=0.05 { observations.append(sample);lastRetained=now }
      if now-lastLog>=1 { try logTapSample(sample);lastLog=now }
      try await Task.sleep(nanoseconds:10_000_000)
    }
    let final=renderer.sample();observations.append(final);try logTapSample(final)
    XCTAssertFalse(final.timingAdmissible)
    XCTAssertNil(final.readyNativeUncertainty(at:ProcessInfo.processInfo.systemUptime))
    if cancelled { XCTAssertTrue(final.sourceSeconds.allSatisfy{$0==0}) }
    else if fullTail {
      XCTAssertTrue(final.stopped);XCTAssertEqual(final.reason,"Completed callback finite tail")
      XCTAssertLessThanOrEqual(abs(ProcessInfo.processInfo.systemUptime-expectedEnd),0.3)
      let raw=try XCTUnwrap((try JSONSerialization.jsonObject(with:Data(try XCTUnwrap(final.callbackEvidenceJSON).utf8))) as? [String:Any])
      XCTAssertEqual((raw["sourceFrames"] as? NSNumber)?.uint64Value,21_208_534)
      let returnedEnd=try XCTUnwrap((raw["finalReturnedPresentationEndSeconds"] as? NSNumber)?.doubleValue)
      let presentationObserved=try XCTUnwrap((raw["completionPresentationObservedAtSeconds"] as? NSNumber)?.doubleValue)
      XCTAssertGreaterThan(returnedEnd,0);XCTAssertGreaterThanOrEqual(presentationObserved,returnedEnd)
      XCTAssertEqual((raw["finalReturnedPreMasterPeak"] as? NSNumber)?.doubleValue,0)
      XCTAssertGreaterThan((raw["finalReturnedQuantumFrames"] as? NSNumber)?.intValue ?? 0,0)
      XCTAssertGreaterThan((raw["maximumReturnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0,0)
      XCTAssertEqual((raw["renderErrors"] as? NSNumber)?.intValue,0)
      XCTAssertEqual((raw["shortBuffers"] as? NSNumber)?.intValue,0)
    } else { XCTAssertFalse(final.stopped,final.reason);XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime-start,15) }
    renderer.stop("Callback bounded probe STOP")
    let stoppedDeadline=ProcessInfo.processInfo.systemUptime+0.25
    var confirmed=false
    while ProcessInfo.processInfo.systemUptime<stoppedDeadline {
      let stopped=renderer.sample()
      if let text=stopped.callbackEvidenceJSON,let raw=(try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? [String:Any],
         (raw["observedStoppedGeneration"] as? NSNumber)?.uint64Value == (raw["controlGeneration"] as? NSNumber)?.uint64Value,
         (raw["zeroOutputBuffers"] as? NSNumber)?.uint64Value ?? 0 > 0,
         stopped.nativePlaying.allSatisfy({!$0}) {observations.append(stopped);try logTapSample(stopped);confirmed=true;break}
      try await Task.sleep(nanoseconds:1_000_000)
    }
    XCTAssertTrue(confirmed,"No callback-observed stopped generation and zero output")
  }
  @MainActor func testCallbackProbe1PCMRate1() async throws { try await runCallbackProbe(components:["electronics"],rate:1) }
  @MainActor func testCallbackProbe1PCMRateMax() async throws { try await runCallbackProbe(components:["electronics"],rate:FlockTimelineContract.maximumRate) }
  @MainActor func testCallbackProbe3VoiceRate1() async throws { try await runCallbackProbe(components:["electronics","primers","cantamus"],rate:1) }
  @MainActor func testCallbackProbe3VoiceRateMax() async throws { try await runCallbackProbe(components:["electronics","primers","cantamus"],rate:FlockTimelineContract.maximumRate) }
  @MainActor func testCallbackProbe3VoiceRateChange() async throws { try await runCallbackProbe(components:["electronics","primers","cantamus"],rate:1,changing:true) }
  @MainActor func testCallbackProbeCancelledStart() async throws { try await runCallbackProbe(components:["electronics","primers","cantamus"],rate:1,cancelled:true) }
  @MainActor func testCallbackFullFiniteTailWithVoice() async throws { try await runCallbackProbe(components:["electronics","primers","cantamus"],rate:FlockTimelineContract.maximumRate,fullTail:true) }

  @MainActor
  private func runCallbackMarkerCapture(tag: String, initialRate: Double, variablePlan: Bool,
      fixtureName: String = "markers-48k-mono-float32", fixtureVersion: String = "marker-fixture-v2",
      expectedSHA256: String = "340950fb689ab82fad908ca668b69da826b4737b2e863aa179079604d07254dc",
      expectedFrames: UInt64 = 960_000, captureFrames: UInt64 = 1_536_000,
      requestedIODuration: TimeInterval? = nil, requiredActualIOFrames: Int? = nil,
      tailAuthoritySeconds: TimeInterval = 0.250) async throws {
    let sourceDuration = Double(expectedFrames) / 48_000
    executionTimeAllowance = max(60, sourceDuration / initialRate + 30)
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap = expectation(description: "Real native bootstrap before marker capture")
    app.whenNativeBootstrapFinished { bootstrap.fulfill() }
    await fulfillment(of:[bootstrap],timeout:30)
    try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in app.enterLiveTap { continuation.resume(with:$0) } }
    NativeHostMemoryEvidence.shared.reset()
    let session=AVAudioSession.sharedInstance()
    let originalPreferredIODuration = session.preferredIOBufferDuration
    // Test-only session experiment. The engine's later defer runs first, so
    // callbacks have quiesced before this preference is restored.
    defer {
      if requestedIODuration != nil {
        do {
          try session.setActive(false)
          try session.setPreferredIOBufferDuration(originalPreferredIODuration)
          try session.setActive(true)
          XCTAssertEqual(session.preferredIOBufferDuration,originalPreferredIODuration,accuracy:0.000001)
          let restoration: [String:Any] = ["tag":tag,"expectedPreferredSeconds":originalPreferredIODuration,
            "restoredPreferredSeconds":session.preferredIOBufferDuration,"actualAfterRestoreSeconds":session.ioBufferDuration]
          if let data=try? JSONSerialization.data(withJSONObject:restoration,options:.sortedKeys) {
            print("LIVE_TAP_MARKER_IO_RESTORE "+String(decoding:data,as:UTF8.self))
          }
        } catch { XCTFail("Could not restore diagnostic IO preference: \(error)") }
      }
    }
    if requestedIODuration != nil { try session.setActive(false) }
    try session.setCategory(.playback,mode:.default,options:[])
    if let requestedIODuration { try session.setPreferredIOBufferDuration(requestedIODuration) }
    try session.setActive(true)
    XCTAssertEqual(session.currentRoute.outputs.count,1)
    XCTAssertEqual(session.currentRoute.outputs.first?.portType,.builtInSpeaker)
    let actualIODuration = session.ioBufferDuration, actualSessionRate = session.sampleRate
    let actualIOFrames = Int((actualIODuration * actualSessionRate).rounded())
    if let requiredActualIOFrames {
      XCTAssertEqual(actualIOFrames,requiredActualIOFrames,"Requested IO quantum must be measured, not assumed")
      guard actualIOFrames == requiredActualIOFrames else { return }
    }
    let fixture=try XCTUnwrap(Bundle(for:RunnerTests.self).url(forResource:fixtureName,withExtension:"wav"))
    let digest=SHA256.hash(data:try Data(contentsOf:fixture)).map{String(format:"%02x",$0)}.joined()
    XCTAssertEqual(digest,expectedSHA256)
    guard digest == expectedSHA256 else { return }
    let cancellation=LTCallbackCancellation(),engine=LTCallbackEngine(cancellation:cancellation)
    defer {engine.stop();engine.shutdown()}
    try engine.prepareDiagnosticFixtureURL(fixture,expectedFrames:expectedFrames,captureFrameCapacity:captureFrames)
    let observationDeadline=ProcessInfo.processInfo.systemUptime+0.5
    while (engine.snapshot()["valid"] as? Bool != true) && ProcessInfo.processInfo.systemUptime<observationDeadline {try await Task.sleep(nanoseconds:1_000_000)}
    XCTAssertEqual(engine.snapshot()["valid"] as? Bool,true)
    let start=ProcessInfo.processInfo.systemUptime+0.3
    let expectedEnd=start+(variablePlan ? 21.38888888888889 : sourceDuration / initialRate)
    let deadline=expectedEnd+tailAuthoritySeconds
    engine.renewLease(start+0.35,deadline:deadline)
    engine.authorizeTail()
    try engine.schedule(at:start,rate:initialRate)
    if variablePlan {
      try engine.enqueueRate(FlockTimelineContract.minimumRate,at:start+5)
      try engine.enqueueRate(FlockTimelineContract.maximumRate,at:start+10)
      try engine.enqueueRate(1,at:start+15)
    }
    var observations:[[String:Any]]=[]
    var lastRetained=0.0,lastLog=0.0,maxSourceAge=0.0,maxOutputAge=0.0
    while ProcessInfo.processInfo.systemUptime<deadline {
      let now=ProcessInfo.processInfo.systemUptime
      let raw=engine.snapshot() as? [String:Any] ?? [:]
      if now-lastRetained>=0.050 {observations.append(raw);lastRetained=now}
      if now-lastLog>=1,let bytes=try? JSONSerialization.data(withJSONObject:raw,options:.sortedKeys) {print("LIVE_TAP_MARKER_TEST "+String(decoding:bytes,as:UTF8.self));lastLog=now}
      if (raw["failureCode"] as? NSNumber)?.intValue ?? 0 != 0 {break}
      if now>=start {
        if let capture=(raw["sourceCapturedAtSeconds"] as? NSNumber)?.doubleValue {maxSourceAge=max(maxSourceAge,now-capture)}
        if let capture=(raw["capturedAtSeconds"] as? NSNumber)?.doubleValue {maxOutputAge=max(maxOutputAge,now-capture)}
      }
      engine.renewLease(min(now+0.65,deadline),deadline:deadline)
      try await Task.sleep(nanoseconds:10_000_000)
    }
    let terminal=engine.snapshot() as? [String:Any] ?? [:]
    observations.append(terminal)
    XCTAssertEqual((terminal["failureCode"] as? NSNumber)?.intValue,11,"Marker tail must complete under its explicitly recorded authority")
    engine.stop()
    let stopDeadline=ProcessInfo.processInfo.systemUptime+0.25
    while ProcessInfo.processInfo.systemUptime<stopDeadline {
      let raw=engine.snapshot()
      if (raw["observedStoppedGeneration"] as? NSNumber)?.uint64Value == (raw["controlGeneration"] as? NSNumber)?.uint64Value {break}
      try await Task.sleep(nanoseconds:1_000_000)
    }
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent("callback-marker-"+tag+"-"+UUID().uuidString,isDirectory:true)
    var report=try engine.finishCapture(atDirectory:directory) as? [String:Any] ?? [:]
    let chunks = report["chunks"] as? [[String:Any]] ?? []
    var callbackFrameCounts: [String:Int] = [:], invalidCallbackFrameCountRecords = 0
    for chunk in chunks {
      if let frames = (chunk["frameCount"] as? NSNumber)?.intValue {
        callbackFrameCounts[String(frames),default:0] += 1
      } else { invalidCallbackFrameCountRecords += 1 }
    }
    report["actualCallbackFrameCountDistribution"] = callbackFrameCounts
    report["invalidCallbackFrameCountRecords"] = invalidCallbackFrameCountRecords
    if let requiredActualIOFrames {
      report["requiredActualCallbackFrames"] = requiredActualIOFrames
      XCTAssertEqual(invalidCallbackFrameCountRecords,0)
      XCTAssertEqual(Set(callbackFrameCounts.keys),Set([String(requiredActualIOFrames)]),"Every actual callback quantum must match the requested comparison configuration")
    }
    report["fixtureSHA256"]=digest;report["fixtureVersion"]=fixtureVersion;report["testTag"]=tag
    report["requestedRatePlan"]=variablePlan ? [["wallSeconds":0.0,"rate":1.0],["wallSeconds":5.0,"rate":FlockTimelineContract.minimumRate],["wallSeconds":10.0,"rate":FlockTimelineContract.maximumRate],["wallSeconds":15.0,"rate":1.0]] : [["wallSeconds":0.0,"rate":initialRate]]
    report["maximumObservedSourcePullAgeSeconds"]=maxSourceAge;report["maximumObservedOutputCallbackAgeSeconds"]=maxOutputAge
    report["requestedDeadlineSeconds"]=deadline;report["expectedSourceEOFSeconds"]=expectedEnd
    report["tailAuthoritySeconds"]=tailAuthoritySeconds
    report["tailAuthorityScope"]=tailAuthoritySeconds > 0.250 ? "Extended diagnostic exact-zero drain characterization; production EOF+250ms unchanged" : "Strict EOF+250ms authority"
    report["requestedIOBufferDurationSeconds"]=requestedIODuration as Any? ?? NSNull()
    report["originalPreferredIOBufferDurationSeconds"]=originalPreferredIODuration
    report["actualSessionIOBufferDurationSeconds"]=actualIODuration;report["actualSessionSampleRate"]=actualSessionRate
    report["actualSessionIOFrames"]=actualIOFrames
    report["hostObservations"]=observations;report["hostMemoryEvidence"]=NativeHostMemoryEvidence.shared.snapshot()
    let metadata=try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys])
    let jsonAttachment=XCTAttachment(data:metadata,uniformTypeIdentifier:"public.json")
    jsonAttachment.name="Callback-marker-"+tag+"-capture.json";jsonAttachment.lifetime = .keepAlways;add(jsonAttachment)
    let pcm=XCTAttachment(data:try Data(contentsOf:directory.appendingPathComponent("output-pre-master.f32le")),uniformTypeIdentifier:"public.data")
    pcm.name="Callback-marker-"+tag+"-output-pre-master.f32le";pcm.lifetime = .keepAlways;add(pcm)
    print("LIVE_TAP_MARKER_RESULT "+String(decoding:try JSONSerialization.data(withJSONObject:["tag":tag,"capturedFrames":report["capturedFrames"] ?? NSNull(),"maximumSourcePullAgeSeconds":maxSourceAge,"maximumOutputAgeSeconds":maxOutputAge,"terminal":terminal],options:.sortedKeys),as:UTF8.self))
  }
  @MainActor
  private func runExplicitMarkerCapture(tag: String, initialRate: Double, variablePlan: Bool,
      fixtureName: String = "markers-48k-mono-float32", fixtureVersion: String = "marker-fixture-v2",
      expectedSHA256: String = "340950fb689ab82fad908ca668b69da826b4737b2e863aa179079604d07254dc",
      expectedFrames: UInt64 = 960_000, captureFrames: UInt64 = 1_536_000,
      requestedIODuration: TimeInterval? = 256.0/48_000, requiredActualIOFrames: Int? = 256,
      cancelled: Bool = false, originalPiece: Bool = false, stopDuringPlayback: Bool = false,
      tailAuthoritySeconds: TimeInterval = 0.250) async throws {
    let sourceDuration = Double(expectedFrames) / 48_000
    executionTimeAllowance = max(60, sourceDuration / initialRate + 30)
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap = expectation(description: "Real native bootstrap before marker capture")
    app.whenNativeBootstrapFinished { bootstrap.fulfill() }
    await fulfillment(of:[bootstrap],timeout:30)
    try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in app.enterLiveTap { continuation.resume(with:$0) } }
    NativeHostMemoryEvidence.shared.reset()
    let session=AVAudioSession.sharedInstance()
    let originalPreferredIODuration = session.preferredIOBufferDuration
    // Test-only session experiment. The engine's later defer runs first, so
    // callbacks have quiesced before this preference is restored.
    defer {
      if requestedIODuration != nil {
        do {
          try session.setActive(false)
          try session.setPreferredIOBufferDuration(originalPreferredIODuration)
          try session.setActive(true)
          XCTAssertEqual(session.preferredIOBufferDuration,originalPreferredIODuration,accuracy:0.000001)
          let restoration: [String:Any] = ["tag":tag,"expectedPreferredSeconds":originalPreferredIODuration,
            "restoredPreferredSeconds":session.preferredIOBufferDuration,"actualAfterRestoreSeconds":session.ioBufferDuration]
          if let data=try? JSONSerialization.data(withJSONObject:restoration,options:.sortedKeys) {
            print("LIVE_TAP_EXPLICIT_IO_RESTORE "+String(decoding:data,as:UTF8.self))
          }
        } catch { XCTFail("Could not restore diagnostic IO preference: \(error)") }
      }
    }
    if requestedIODuration != nil { try session.setActive(false) }
    try session.setCategory(.playback,mode:.default,options:[])
    if let requestedIODuration { try session.setPreferredIOBufferDuration(requestedIODuration) }
    try session.setActive(true)
    XCTAssertEqual(session.currentRoute.outputs.count,1)
    XCTAssertEqual(session.currentRoute.outputs.first?.portType,.builtInSpeaker)
    let actualIODuration = session.ioBufferDuration, actualSessionRate = session.sampleRate
    let actualIOFrames = Int((actualIODuration * actualSessionRate).rounded())
    if let requiredActualIOFrames {
      XCTAssertEqual(actualIOFrames,requiredActualIOFrames,"Requested IO quantum must be measured, not assumed")
      guard actualIOFrames == requiredActualIOFrames else { return }
    }
    let fixture=try XCTUnwrap(Bundle(for:RunnerTests.self).url(forResource:fixtureName,withExtension:"wav"))
    let digest=SHA256.hash(data:try Data(contentsOf:fixture)).map{String(format:"%02x",$0)}.joined()
    XCTAssertEqual(digest,expectedSHA256)
    guard digest == expectedSHA256 else { return }
    let cancellation=LTCallbackCancellation(),engine=LTExplicitStretchEngine(cancellation:cancellation,configuration:.shortWindow)
    defer {engine.stop();engine.shutdown()}
    var originalAssetEvidence:[[String:Any]]=[]
    if originalPiece {
      let roots=[Bundle.main.bundleURL.appendingPathComponent("Frameworks/App.framework/flutter_assets"),Bundle.main.bundleURL.appendingPathComponent("flutter_assets")]
      let resources=try XCTUnwrap(roots.first{FileManager.default.fileExists(atPath:$0.appendingPathComponent("assets/live_tap_manifest.json").path)})
      let manifestBytes=try Data(contentsOf:resources.appendingPathComponent("assets/live_tap_manifest.json"))
      let manifestHash=SHA256.hash(data:manifestBytes).map{String(format:"%02x",$0)}.joined()
      XCTAssertEqual(manifestHash,FlockTimelineContract.contentManifestSHA256)
      guard manifestHash == FlockTimelineContract.contentManifestSHA256 else {return}
      let manifest=try XCTUnwrap(try JSONSerialization.jsonObject(with:manifestBytes) as? [String:Any])
      let electronics=try XCTUnwrap(manifest["electronics"] as? [String:[String:Any]])
      let primers=try XCTUnwrap(manifest["primers"] as? [String:[String:[String:Any]]])
      let stems=try XCTUnwrap(manifest["stems"] as? [String:[String:Any]])
      let selected:[(String,[String:Any]?,Double)]=[("electronics",electronics["left"],0.177505),("primers",primers["alto_l1"]?["normal"],0.25),("cantamus",stems["alto_l1"],0.276993)]
      var urls:[URL]=[],gains:[NSNumber]=[]
      for (component,optional,gain) in selected {
        let asset=try XCTUnwrap(optional),file=try XCTUnwrap(asset["file"] as? String),expected=try XCTUnwrap(asset["sha256"] as? String)
        XCTAssertFalse(file.hasPrefix("/"));XCTAssertFalse(file.split(separator:"/").contains(".."))
        XCTAssertEqual(asset["sourceOriginSeconds"] as? Double,0)
        let url=resources.appendingPathComponent(file)
        let actual=SHA256.hash(data:try Data(contentsOf:url,options:.mappedIfSafe)).map{String(format:"%02x",$0)}.joined()
        XCTAssertEqual(actual,expected);guard actual==expected else{return}
        urls.append(url);gains.append(NSNumber(value:gain))
        originalAssetEvidence.append(["component":component,"sha256":actual,"gain":gain])
      }
      try engine.prepare(urls,gains:gains,master:0)
    } else {try engine.prepareDiagnosticFixtureURL(fixture,expectedFrames:expectedFrames,captureFrameCapacity:captureFrames)}
    let observationDeadline=ProcessInfo.processInfo.systemUptime+0.5
    while (engine.snapshot()["valid"] as? Bool != true) && ProcessInfo.processInfo.systemUptime<observationDeadline {try await Task.sleep(nanoseconds:1_000_000)}
    XCTAssertEqual(engine.snapshot()["valid"] as? Bool,true)
    let start=ProcessInfo.processInfo.systemUptime+0.3
    let expectedEnd=start+(variablePlan ? 21.38888888888889 : sourceDuration / initialRate)
    let deadline=expectedEnd+tailAuthoritySeconds
    engine.renewLease(start+0.35,deadline:deadline)
    engine.authorizeTail()
    try engine.schedule(at:start,rate:initialRate)
    if cancelled {cancellation.beginStop();engine.stop();cancellation.finishStop()}
    var futureCommands: [(Double,Double)] = variablePlan ? [(start+5,FlockTimelineContract.minimumRate),(start+10,FlockTimelineContract.maximumRate),(start+15,1)] : []
    var commandArrivals:[[String:Double]]=[]
    let until=cancelled ? start+0.35 : (stopDuringPlayback ? start+2 : deadline)
    var stopRequestedAt:Double?,stopTriggerObservation:[String:Any]?
    var observations:[[String:Any]]=[]
    var lastRetained=0.0,lastLog=0.0,maxSourceAge=0.0,maxOutputAge=0.0,maxPresentedAge=0.0,maxPresentedResidual=0.0
    var validPresentedRequests=0,missingActivePresentedRequests=0,invalidSnapshotRequests=0,startupUnmappedRequests=0
    var presentedSequences=Set<UInt64>()
    var firstValidatedPresentedSource:Double?,lastValidatedPresentedSource:Double?
    var stopAdvanceEvidence:[String:Any]?
    let mappingWarmupEnd=start+2*actualIODuration
    while ProcessInfo.processInfo.systemUptime<until {
      let now=ProcessInfo.processInfo.systemUptime
      let raw=engine.snapshot() as? [String:Any] ?? [:]
      if now-lastRetained>=0.050 {observations.append(raw);lastRetained=now}
      if now-lastLog>=1,let bytes=try? JSONSerialization.data(withJSONObject:raw,options:.sortedKeys) {print("LIVE_TAP_EXPLICIT_TEST "+String(decoding:bytes,as:UTF8.self));lastLog=now}
      if let stopRequestedAt {
        if now>=stopRequestedAt+0.10 {break}
      } else if !cancelled && (raw["failureCode"] as? NSNumber)?.intValue ?? 0 != 0 {break}
      if stopDuringPlayback,stopRequestedAt==nil,now>=mappingWarmupEnd,
         raw["valid"] as? Bool == true,raw["renderingSource"] as? Bool == true,
         raw["presentedBoundaryActive"] as? Bool == true,presentedSequences.count>1,
         let first=firstValidatedPresentedSource,let last=lastValidatedPresentedSource,last>first,
         (raw["returnedActiveOutputFrames"] as? NSNumber)?.uint64Value ?? 0 > 0,
         (raw["returnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0 > 0 {
        stopAdvanceEvidence=["validatedPresentedRequests":validPresentedRequests,"distinctPresentedSequences":presentedSequences.count,
          "firstValidatedPresentedSourceFrame":first,"lastValidatedPresentedSourceFrame":last]
        stopTriggerObservation=raw;stopRequestedAt=ProcessInfo.processInfo.systemUptime
        cancellation.beginStop();engine.stop();cancellation.finishStop()
      }
      if now>=start {
        if let capture=(raw["sourceCapturedAtSeconds"] as? NSNumber)?.doubleValue {maxSourceAge=max(maxSourceAge,now-capture)}
        if let capture=(raw["capturedAtSeconds"] as? NSNumber)?.doubleValue {maxOutputAge=max(maxOutputAge,now-capture)}
      }
      if !cancelled && stopRequestedAt==nil {
        engine.renewLease(min(now+0.65,deadline),deadline:deadline)
        if let next=futureCommands.first,now>=next.0-0.080 {
          do {
            try engine.enqueueRate(next.1,at:next.0)
            commandArrivals.append(["effectiveAtSeconds":next.0,"arrivedAtSeconds":now,"leadSeconds":next.0-now,"rate":next.1])
            futureCommands.removeFirst()
          } catch {XCTFail("Causal rate command failed: \(error)");break}
        }
        if raw["valid"] as? Bool != true {invalidSnapshotRequests += 1}
        else if raw["renderingSource"] as? Bool == true {
          let generation=(raw["controlGeneration"] as? NSNumber)?.uint64Value
          if raw["presentedBoundaryValid"] as? Bool == true,raw["presentedBoundaryActive"] as? Bool == true,
             let presented=(raw["presentedAtSeconds"] as? NSNumber)?.doubleValue,
             let source=(raw["presentedSourceFrame"] as? NSNumber)?.doubleValue,
             let requested=(raw["readRequestedAtSeconds"] as? NSNumber)?.doubleValue,
             let sequence=(raw["presentedBoundarySequence"] as? NSNumber)?.uint64Value,
             let observedGeneration=(raw["presentedBoundaryGeneration"] as? NSNumber)?.uint64Value,
             sequence>0,observedGeneration==generation,presented.isFinite,source.isFinite,requested.isFinite,
             presented<=requested,source>=0,source<=Double(expectedFrames) {
            validPresentedRequests += 1;presentedSequences.insert(sequence)
            if firstValidatedPresentedSource==nil {firstValidatedPresentedSource=source}
            lastValidatedPresentedSource=source
            let wall=max(0,presented-start)
            let expected=variablePlan ? min(wall,5)+max(0,min(wall-5,5))*FlockTimelineContract.minimumRate+max(0,min(wall-10,5))*FlockTimelineContract.maximumRate+max(0,wall-15) : wall*initialRate
            maxPresentedAge=max(maxPresentedAge,requested-presented)
            maxPresentedResidual=max(maxPresentedResidual,abs(source/48_000-min(sourceDuration,expected)))
          } else if now>=mappingWarmupEnd {missingActivePresentedRequests += 1}
          else {startupUnmappedRequests += 1}
        }
      }
      try await Task.sleep(nanoseconds:10_000_000)
    }
    let terminal=engine.snapshot() as? [String:Any] ?? [:]
    observations.append(terminal)
    XCTAssertEqual((terminal["failureCode"] as? NSNumber)?.intValue,(cancelled || stopDuringPlayback) ? 1 : 11,"Explicit engine must reach its expected terminal condition under recorded authority")
    XCTAssertEqual(terminal["timingAdmissible"] as? Bool,false)
    if cancelled {XCTAssertEqual((terminal["sourceFrames"] as? NSNumber)?.uint64Value,0)}
    else if stopDuringPlayback {
      XCTAssertNotNil(stopRequestedAt);XCTAssertNotNil(stopTriggerObservation);XCTAssertNotNil(stopAdvanceEvidence)
      XCTAssertGreaterThan(presentedSequences.count,1)
      XCTAssertGreaterThan((stopTriggerObservation?["returnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0,0)
      XCTAssertGreaterThan((terminal["sourceFrames"] as? NSNumber)?.uint64Value ?? 0,0)
      XCTAssertEqual((terminal["observedStoppedGeneration"] as? NSNumber)?.uint64Value,(terminal["controlGeneration"] as? NSNumber)?.uint64Value)
    } else {
      XCTAssertEqual((terminal["sourceFrames"] as? NSNumber)?.uint64Value,expectedFrames)
      XCTAssertTrue(futureCommands.isEmpty)
      XCTAssertGreaterThan(validPresentedRequests,0,"Mapping bounds require actual nonempty observations")
      XCTAssertGreaterThan(presentedSequences.count,1,"Repeated cached endpoint alone cannot prove advancing output")
      XCTAssertEqual(missingActivePresentedRequests,0,"Active current-generation mapping missing after two-quantum startup allowance")
      XCTAssertLessThanOrEqual(maxPresentedAge,0.050)
      XCTAssertLessThanOrEqual(maxPresentedResidual,0.150)
      XCTAssertEqual(terminal["algorithmDrainProven"] as? Bool,true)
      XCTAssertLessThanOrEqual((terminal["maximumReturnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? .infinity,1,"Proposed gain mix must remain within digital full scale")
      let returned=try XCTUnwrap((terminal["finalReturnedPresentationEndSeconds"] as? NSNumber)?.doubleValue)
      let observed=try XCTUnwrap((terminal["completionPresentationObservedAtSeconds"] as? NSNumber)?.doubleValue)
      XCTAssertGreaterThan(returned,0);XCTAssertLessThanOrEqual(returned,deadline);XCTAssertGreaterThanOrEqual(observed,returned)
    }
    engine.stop()
    let stopDeadline=ProcessInfo.processInfo.systemUptime+0.25
    while ProcessInfo.processInfo.systemUptime<stopDeadline {
      let raw=engine.snapshot()
      if (raw["observedStoppedGeneration"] as? NSNumber)?.uint64Value == (raw["controlGeneration"] as? NSNumber)?.uint64Value {break}
      try await Task.sleep(nanoseconds:1_000_000)
    }
    let stopped=engine.snapshot()
    XCTAssertEqual((stopped["observedStoppedGeneration"] as? NSNumber)?.uint64Value,(stopped["controlGeneration"] as? NSNumber)?.uint64Value)
    XCTAssertGreaterThan((stopped["zeroOutputBuffers"] as? NSNumber)?.uint64Value ?? 0,0)
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent("explicit-marker-"+tag+"-"+UUID().uuidString,isDirectory:true)
    var report:[String:Any]
    if originalPiece {engine.shutdown();report=["schema":"explicit-stretch-original-piece-v1","terminalObservation":terminal,"sourceStartScheduledSeconds":start,"sourceFrameCount":expectedFrames,"timingAdmissible":false,"originalAssets":originalAssetEvidence,"masterGain":0,"lightsEnabled":false]}
    else {report=try engine.finishCapture(atDirectory:directory) as? [String:Any] ?? [:]}
    let chunks = report["chunks"] as? [[String:Any]] ?? []
    var callbackFrameCounts: [String:Int] = [:], invalidCallbackFrameCountRecords = 0
    for chunk in chunks {
      if let frames = (chunk["frameCount"] as? NSNumber)?.intValue {
        callbackFrameCounts[String(frames),default:0] += 1
      } else { invalidCallbackFrameCountRecords += 1 }
    }
    report["actualCallbackFrameCountDistribution"] = callbackFrameCounts
    report["invalidCallbackFrameCountRecords"] = invalidCallbackFrameCountRecords
    if let requiredActualIOFrames,!originalPiece {
      report["requiredActualCallbackFrames"] = requiredActualIOFrames
      XCTAssertEqual(invalidCallbackFrameCountRecords,0)
      XCTAssertEqual(Set(callbackFrameCounts.keys),Set([String(requiredActualIOFrames)]),"Every actual callback quantum must match the requested comparison configuration")
    }
    if !originalPiece {report["fixtureSHA256"]=digest;report["fixtureVersion"]=fixtureVersion}
    report["testTag"]=tag
    report["requestedRatePlan"]=variablePlan ? [["wallSeconds":0.0,"rate":1.0],["wallSeconds":5.0,"rate":FlockTimelineContract.minimumRate],["wallSeconds":10.0,"rate":FlockTimelineContract.maximumRate],["wallSeconds":15.0,"rate":1.0]] : [["wallSeconds":0.0,"rate":initialRate]]
    report["stopRequestedAtSeconds"]=stopRequestedAt as Any? ?? NSNull()
    report["stopTriggerObservation"]=stopTriggerObservation as Any? ?? NSNull()
    report["stopPrecedingAdvanceEvidence"]=stopAdvanceEvidence as Any? ?? NSNull()
    if stopDuringPlayback,let stopRequestedAt {
      let allowed=chunks.filter{$0["gateAllowed"] as? Bool == true}
      let stoppedChunks=chunks.filter{$0["stopped"] as? Bool == true}
      XCTAssertFalse(allowed.isEmpty);XCTAssertFalse(stoppedChunks.isEmpty)
      XCTAssertTrue(stoppedChunks.allSatisfy{$0["gateAllowed"] as? Bool == false})
      let rawPCM=try Data(contentsOf:directory.appendingPathComponent("output-pre-master.f32le"))
      var stoppedSampleCount=0,stoppedPeak=0.0
      try rawPCM.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
        let samples=bytes.bindMemory(to:Float.self)
        for chunk in stoppedChunks {
          let offset=try XCTUnwrap((chunk["captureOffsetFrames"] as? NSNumber)?.intValue)*2
          let count=try XCTUnwrap((chunk["frameCount"] as? NSNumber)?.intValue)*2
          guard offset>=0,count>=0,offset+count<=samples.count else {XCTFail("Stopped PCM span outside captured storage");continue}
          for index in offset..<(offset+count) {stoppedPeak=max(stoppedPeak,abs(Double(samples[index])));stoppedSampleCount += 1}
        }
      }
      XCTAssertGreaterThan(stoppedSampleCount,0);XCTAssertEqual(stoppedPeak,0)
      report["stoppedCapturedSampleCount"]=stoppedSampleCount;report["stoppedCapturedPeak"]=stoppedPeak
      let lastCommittedEnd=allowed.compactMap{($0["remoteIOHostEndSeconds"] as? NSNumber)?.doubleValue}.max()
      report["lastAllowedPresentationEndSeconds"]=lastCommittedEnd as Any? ?? NSNull()
      report["alreadyReturnedPresentationHorizonAtStopSeconds"]=lastCommittedEnd.map{max(0,$0-stopRequestedAt)} as Any? ?? NSNull()
      report["observedStoppedChunks"]=stoppedChunks.count
      report["stopEvidenceScope"]="Final-gated returns after observed cancellation are zero; immutable previously returned buffers retain their recorded bounded presentation horizon"
    }
    report["commandArrivals"]=commandArrivals
    report["validActivePresentedRequests"]=validPresentedRequests;report["distinctPresentedBoundarySequences"]=presentedSequences.count
    report["missingActivePresentedRequestsAfterWarmup"]=missingActivePresentedRequests
    report["startupUnmappedRequests"]=startupUnmappedRequests;report["invalidSnapshotRequests"]=invalidSnapshotRequests
    report["mappingStartupAllowanceSeconds"]=2*actualIODuration
    report["maximumPastPresentedBoundaryAgeSeconds"]=validPresentedRequests>0 ? maxPresentedAge as Any : NSNull()
    report["maximumProgramSourceTrajectoryResidualSeconds"]=validPresentedRequests>0 ? maxPresentedResidual as Any : NSNull()
    report["programMappingScope"]="Algorithm-defined program coordinate from actual counts and documented latency; no READY or acoustic timing claim"
    report["maximumObservedSourcePullAgeSeconds"]=maxSourceAge;report["maximumObservedOutputCallbackAgeSeconds"]=maxOutputAge
    report["requestedDeadlineSeconds"]=deadline;report["expectedSourceEOFSeconds"]=expectedEnd
    report["tailAuthoritySeconds"]=tailAuthoritySeconds
    report["tailAuthorityScope"]=tailAuthoritySeconds > 0.250 ? "Extended diagnostic exact-zero drain characterization; production EOF+250ms unchanged" : "Strict EOF+250ms authority"
    report["requestedIOBufferDurationSeconds"]=requestedIODuration as Any? ?? NSNull()
    report["originalPreferredIOBufferDurationSeconds"]=originalPreferredIODuration
    report["actualSessionIOBufferDurationSeconds"]=actualIODuration;report["actualSessionSampleRate"]=actualSessionRate
    report["actualSessionIOFrames"]=actualIOFrames
    report["hostObservations"]=observations;report["hostMemoryEvidence"]=NativeHostMemoryEvidence.shared.snapshot()
    let metadata=try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys])
    let jsonAttachment=XCTAttachment(data:metadata,uniformTypeIdentifier:"public.json")
    jsonAttachment.name="Explicit-marker-"+tag+"-capture.json";jsonAttachment.lifetime = .keepAlways;add(jsonAttachment)
    if !originalPiece {let pcm=XCTAttachment(data:try Data(contentsOf:directory.appendingPathComponent("output-pre-master.f32le")),uniformTypeIdentifier:"public.data")
    pcm.name="Explicit-marker-"+tag+"-output-pre-master.f32le";pcm.lifetime = .keepAlways;add(pcm)}
    print("LIVE_TAP_EXPLICIT_RESULT "+String(decoding:try JSONSerialization.data(withJSONObject:["tag":tag,"capturedFrames":report["capturedFrames"] ?? NSNull(),"maximumSourcePullAgeSeconds":maxSourceAge,"maximumOutputAgeSeconds":maxOutputAge,"terminal":terminal],options:.sortedKeys),as:UTF8.self))
  }
  @MainActor func testExplicitSimulatorClockAndCallbackDiagnostics() async throws {
    #if targetEnvironment(simulator)
    executionTimeAllowance = 60
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap = expectation(description: "Native bootstrap for Simulator diagnostics")
    app.whenNativeBootstrapFinished { bootstrap.fulfill() }
    await fulfillment(of: [bootstrap], timeout: 30)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      app.enterLiveTap { continuation.resume(with: $0) }
    }
    let session = AVAudioSession.sharedInstance()
    let originalIO = session.preferredIOBufferDuration
    var records: [[String: Any]] = [], outcomes: [[String: Any]] = []
    var notifications: [[String: Any]] = []
    let tokens = [AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
                  AVAudioSession.mediaServicesWereResetNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notice in
        notifications.append(["name": notice.name.rawValue,
          "nativeHostSeconds": LTExplicitStretchEngine.hostTimeSeconds(),
          "processUptimeSeconds": ProcessInfo.processInfo.systemUptime,
          "reason": notice.userInfo?[AVAudioSessionRouteChangeReasonKey] ?? NSNull()])
      }
    }
    defer {
      for token in tokens { NotificationCenter.default.removeObserver(token) }
      do { try session.setActive(false); try session.setPreferredIOBufferDuration(originalIO); try session.setActive(true) }
      catch { XCTFail("Diagnostic preference restore failed: \(error)") }
      let report: [String: Any] = ["schema": "simulator-native-admission-diagnostic-v1",
        "scope": "Diagnostic collection only. A passing XCTest is not a playback, READY, physical or acoustic pass.",
        "masterGain": 0, "originalPreferredIO": originalIO,
        "restoredPreferredIO": session.preferredIOBufferDuration,
        "outcomes": outcomes, "observations": records, "notifications": notifications]
      if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Simulator-native-admission-diagnostics.json"
        attachment.lifetime = .keepAlways; add(attachment)
        print("SIMULATOR_NATIVE_DIAGNOSTIC " + String(decoding: data, as: UTF8.self))
      }
    }
    let fixture = try XCTUnwrap(Bundle(for: RunnerTests.self).url(forResource: "markers-48k-mono-float32", withExtension: "wav"))
    let digest = SHA256.hash(data: try Data(contentsOf: fixture)).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(digest, "340950fb689ab82fad908ca668b69da826b4737b2e863aa179079604d07254dc")
    for clockMode in ["process-info", "native-host"] {
      try session.setActive(false)
      try session.setCategory(.playback, mode: .default, options: [])
      try session.setPreferredIOBufferDuration(256.0 / 48_000)
      try session.setActive(true)
      let cancellation = LTCallbackCancellation()
      let engine = LTExplicitStretchEngine(cancellation: cancellation, configuration: .shortWindow)
      func capture(_ phase: String) {
        records.append(["clockMode": clockMode, "phase": phase,
          "nativeHostSeconds": LTExplicitStretchEngine.hostTimeSeconds(),
          "processUptimeSeconds": ProcessInfo.processInfo.systemUptime,
          "sampleRate": session.sampleRate, "ioDuration": session.ioBufferDuration,
          "routeTypes": session.currentRoute.outputs.map { $0.portType.rawValue },
          "snapshot": engine.snapshot()])
      }
      func driveTime() -> Double {
        clockMode == "native-host" ? LTExplicitStretchEngine.hostTimeSeconds() : ProcessInfo.processInfo.systemUptime
      }
      var stage = "prepare", accepted = false, advancing = 0, peak = 0.0, failure: String?
      capture("before-prepare")
      do {
        try engine.prepareDiagnosticFixtureURL(fixture, expectedFrames: 960_000, captureFrameCapacity: 960_000)
        capture("after-prepare")
        let observedBy = LTExplicitStretchEngine.hostTimeSeconds() + 0.5
        while engine.snapshot()["valid"] as? Bool != true && LTExplicitStretchEngine.hostTimeSeconds() < observedBy {
          try await Task.sleep(nanoseconds: 1_000_000)
        }
        capture("first-observation")
        let start = driveTime() + 0.3, deadline = start + 3
        stage = "renew"; capture("before-renew")
        engine.renewLease(start + 0.35, deadline: deadline); capture("after-renew")
        stage = "tail-authorization"; engine.authorizeTail(); capture("after-tail-authorization")
        stage = "schedule"; try engine.schedule(at: start, rate: 1)
        accepted = true; capture("after-schedule")
        stage = "active-observation"
        let until = LTExplicitStretchEngine.hostTimeSeconds() + 1.8
        var retainedAt = 0.0, previousSource = 0.0
        while LTExplicitStretchEngine.hostTimeSeconds() < until {
          let now = LTExplicitStretchEngine.hostTimeSeconds()
          let raw = engine.snapshot()
          if now - retainedAt >= 0.050 { capture("active-observation"); retainedAt = now }
          if let source = (raw["sourceFrames"] as? NSNumber)?.doubleValue, source > previousSource { advancing += 1; previousSource = source }
          peak = max(peak, (raw["returnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0)
          if (raw["failureCode"] as? NSNumber)?.intValue ?? 0 != 0 { failure = "Native failure after scheduling"; break }
          engine.renewLease(min(driveTime() + 0.65, deadline), deadline: deadline)
          try await Task.sleep(nanoseconds: 10_000_000)
        }
      } catch { failure = String(describing: error); capture("caught-before-cleanup") }
      capture("before-cleanup-stop")
      outcomes.append(["clockMode": clockMode, "lastStage": stage,
        "scheduleAccepted": accepted, "advancingObservations": advancing,
        "maximumObservedPreMasterPeak": peak, "error": failure as Any? ?? NSNull(),
        "terminalBeforeCleanup": engine.snapshot()])
      engine.stop()
      try await Task.sleep(nanoseconds: 30_000_000)
      capture("after-cleanup-stop")
      // The existing native capture records frameCount before the buffer guard.
      // Export only after its stopped generation has been observed; no native
      // instrumentation or relaxed render contract is needed for this evidence.
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "simulator-admission-" + clockMode + "-" + UUID().uuidString, isDirectory: true)
      do {
        var report = try engine.finishCapture(atDirectory: directory) as? [String: Any] ?? [:]
        let audio = try Data(contentsOf: directory.appendingPathComponent("output-pre-master.f32le"))
        report["exportedAudioByteCount"] = audio.count
        report["exportedAudioAllBytesZero"] = audio.allSatisfy { $0 == 0 }
        report["exportedAudioSHA256"] = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        let audioAttachment = XCTAttachment(data: audio, uniformTypeIdentifier: "public.data")
        audioAttachment.name = "Simulator-rejected-buffers-" + clockMode + ".f32le"
        audioAttachment.lifetime = .keepAlways; add(audioAttachment)
        outcomes[outcomes.count - 1]["nativeCapture"] = report
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
          let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
          attachment.name = "Simulator-native-buffer-" + clockMode + ".json"
          attachment.lifetime = .keepAlways; add(attachment)
        }
      } catch {
        outcomes[outcomes.count - 1]["captureExportError"] = String(describing: error)
      }
      engine.shutdown()
    }
    XCTAssertEqual(outcomes.count, 2, "Both clock-domain observations must be retained")
    #else
    throw XCTSkip("Simulator-only diagnostic; never run on a physical device")
    #endif
  }

  @MainActor func testExplicitSimulatorDefaultWrapperRefusal() async throws {
    #if targetEnvironment(simulator)
    executionTimeAllowance = 60
    let app = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap = expectation(description: "Native bootstrap before wrapper refusal test")
    app.whenNativeBootstrapFinished { bootstrap.fulfill() }
    await fulfillment(of: [bootstrap], timeout: 30)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      app.enterLiveTap { continuation.resume(with: $0) }
    }
    let session = AVAudioSession.sharedInstance(), originalIO = session.preferredIOBufferDuration
    var renderer: PhoneExplicitRenderer?
    var report: [String: Any] = [
      "schema": "simulator-default-wrapper-refusal-v1",
      "scope": "Actual default native wrapper and original assets, component test only. No controller route, roster, receiver READY, physical or acoustic acceptance.",
      "masterGain": 0, "lightsEnabled": false, "originalPreferredIO": originalIO]
    defer {
      renderer?.stop("Simulator component cleanup"); renderer = nil
      do {
        try session.setActive(false); try session.setPreferredIOBufferDuration(originalIO); try session.setActive(true)
        XCTAssertEqual(session.preferredIOBufferDuration, originalIO, accuracy: 0.000001)
      } catch { XCTFail("Wrapper test preference restore failed: \(error)") }
      report["restoredPreferredIO"] = session.preferredIOBufferDuration
      if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Simulator-default-wrapper-refusal.json"; attachment.lifetime = .keepAlways; add(attachment)
        print("SIMULATOR_WRAPPER_REFUSAL " + String(decoding: data, as: UTF8.self))
      }
    }
    let roots = [Bundle.main.bundleURL.appendingPathComponent("Frameworks/App.framework/flutter_assets"),
                 Bundle.main.bundleURL.appendingPathComponent("flutter_assets")]
    let resources = try XCTUnwrap(roots.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("assets/live_tap_manifest.json").path) })
    let manifestBytes = try Data(contentsOf: resources.appendingPathComponent("assets/live_tap_manifest.json"))
    let manifestHash = SHA256.hash(data: manifestBytes).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(manifestHash, FlockTimelineContract.contentManifestSHA256)
    let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: manifestBytes) as? [String: Any])
    let electronics = try XCTUnwrap(manifest["electronics"] as? [String: [String: Any]])
    let primers = try XCTUnwrap(manifest["primers"] as? [String: [String: [String: Any]]])
    let stems = try XCTUnwrap(manifest["stems"] as? [String: [String: Any]])
    var assets: [[String: Any]] = []
    for (name, raw) in [("electronics", electronics["left"]), ("primers", primers["alto_l1"]?["normal"]), ("cantamus", stems["alto_l1"])] {
      let entry = try XCTUnwrap(raw), file = try XCTUnwrap(entry["file"] as? String)
      let bytes = try Data(contentsOf: resources.appendingPathComponent(file), options: .mappedIfSafe)
      let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      XCTAssertEqual(digest, entry["sha256"] as? String)
      assets.append(["component": name, "file": file, "sha256": digest, "encodedBytes": bytes.count])
    }
    report["assets"] = assets; report["contentManifestSHA256"] = manifestHash
    try session.setActive(false)
    renderer = PhoneExplicitRenderer() // Actual production defaults, no injected native/clock/route seams.
    let mix = FlockMixerLevels(master: 0, electronics: 0.177505, primers: 0.25, cantamus: 0.276993, metronome: 0, reference: 0, strings: 0)
    report["mix"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mix))
    let identity = FlockPhoneIdentity(deviceID: "simulator-component-test", seatID: "r1c1", slot: 1)
    try renderer!.configure(FlockAssignment(identity: identity, primerLane: "alto_l1", primerBank: "normal", electronicsRoute: "left", contentManifestSHA256: manifestHash, mix: mix, lightsEnabled: false))
    let began = LTExplicitStretchEngine.hostTimeSeconds()
    var preparationError: String?
    do { try renderer!.prepare(resources: resources, reservation: renderer!.reservation()) }
    catch { preparationError = error.localizedDescription }
    report["prepareDurationSeconds"] = LTExplicitStretchEngine.hostTimeSeconds() - began
    report["preparationError"] = preparationError as Any? ?? NSNull()
    let expected = "Phone audio stopped safely (native code 13). Prepare again."
    guard preparationError == expected else {
      XCTFail("An asset, route or other early failure cannot substitute for the observed native buffer refusal: \(preparationError ?? "unexpected preparation success")")
      return
    }
    func record(_ phase: String) throws {
      let sample = renderer!.sample()
      report[phase] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample))
      XCTAssertTrue(sample.stopped); XCTAssertNil(sample.scheduledPhoneSeconds)
      XCTAssertEqual(sample.reason, expected)
      XCTAssertNil(sample.readyNativeUncertainty(at: LTExplicitStretchEngine.hostTimeSeconds()))
      XCTAssertTrue(sample.sourceSeconds.isEmpty); XCTAssertFalse(sample.nativePlaying.contains(true))
    }
    try record("immediateRefusal")
    let now = LTExplicitStretchEngine.hostTimeSeconds()
    XCTAssertThrowsError(try renderer!.renew(lease: now + 1, originalDeadline: now + 2))
    XCTAssertThrowsError(try renderer!.schedule(sourceZeroAt: now + 0.3, rate: 1))
    try await Task.sleep(nanoseconds: 200_000_000)
    try record("after200msAndRejectedCommands")
    report["sessionSampleRate"] = session.sampleRate; report["sessionIODuration"] = session.ioBufferDuration
    #else
    throw XCTSkip("Simulator-only refusal characterization; never run on a physical device")
    #endif
  }

  @MainActor func testExplicitProductionFactoryLifecycle() async throws {
    executionTimeAllowance=90
    let app=try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let bootstrap=expectation(description:"Production bootstrap before Live Tap session")
    app.whenNativeBootstrapFinished{bootstrap.fulfill()};await fulfillment(of:[bootstrap],timeout:30)
    // This local asset/factory test requires an acknowledged controller route,
    // not a fabricated choir-seat admission. Await actual initial network STOP
    // work before entering; the same performer handover then drains outputs.
    let admissionUntil=LTExplicitStretchEngine.hostTimeSeconds()+30
    var admission:[String:Any]=[:],admissionObservations=0
    repeat {
      admission = try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<[String:Any],Error>) in
        app.localLiveTapAdmissionStatus{continuation.resume(with:$0)}
      }
      admissionObservations += 1
      if admission["readyForLocalLifecycle"] as? Bool == true {break}
      try await Task.sleep(nanoseconds:50_000_000)
    } while LTExplicitStretchEngine.hostTimeSeconds()<admissionUntil
    guard admission["readyForLocalLifecycle"] as? Bool == true else {
      XCTFail("Actual controller route admission did not finish: \(admission)");return
    }
    let entry = try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<[String:Any],Error>) in
      app.enterLiveTapViaPerformer{continuation.resume(with:$0)}
    }
    let session=AVAudioSession.sharedInstance(),originalPreferredIO=session.preferredIOBufferDuration
    var renderer:PhoneExplicitRenderer?=try app.beginLiveTapRendererSession()
    var records:[[String:Any]]=[[
      "testPhase":"controller-route-admission","admissionEvidence":admission,"statusQueryCount":admissionObservations,
      "scope":"Actual acknowledged controller route and drained initial STOP work; local asset test does not claim roster-seat/network-offer admission"],
      ["testPhase":"performer-entry","entryEvidence":entry]]
    defer {
      renderer?.stop("Hosted lifecycle cleanup");renderer=nil
      _ = try? app.beginLiveTapRendererSession() // Releases the old native core before restoring preferences.
      do {
        try session.setActive(false);try session.setPreferredIOBufferDuration(originalPreferredIO);try session.setActive(true)
        XCTAssertEqual(session.preferredIOBufferDuration,originalPreferredIO,accuracy:0.000001)
      } catch {XCTFail("Could not restore IO preference: \(error)")}
      let report:[String:Any]=["schema":"explicit-production-wrapper-lifecycle-v1","masterGain":0,"lightsEnabled":false,
        "clock":"LTExplicitStretchEngine.hostTimeSeconds","sessionRoute":session.currentRoute.outputs.map{$0.portType.rawValue},
        "outputVolume":session.outputVolume,"originalPreferredIODuration":originalPreferredIO,
        "restoredPreferredIODuration":session.preferredIOBufferDuration,"actualIODurationAfterRestore":session.ioBufferDuration,"observations":records]
      if let data=try? JSONSerialization.data(withJSONObject:report,options:.sortedKeys) {
        let attachment=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");attachment.name="Explicit-production-wrapper-lifecycle.json";attachment.lifetime = .keepAlways;add(attachment)
      }
    }
    let roots=[Bundle.main.bundleURL.appendingPathComponent("Frameworks/App.framework/flutter_assets"),Bundle.main.bundleURL.appendingPathComponent("flutter_assets")]
    let resources=try XCTUnwrap(roots.first{FileManager.default.fileExists(atPath:$0.appendingPathComponent("assets/live_tap_manifest.json").path)})
    let mix=FlockMixerLevels(master:0,electronics:0.177505,primers:0.25,cantamus:0.276993,metronome:0,reference:0,strings:0)
    let identity=FlockPhoneIdentity(deviceID:"native-wrapper-test",seatID:"r1c1",slot:1)
    try renderer!.configure(FlockAssignment(identity:identity,primerLane:"alto_l1",primerBank:"normal",electronicsRoute:"left",contentManifestSHA256:FlockTimelineContract.contentManifestSHA256,mix:mix,lightsEnabled:false))
    func sample(_ phase:String,retain:Bool=true) throws -> (PhoneRenderSample,[String:Any]) {
      let before=LTExplicitStretchEngine.hostTimeSeconds(),value=renderer!.sample(),after=LTExplicitStretchEngine.hostTimeSeconds()
      let raw=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(try XCTUnwrap(value.callbackEvidenceJSON).utf8)) as? [String:Any])
      if let request=(raw["readRequestedAtSeconds"] as? NSNumber)?.doubleValue {
        XCTAssertGreaterThanOrEqual(request,before);XCTAssertLessThanOrEqual(request,after)
      }
      if retain {
        var record=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as? [String:Any])
        record["testPhase"]=phase;record["hostBeforeSeconds"]=before;record["hostAfterSeconds"]=after;records.append(record)
      }
      return(value,raw)
    }
    func prepare(_ phase:String) throws {
      try renderer!.prepare(resources:resources,reservation:renderer!.reservation())
      let (value,_)=try sample(phase)
      XCTAssertFalse(value.stopped,value.reason);XCTAssertFalse(value.sourceSeconds.isEmpty)
      XCTAssertEqual(Set(value.preparedComponents),Set(["electronics","primers","cantamus"]))
      let uncertainty=try XCTUnwrap(value.readyNativeUncertainty(at:LTExplicitStretchEngine.hostTimeSeconds()))
      XCTAssertLessThanOrEqual(uncertainty,0.010)
      XCTAssertEqual(session.sampleRate,48_000);XCTAssertEqual(Int((session.ioBufferDuration*48_000).rounded()),256)
    }
    func confirmedStop(_ phase:String) async throws {
      app.suspendPerformance()
      let until=LTExplicitStretchEngine.hostTimeSeconds()+0.25
      var observed=false
      while LTExplicitStretchEngine.hostTimeSeconds()<until {
        let (value,raw)=try sample(phase)
        if value.stopped,raw["valid"] as? Bool == true,raw["controlStopped"] as? Bool == true,
           raw["renderingSource"] as? Bool == false,
           let generation=(raw["controlGeneration"] as? NSNumber)?.uint64Value,
           let stopped=(raw["observedStoppedGeneration"] as? NSNumber)?.uint64Value,generation>0,generation==stopped,
           (raw["zeroOutputBuffers"] as? NSNumber)?.uint64Value ?? 0 > 0 {
          XCTAssertNil(value.readyNativeUncertainty(at:LTExplicitStretchEngine.hostTimeSeconds()));observed=true;break
        }
        try await Task.sleep(nanoseconds:1_000_000)
      }
      XCTAssertTrue(observed,"STOP requires coherent actual callback-observed generation and zero-output proof")
    }
    try prepare("first-arm")
    let start=LTExplicitStretchEngine.hostTimeSeconds()+0.3,deadline=start+20
    try renderer!.renew(lease:start+0.35,originalDeadline:deadline);try renderer!.schedule(sourceZeroAt:start,rate:1)
    var changed=false,validReady=0,missingReady=0,unique=Set<UInt64>(),firstSource:Double?,lastSource=0.0,maxPeak=0.0,lastRetained=0.0,lastLogged=0.0
    while LTExplicitStretchEngine.hostTimeSeconds()<start+15 {
      let now=LTExplicitStretchEngine.hostTimeSeconds(),retain=now-lastRetained>=0.050
      let (value,raw)=try sample("playing",retain:retain);if retain{lastRetained=now}
      if value.stopped {
        var failed=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as? [String:Any])
        failed["testPhase"]="unexpected-stop";records.append(failed)
        XCTFail(value.reason);break
      }
      try renderer!.renew(lease:min(now+0.65,deadline),originalDeadline:deadline)
      if !changed,now>=start+4.92 {try renderer!.enqueue(rate:FlockTimelineContract.maximumRate,at:start+5);changed=true}
      if let uncertainty=value.readyNativeUncertainty(at:LTExplicitStretchEngine.hostTimeSeconds()) {XCTAssertLessThanOrEqual(uncertainty,0.010);validReady += 1}
      else {
        missingReady += 1
        var missing=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as? [String:Any])
        missing["testPhase"]="missing-ready-during-playing";records.append(missing)
      }
      if value.nativePlaying.contains(true),let source=value.sourceSeconds.first {unique.insert(value.observationSequence);if firstSource==nil{firstSource=source};lastSource=source}
      maxPeak=max(maxPeak,(raw["maximumReturnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0)
      if now-lastLogged>=1 {try logTapSample(value);lastLogged=now}
      try await Task.sleep(nanoseconds:10_000_000)
    }
    XCTAssertTrue(changed);XCTAssertGreaterThan(validReady,0);XCTAssertEqual(missingReady,0,"Every live readiness request must retain qualified current evidence");XCTAssertGreaterThan(unique.count,1)
    XCTAssertGreaterThan(lastSource,try XCTUnwrap(firstSource));XCTAssertGreaterThan(maxPeak,0);XCTAssertLessThanOrEqual(maxPeak,1)
    records.append(["testPhase":"playing-readiness-counts","validReadyRequests":validReady,"missingReadyRequests":missingReady])
    try await confirmedStop("first-stop")
    XCTAssertThrowsError(try renderer!.schedule(sourceZeroAt:LTExplicitStretchEngine.hostTimeSeconds()+0.3,rate:1))
    try prepare("cancel-arm")
    let cancelledStart=LTExplicitStretchEngine.hostTimeSeconds()+0.3,cancelDeadline=cancelledStart+3
    try renderer!.renew(lease:cancelledStart+0.35,originalDeadline:cancelDeadline);try renderer!.schedule(sourceZeroAt:cancelledStart,rate:1)
    try await confirmedStop("future-cancel")
    try await Task.sleep(nanoseconds:350_000_000)
    let (cancelled,cancelRaw)=try sample("cancelled-start-past")
    XCTAssertTrue(cancelled.stopped);XCTAssertEqual((cancelRaw["sourceFrames"] as? NSNumber)?.uint64Value,0)
    try prepare("restart-arm")
    let restart=LTExplicitStretchEngine.hostTimeSeconds()+0.3,restartDeadline=restart+3
    try renderer!.renew(lease:restart+0.65,originalDeadline:restartDeadline);try renderer!.schedule(sourceZeroAt:restart,rate:1)
    var restarted=false
    while LTExplicitStretchEngine.hostTimeSeconds()<restart+0.4 {
      let (value,raw)=try sample("restarted")
      if value.stopped {XCTFail(value.reason);break}
      if value.nativePlaying.contains(true),(raw["returnedPreMasterPeak"] as? NSNumber)?.doubleValue ?? 0 > 0,
         value.sourceSeconds.first ?? 0 > 0 {restarted=true;break}
      try await Task.sleep(nanoseconds:10_000_000)
    }
    XCTAssertTrue(restarted,"Fresh ARM must produce actual nonzero advancing output")
    try await confirmedStop("restart-stop")
  }
  func testExplicitKnownNonzeroStopGate() {
    let evidence=LTExplicitStretchEngine.testFinalBufferGate()
    for key in ["stopBeforeRenderZeros","generationFlipAfterRenderZeros","expiredLeaseZeros"] {XCTAssertEqual(evidence[key] as? Bool,true)}
  }
  @MainActor func testExplicitMarkerNormal() async throws {try await runExplicitMarkerCapture(tag:"normal",initialRate:1,variablePlan:false)}
  @MainActor func testExplicitMarkerMaximum() async throws {try await runExplicitMarkerCapture(tag:"maximum",initialRate:FlockTimelineContract.maximumRate,variablePlan:false)}
  @MainActor func testExplicitMarkerMinimum() async throws {try await runExplicitMarkerCapture(tag:"minimum",initialRate:FlockTimelineContract.minimumRate,variablePlan:false,captureFrames:2_304_000)}
  @MainActor func testExplicitMarkerVariable() async throws {try await runExplicitMarkerCapture(tag:"variable",initialRate:1,variablePlan:true)}
  @MainActor func testExplicitMarkerCancelledStart() async throws {try await runExplicitMarkerCapture(tag:"cancelled-start",initialRate:1,variablePlan:false,cancelled:true)}
  @MainActor func testExplicitMarkerStopDuringNonzeroPlayback() async throws {try await runExplicitMarkerCapture(tag:"stop-during-nonzero",initialRate:1,variablePlan:false,stopDuringPlayback:true)}
  @MainActor func testExplicitMarkerLongMaximum() async throws {
    try await runExplicitMarkerCapture(tag:"long-maximum",initialRate:FlockTimelineContract.maximumRate,variablePlan:false,
      fixtureName:"markers-long-48k-mono-float32",fixtureVersion:"marker-fixture-v3-long",expectedSHA256:"3f7c7ca42786cb04b79fcee7ca7974ad282e6ecbf6dc4d8ba514fdceddc7e0b8",expectedFrames:5_760_000,captureFrames:6_144_000)
  }
  @MainActor func testExplicitOriginalThreeFullTail() async throws {
    try await runExplicitMarkerCapture(tag:"original-three-full-tail",initialRate:FlockTimelineContract.maximumRate,variablePlan:false,expectedFrames:21_208_534,originalPiece:true)
  }
  @MainActor func testCallbackMarkerRatePlan() async throws {try await runCallbackMarkerCapture(tag:"variable",initialRate:1,variablePlan:true)}
  @MainActor func testCallbackMarkerConstantNormal() async throws {try await runCallbackMarkerCapture(tag:"normal",initialRate:1,variablePlan:false)}
  @MainActor func testCallbackMarkerConstantMaximum() async throws {try await runCallbackMarkerCapture(tag:"maximum",initialRate:FlockTimelineContract.maximumRate,variablePlan:false)}
  @MainActor func testCallbackMarkerConstantMinimum() async throws {
    try await runCallbackMarkerCapture(tag:"minimum",initialRate:FlockTimelineContract.minimumRate,variablePlan:false,captureFrames:2_304_000)
  }
  @MainActor func testCallbackMarkerMinimumDrainCharacterization() async throws {
    try await runCallbackMarkerCapture(tag:"minimum-drain",initialRate:FlockTimelineContract.minimumRate,variablePlan:false,
      captureFrames:2_304_000,requiredActualIOFrames:1024,tailAuthoritySeconds:1.0)
  }
  @MainActor func testCallbackMarkerSmallQuantumMinimum() async throws {
    try await runCallbackMarkerCapture(tag:"small-minimum",initialRate:FlockTimelineContract.minimumRate,variablePlan:false,
      captureFrames:2_304_000,requestedIODuration:256.0/48_000,requiredActualIOFrames:256)
  }
  @MainActor func testCallbackMarkerSmallQuantumRatePlan() async throws {
    try await runCallbackMarkerCapture(tag:"small-variable",initialRate:1,variablePlan:true,
      requestedIODuration:256.0/48_000,requiredActualIOFrames:256)
  }
  @MainActor func testCallbackMarkerSmallQuantumLongMaximum() async throws {
    try await runCallbackMarkerCapture(tag:"small-long-maximum",initialRate:FlockTimelineContract.maximumRate,variablePlan:false,
      fixtureName:"markers-long-48k-mono-float32",fixtureVersion:"marker-fixture-v3-long",
      expectedSHA256:"3f7c7ca42786cb04b79fcee7ca7974ad282e6ecbf6dc4d8ba514fdceddc7e0b8",
      expectedFrames:5_760_000,captureFrames:6_144_000,requestedIODuration:256.0/48_000,requiredActualIOFrames:256)
  }
  @MainActor func testCallbackMarkerLongConstantMaximum() async throws {
    try await runCallbackMarkerCapture(tag:"long-maximum",initialRate:FlockTimelineContract.maximumRate,variablePlan:false,
      fixtureName:"markers-long-48k-mono-float32",fixtureVersion:"marker-fixture-v3-long",
      expectedSHA256:"3f7c7ca42786cb04b79fcee7ca7974ad282e6ecbf6dc4d8ba514fdceddc7e0b8",
      expectedFrames:5_760_000,captureFrames:6_144_000)
  }

}
