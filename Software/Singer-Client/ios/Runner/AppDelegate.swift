import Flutter
import UIKit
import AVFoundation
import CryptoKit
import Darwin

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterPluginRegistrant {
  private var consumedLiveTapOffers = Set<UUID>()
  private var liveTapOwnsOutput = false
  private var legacyBlackoutDiagnosticCount = 0
  private var liveTapEntryReady = false
  private var liveTapEntryGeneration: UInt64 = 0
  private var nativeBootstrapFinished = false
  private var bootstrapWaiters: [() -> Void] = []
  private var liveTapReceiver: PhoneReceiverEngine?
  private var liveTapRenderer = PhoneExplicitRenderer()
  private var liveTapChannel: FlutterMethodChannel?
  private weak var flutterController: FlutterViewController?
  private let primerAudio = PrimerAudioEngine()
  let electronicsAudio = ElectronicsClipEngine()
  private let speakerTest = SpeakerTestTone()
  // Preview owns separate players and gains; Flock remains the live authority.
  private let previewPrimerAudio = PrimerAudioEngine()
  private let previewElectronicsAudio = ElectronicsClipEngine()
  private var liveAudioOwnsOutput = false
  private var previewForeground = true

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Flutter 3.35's scene-compatible callback runs when Main.storyboard creates
    // its FlutterViewController. There is no app window at process launch.
    pluginRegistrant = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func register(with registry: FlutterPluginRegistry) {
    GeneratedPluginRegistrant.register(with: registry)
    guard let controller = registry as? FlutterViewController else {
      preconditionFailure("The scene storyboard must create a FlutterViewController")
    }
    configureNativeChannels(for: controller)
  }

  private func configureNativeChannels(for controller: FlutterViewController) {
    guard flutterController !== controller else { return }
    flutterController = controller
    electronicsAudio.attachFlutterController(controller)
    previewElectronicsAudio.attachFlutterController(controller)
    NotificationCenter.default.addObserver(self, selector: #selector(audioOutputChanged),
      name: AVAudioSession.routeChangeNotification, object: nil)

    let liveTapChannel = FlutterMethodChannel(name: "ai.keex.flashlights/liveTap", binaryMessenger: controller.binaryMessenger)
    self.liveTapChannel = liveTapChannel
    liveTapChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterError(code: "NO_CONTROLLER", message: nil, details: nil)); return }
      switch call.method {
      case "bootstrapComplete":
        self.nativeBootstrapFinished = true
        let waiting = self.bootstrapWaiters; self.bootstrapWaiters.removeAll()
        waiting.forEach { $0() }
        result(nil)
      case "enter":
        self.enterLiveTap { entry in
          switch entry {
          case .success: result(nil)
          case .failure: result(FlutterError(code: "LIVE_TAP_ENTRY_CANCELLED", message: "Live Tap entry cancelled; keep the app foregrounded and enter again", details: nil))
          }
        }
      case "offer":
        guard UIApplication.shared.applicationState == .active, self.nativeBootstrapFinished, self.liveTapOwnsOutput, self.liveTapEntryReady, let args = call.arguments as? [String: Any],
              let dartGeneration = args["generation"] as? Int,
              let host = args["host"] as? String, let offer = args["offer"] as? [String: Any] else {
          result(FlutterError(code: "INVALID_OFFER", message: "Enter Live Tap and use an admitted offer", details: nil)); return
        }
        do {
          let admission = try JSONDecoder().decode(FlockAdmissionOffer.self, from: JSONSerialization.data(withJSONObject: offer))
          try admission.validate()
          guard !self.consumedLiveTapOffers.contains(admission.offerID), self.consumedLiveTapOffers.count < 2048 else {
            throw PerformanceAudioOutput.failure("Offer already consumed; request a fresh session")
          }
          self.consumedLiveTapOffers.insert(admission.offerID)
          let renderer = try self.beginLiveTapRendererSession()
          let key = controller.lookupKey(forAsset: "assets/live_tap_manifest.json")
          let manifest = Bundle.main.bundleURL.appendingPathComponent(key)
          let resources = manifest.deletingLastPathComponent().deletingLastPathComponent()
          let receiver = PhoneReceiverEngine(renderer: renderer, resources: resources, admission: admission,
            clock: { LTExplicitStretchEngine.hostTimeSeconds() })
          let entryGeneration = self.liveTapEntryGeneration
          receiver.onStatus = { [weak self, weak receiver] status in
            guard let self, let receiver, self.liveTapReceiver === receiver,
                  self.liveTapEntryGeneration == entryGeneration else { return }
            self.liveTapChannel?.invokeMethod("status", arguments: ["generation": dartGeneration, "text": status])
          }
          receiver.onMonitor = { [weak self, weak receiver] observation in
            guard let self, let receiver, self.liveTapReceiver === receiver,
                  self.liveTapEntryGeneration == entryGeneration else { return }
            var event = observation
            event["generation"] = dartGeneration
            self.liveTapChannel?.invokeMethod("monitor", arguments: event)
          }
          self.liveTapReceiver = receiver
          receiver.connect(host: host)
          result(nil)
        } catch { result(FlutterError(code: "INVALID_OFFER", message: error.localizedDescription, details: nil)) }
      case "arm":
        guard self.liveTapOwnsOutput, self.liveTapEntryReady, let receiver = self.liveTapReceiver else { result(FlutterError(code: "NO_OFFER", message: "Assigned controller offer required", details: nil)); return }
        receiver.arm(); result(nil)
      case "mix":
        do {
          let levels = try JSONDecoder().decode(FlockMixerLevels.self, from: JSONSerialization.data(withJSONObject: call.arguments as Any))
          try self.liveTapRenderer.setMix(levels); result(true)
        } catch { result(FlutterError(code: "INVALID_MIX", message: error.localizedDescription, details: nil)) }
      case "stop":
        self.suspendPerformance()
        do { try self.verifyLiveTapBlackout(); result(nil) }
        catch { result(FlutterError(code: "BLACKOUT_UNVERIFIED", message: error.localizedDescription, details: nil)) }
      case "exit":
        self.liveTapReceiver?.close(); self.liveTapReceiver = nil
        self.suspendPerformance()
        do {
          try self.verifyLiveTapBlackout()
          self.liveTapOwnsOutput = false; self.liveTapEntryReady = false
          self.activatePerformance()
          result(nil)
        } catch { result(FlutterError(code: "BLACKOUT_UNVERIFIED", message: error.localizedDescription, details: nil)) }
      default: result(FlutterMethodNotImplemented)
      }
    }

    let torchChannel = FlutterMethodChannel(
      name: "ai.keex.flashlights/torch",
      binaryMessenger: controller.binaryMessenger
    )

    torchChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "NO_CONTROLLER", message: nil, details: nil))
        return
      }
      if call.method == "setTorchLevel" {
        // Keep the original scalar channel compatible. New callers attach only
        // a bounded local origin category; it never changes STOP handling.
        let request = call.arguments as? [String: Any]
        if let level = (call.arguments as? Double) ?? (request?["level"] as? Double) {
          if self.liveTapOwnsOutput {
            if level > 0 {
              result(FlutterError(code: "LIVE_TAP_OWNS_OUTPUT", message: "Legacy torch blocked during Live Tap", details: nil)); return
            }
            let requestedAt = LTExplicitStretchEngine.hostTimeSeconds()
            self.liveTapReceiver?.stop("Legacy blackout requested")
            self.liveTapRenderer.stop("Legacy blackout requested")
            self.recordLegacyBlackout(origin: request?["origin"] as? String, at: requestedAt)
          }
          do {
            try self.setTorchLevel(level: level)
            result(nil)
          } catch {
            result(FlutterError(code: "TORCH_ERROR", message: error.localizedDescription, details: nil))
          }
        } else {
          result(FlutterError(code: "BAD_ARGS", message: nil, details: nil))
        }
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    let clientChannel = FlutterMethodChannel(
      name: "ai.keex.flashlights/client",
      binaryMessenger: controller.binaryMessenger
    )
    clientChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "NO_CONTROLLER", message: nil, details: nil))
        return
      }
      switch call.method {
      case "requestCameraPermission":
        self.requestCameraPermission(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let audioChannel = FlutterMethodChannel(
      name: "ai.keex.flashlights/audio",
      binaryMessenger: controller.binaryMessenger
    )
    audioChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "NO_CONTROLLER", message: nil, details: nil))
        return
      }
      if self.liveTapOwnsOutput && ["forceSpeaker", "resetAudio"].contains(call.method) {
        result(FlutterError(code: "LIVE_TAP_OWNS_OUTPUT", message: "Stop and exit Live Tap before resetting the legacy audio session", details: nil)); return
      }
      switch call.method {
      case "forceSpeaker":
        do {
          try PerformanceAudioOutput.configure()
          result(PerformanceAudioOutput.diagnostics())
        } catch {
          result(FlutterError(code: "OUTPUT_UNAVAILABLE", message: error.localizedDescription, details: nil))
        }
      case "resetAudio":
        self.resetAudio()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let audioNativeChannel = FlutterMethodChannel(
      name: "ai.keex.flashlights/audioNative",
      binaryMessenger: controller.binaryMessenger
    )
    audioNativeChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "NO_CONTROLLER", message: nil, details: nil))
        return
      }
      let isPreview = call.method.hasPrefix("preview/")
      let method = isPreview ? String(call.method.dropFirst(8)) : call.method
      if self.liveTapOwnsOutput && ["initializePrimerLibrary", "initializeElectronicsLibrary", "playPrimerTone", "playEventClip", "playTestTone", "prepareElectronicsWindow"].contains(method) {
        result(FlutterError(code: "LIVE_TAP_OWNS_OUTPUT", message: "Legacy playback blocked during Live Tap", details: nil)); return
      }
      if isPreview && !["initializePrimerLibrary", "initializeElectronicsLibrary", "prepareElectronicsWindow",
          "setPerformanceMix", "playPrimerTone", "playEventClip", "stopPrimerTone"].contains(method) {
        result(FlutterMethodNotImplemented); return
      }
      if isPreview && method != "stopPrimerTone" &&
          (self.liveAudioOwnsOutput || !self.previewForeground) {
        result(FlutterError(code: "PREVIEW_BLOCKED", message: "Live control owns this phone", details: nil)); return
      }
      let preparesStandby = method == "prepareElectronicsWindow" &&
          (call.arguments as? [String: Any])?["standby"] as? Bool == true
      if !isPreview && !preparesStandby && ["prepareElectronicsWindow", "playPrimerTone", "playEventClip", "playTestTone"].contains(method) {
        self.liveAudioOwnsOutput = true
        self.previewPrimerAudio.stopAll()
        self.previewElectronicsAudio.stopAll()
      }
      let primerAudio = isPreview ? self.previewPrimerAudio : self.primerAudio
      let electronicsAudio = isPreview ? self.previewElectronicsAudio : self.electronicsAudio
      switch method {
      case "initializePrimerLibrary":
        guard
          let args = call.arguments as? [String: Any],
          let assets = args["assets"] as? [String]
        else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected assets", details: nil))
          return
        }
        let canonical = args["canonical"] as? [String] ?? []
        let manifest: [(asset: String, canonical: String)] = assets.enumerated().map { index, asset in
          let provided = index < canonical.count ? canonical[index] : nil
          let resolved = (provided?.isEmpty ?? true)
            ? PrimerAudioEngine.canonicalFileName(from: asset)
            : provided!
          return (asset: asset, canonical: resolved)
        }

        primerAudio.initialize(with: controller, manifest: manifest) { initResult in
          switch initResult {
          case .success(let payload):
            result(payload.merging(PerformanceAudioOutput.diagnostics()) { _, new in new })
          case .failure(let error):
            result(FlutterError(code: "INIT_FAILED", message: error.localizedDescription, details: nil))
          }
        }
      case "initializeElectronicsLibrary":
        guard
          let args = call.arguments as? [String: Any],
          let assets = args["assets"] as? [String]
        else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected electronics assets", details: nil))
          return
        }

        electronicsAudio.initialize(with: controller, assetKeys: assets,
          hashes: args["hashes"] as? [String: String] ?? args["assetHashes"] as? [String: String] ?? [:]) { initResult in
          switch initResult {
          case .success(let payload):
            result(payload.merging(PerformanceAudioOutput.diagnostics()) { _, new in new })
          case .failure(let error):
            result(FlutterError(code: "INIT_FAILED", message: error.localizedDescription, details: nil))
          }
        }
      case "prepareElectronicsWindow":
        guard let args = call.arguments as? [String: Any], let assets = args["assets"] as? [String] else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected window assets", details: nil))
          return
        }
        electronicsAudio.prepareWindow(assets) { payload in
          result(payload.merging(PerformanceAudioOutput.diagnostics()) { _, new in new })
        }
      case "setPerformanceMix":
        guard let args = call.arguments as? [String: Any],
              let master = args["master"] as? Double,
              let electronics = args["electronics"] as? Double,
              let primers = args["primers"] as? Double,
              [master, electronics, primers].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
          result(FlutterError(code: "INVALID_MIX", message: "Invalid mix levels", details: nil)); return
        }
        primerAudio.setMixGain(master * primers)
        electronicsAudio.setComponentMix([
          "electronics": master * electronics,
          "cantamus": master * ((args["cantamus"] as? Double) ?? 0),
          "metronome": master * ((args["metronome"] as? Double) ?? 0),
          "strings": master * ((args["strings"] as? Double) ?? 0),
          "reference": master * ((args["reference"] as? Double) ?? 0)])
        result(true)
      case "playPrimerTone":
        guard
          let args = call.arguments as? [String: Any],
          let fileName = args["fileName"] as? String
        else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected fileName", details: nil))
          return
        }
        let volume = (args["volume"] as? Double) ?? 1.0
        primerAudio.playAsync(canonicalName: fileName, gain: volume, delay: (args["delaySeconds"] as? Double) ?? 0, offsetSeconds: (args["offsetSeconds"] as? Double) ?? 0) { payload in
          result(payload)
        }
      case "playEventClip":
        guard
          let args = call.arguments as? [String: Any],
          let assetKey = args["assetKey"] as? String
        else {
          result(FlutterError(code: "INVALID_ARGUMENTS", message: "Expected assetKey", details: nil))
          return
        }
        let volume = (args["volume"] as? Double) ?? 1.0
        let startDelayMs = (args["startDelayMs"] as? Double) ?? 0
        let requestedStartAtMs = args["requestedStartAtMs"] as? Double
        electronicsAudio.playAsync(
          assetKey: assetKey,
          gain: volume,
          startDelayMs: startDelayMs,
          requestedStartAtMs: requestedStartAtMs,
          offsetSeconds: (args["offsetSeconds"] as? Double) ?? 0,
          fadeInSeconds: (args["fadeInSeconds"] as? Double) ?? 0
        ) { payload in
          result(payload.merging(PerformanceAudioOutput.diagnostics()) { _, new in new })
        }
      case "playTestTone":
        let args = call.arguments as? [String: Any] ?? [:]
        result(self.speakerTest.play(volume: args["volume"] as? Double ?? 0.15,
          durationMs: args["durationMs"] as? Int ?? 500))
      case "stopPrimerTone":
        if !isPreview { self.speakerTest.stop() }
        let group = DispatchGroup()
        group.enter(); primerAudio.stopAll { group.leave() }
        group.enter(); electronicsAudio.stopAll { group.leave() }
        group.notify(queue: .main) {
          if !isPreview { self.liveAudioOwnsOutput = false }
          result(nil)
        }
      case "outputDiagnostics":
        result(PerformanceAudioOutput.diagnostics())
      case "diagnostics":
        // A preparing decoder must never block the platform thread that accepts STOP.
        DispatchQueue.global(qos: .userInitiated).async {
          var payload = primerAudio.diagnosticsPayload()
          payload.merge(electronicsAudio.diagnosticsPayload()) { _, new in new }
          DispatchQueue.main.async {
            result(payload.merging(PerformanceAudioOutput.diagnostics()) { _, new in new })
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

  }

  private func recordLegacyBlackout(origin: String?, at requestedAt: Double) {
    guard legacyBlackoutDiagnosticCount < 32 else { return }
    let allowed: Set<String> = [
      "legacy-light-output", "controller-blackout", "manual-torch",
      "stop:Entering Live Tap", "stop:new session", "stop:device assignment changed",
      "stop:physical seat assignment changed", "stop:seat changed", "stop:watchdog timeout",
      "stop:app left foreground", "stop:listener stopped", "stop:panic/all-stop",
      "stop:audio/stop", "stop:rehearsal stop", "stop:rehearsal end",
      "stop:Clock freshness expired; revalidation required",
      "stop:Clock discontinuity; revalidation required", "stop:audio output failed",
      "stop:rehearsal output failure", "stop:phone output readiness lost",
      "stop:other local output stop"
    ]
    let category = origin.map { allowed.contains($0) ? $0 : "unclassified-local-origin" } ?? "legacy-scalar"
    legacyBlackoutDiagnosticCount += 1
    let payload: [String: Any] = ["origin": category, "nativeHostSeconds": requestedAt,
                                  "observation": legacyBlackoutDiagnosticCount]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
      print("LIVE_TAP_LEGACY_BLACKOUT " + String(decoding: data, as: UTF8.self))
    }
  }

  private func verifyLiveTapBlackout() throws {
    let sample = liveTapRenderer.sample()
    guard sample.stopped, !sample.reason.contains("torch blackout unverified"),
          AVCaptureDevice.default(for: .video)?.torchMode != .on else {
      throw PerformanceAudioOutput.failure("Could not verify torch off. Live Tap remains exclusive; ask the operator for help.")
    }
  }

  /// Read-only admission state for local lifecycle validation. No identities,
  /// network payloads, ownership or playback state are changed by this query.
  func localLiveTapAdmissionStatus(completion: @escaping (Result<[String: Any], Error>) -> Void) {
    guard nativeBootstrapFinished, let channel = liveTapChannel else {
      completion(.failure(PerformanceAudioOutput.failure("Performer interface is still starting"))); return
    }
    channel.invokeMethod("localAdmissionStatus", arguments: nil) { reply in
      if let error = reply as? FlutterError {
        completion(.failure(PerformanceAudioOutput.failure(error.message ?? "Local admission status unavailable"))); return
      }
      guard let status = reply as? [String: Any], status["readyForLocalLifecycle"] is Bool else {
        completion(.failure(PerformanceAudioOutput.failure("Local admission status unavailable"))); return
      }
      completion(.success(status))
    }
  }

  /// Request the same Dart ownership and awaited legacy-output handover used
  /// by the performer's local Enter Live Tap action. Never set ownership flags
  /// on behalf of Dart or bypass its pending STOP work.
  func enterLiveTapViaPerformer(completion: @escaping (Result<[String: Any], Error>) -> Void) {
    guard nativeBootstrapFinished, let channel = liveTapChannel else {
      completion(.failure(PerformanceAudioOutput.failure("Performer interface is still starting"))); return
    }
    channel.invokeMethod("requestLocalEntry", arguments: nil) { [weak self] reply in
      if let error = reply as? FlutterError {
        completion(.failure(PerformanceAudioOutput.failure(error.message ?? "Local Live Tap entry failed"))); return
      }
      guard let self, let evidence = reply as? [String: Any], evidence["ownsOutput"] as? Bool == true,
            self.liveTapOwnsOutput, self.liveTapEntryReady else {
        completion(.failure(PerformanceAudioOutput.failure("Performer Live Tap entry did not complete"))); return
      }
      completion(.success(evidence))
    }
  }

  /// Shared production session factory. A fresh local session cannot bypass
  /// exclusive output entry or reuse the previous renderer's STOP generation.
  func beginLiveTapRendererSession() throws -> PhoneExplicitRenderer {
    guard liveTapOwnsOutput, liveTapEntryReady else {
      throw PerformanceAudioOutput.failure("Enter Live Tap before preparing phone audio")
    }
    liveTapReceiver?.close(); liveTapReceiver = nil
    liveTapRenderer.stop("Replacing receiver")
    let renderer = PhoneExplicitRenderer()
    liveTapRenderer = renderer
    return renderer
  }

  /// The actual native mode-entry seam, also used by explicit hosted tests.
  /// Claim before cancellation, reject late bootstrap, and wait for each legacy
  /// queue to finish stopping before a Live Tap renderer may prepare.
  func whenNativeBootstrapFinished(_ completion: @escaping () -> Void) {
    if nativeBootstrapFinished { completion() } else { bootstrapWaiters.append(completion) }
  }

  func enterLiveTap(completion: @escaping (Result<Void, Error>) -> Void) {
    // Refuse ownership before touching any fixed-tempo or preview output if
    // this product has no bundled Live Tap package.
    guard let controller = flutterController,
          FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent(
            controller.lookupKey(forAsset: "assets/live_tap_manifest.json")).path) else {
      completion(.failure(PerformanceAudioOutput.failure("Live Tap is not included in this build"))); return
    }
    guard nativeBootstrapFinished, UIApplication.shared.applicationState == .active else {
      completion(.failure(PerformanceAudioOutput.failure("Keep the app foregrounded until startup finishes"))); return
    }
    liveTapOwnsOutput = true; liveTapEntryReady = false
    suspendPerformance()
    let entry = liveTapEntryGeneration
    let draining = DispatchGroup()
    for stop in [primerAudio.stopAll, electronicsAudio.stopAll,
                 previewPrimerAudio.stopAll, previewElectronicsAudio.stopAll] {
      draining.enter()
      stop { draining.leave() }
    }
    draining.notify(queue: .main) { [weak self] in
      guard let self, UIApplication.shared.applicationState == .active, self.liveTapOwnsOutput, entry == self.liveTapEntryGeneration else {
        completion(.failure(PerformanceAudioOutput.failure("Live Tap entry cancelled"))); return
      }
      self.liveTapEntryReady = true
      completion(.success(()))
    }
  }

  func suspendPerformance() {
    liveTapEntryGeneration &+= 1
    liveTapEntryReady = false
    liveTapReceiver?.close(); liveTapReceiver = nil
    liveTapRenderer.stop("Scene suspended or output stopped")
    previewForeground = false
    previewPrimerAudio.handleAppWillResignActive()
    previewElectronicsAudio.handleAppWillResignActive()
    speakerTest.stop()
    try? setTorchLevel(level: 0)
    primerAudio.handleAppWillResignActive()
    electronicsAudio.handleAppWillResignActive()
  }

  func activatePerformance() {
    guard !liveTapOwnsOutput else { return }
    previewForeground = true
    previewPrimerAudio.handleAppDidBecomeActive()
    previewElectronicsAudio.handleAppDidBecomeActive()
    primerAudio.handleAppDidBecomeActive()
    electronicsAudio.handleAppDidBecomeActive()
  }

  @objc private func audioOutputChanged() {
    if PerformanceAudioOutput.diagnostics()["outputReady"] as? Bool != true {
      liveTapReceiver?.stop("Audio route changed")
      primerAudio.stopAll()
      electronicsAudio.stopAll()
      previewPrimerAudio.stopAll()
      previewElectronicsAudio.stopAll()
      DispatchQueue.main.async { self.speakerTest.stop() }
    }
  }

  private func setTorchLevel(level: Double) throws {
    guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
      throw PerformanceAudioOutput.failure("This device has no torch")
    }
    guard level <= 0 || (device.isTorchAvailable &&
      AVCaptureDevice.authorizationStatus(for: .video) == .authorized) else {
      throw PerformanceAudioOutput.failure("Torch permission or availability is missing")
    }
    try device.lockForConfiguration()
    defer { device.unlockForConfiguration() }
    if level <= 0 {
      device.torchMode = .off
    } else {
      try device.setTorchModeOn(level: min(Float(max(level, 0.01)), AVCaptureDevice.maxAvailableTorchLevel))
    }
  }

  private func resetAudio() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setActive(false, options: [.notifyOthersOnDeactivation])
    } catch {
      NSLog("Audio session reset error: \(error)")
    }
  }

  private func requestCameraPermission(result: @escaping FlutterResult) {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      result(true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async {
          result(granted)
        }
      }
    case .denied, .restricted:
      result(false)
    @unknown default:
      result(false)
    }
  }

}

private final class PrimerAudioEngine: NSObject, AVAudioPlayerDelegate {
  private let playbackBridgeQueue = DispatchQueue(label: "ai.keex.flashlights.primer-bridge", qos: .userInitiated)
  private struct PrimerSound {
    let data: Data
    let duration: TimeInterval
    let byteCount: Int
  }

  private let queue = DispatchQueue(
    label: "ai.keex.flashlights.primer-audio",
    qos: .userInitiated
  )
  private weak var flutterController: FlutterViewController?

  private var sounds: [String: PrimerSound] = [:]
  private var idlePlayers: [String: [AVAudioPlayer]] = [:]
  private var activePlayers: [ObjectIdentifier: AVAudioPlayer] = [:]
  private var mixGain: Double = 1
  private var voiceGains: [ObjectIdentifier: Double] = [:]
  func setMixGain(_ value: Double) {
    queue.sync {
      mixGain = value
      voiceGains = voiceGains.filter { activePlayers[$0.key] != nil }
      for (id, player) in activePlayers {
        player.volume = Float((voiceGains[id] ?? 1) * mixGain)
      }
    }
  }
  private var playerCanonical: [ObjectIdentifier: String] = [:]
  private var currentCanonical: String?
  private var lastCanonical: String?
  private var lastPlaybackStartedAtMs: Double = 0
  private var initialised = false
  private var totalBufferDuration: TimeInterval = 0
  private var totalBufferBytes: Int = 0
  private var lastInitialisationMs: Double = 0
  private var requestedAssets: Int = 0
  private var requestedKeys: [String] = []
  private var loadedKeys: [String] = []
  private let generation = PlaybackGeneration()
  private var lastPlaybackError: String?
  private var lastFailures: [[String: Any]] = []
  private var currentStatus: String = "failed"
  private var sessionConfigured = false

  override init() {
    super.init()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleSessionInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  func initialize(
    with controller: FlutterViewController,
    manifest: [(asset: String, canonical: String)],
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    let ticket = generation.current
    queue.async {
      if self.initialised && self.requestedKeys == manifest.map({ $0.asset }) {
        let payload = self.diagnosticsPayloadLocked()
        DispatchQueue.main.async {
          completion(.success(payload))
        }
        return
      }

      self.flutterController = controller

      do {
        let startWall = Date()
        try self.configureSession()
        self.stopActivePlayersLocked()
        self.sounds.removeAll(keepingCapacity: true)
        self.idlePlayers.removeAll(keepingCapacity: true)
        self.activePlayers.removeAll(keepingCapacity: true)
        self.playerCanonical.removeAll(keepingCapacity: true)
        self.currentCanonical = nil
        self.lastCanonical = nil
        self.lastPlaybackStartedAtMs = 0
        self.totalBufferDuration = 0
        self.totalBufferBytes = 0
        self.requestedAssets = manifest.count
        self.requestedKeys = manifest.map { $0.asset }
        self.loadedKeys = []
        self.lastFailures = []
        self.currentStatus = "failed"

        var loaded = 0
        for entry in manifest {
          guard ticket == self.generation.current else { break }
          let assetKey = entry.asset
          var canonical = entry.canonical
          if canonical.isEmpty {
            canonical = PrimerAudioEngine.canonicalFileName(from: assetKey)
          }
          guard !canonical.isEmpty else {
            self.lastFailures.append(["asset": assetKey, "reason": "Empty asset key"])
            continue
          }

          guard let url = self.locateAssetURL(assetKey: assetKey, canonical: canonical) else {
            self.lastFailures.append([
              "asset": assetKey,
              "canonical": canonical,
              "reason": "Asset not found"
            ])
            continue
          }

          do {
            let sound = try self.loadSound(from: url)
            self.sounds[canonical] = sound
            self.totalBufferDuration += sound.duration
            self.totalBufferBytes += sound.byteCount

            let player = try self.makePlayer(for: canonical, sound: sound)
            self.enqueueIdle(player, canonical: canonical)
            loaded += 1
            self.loadedKeys.append(assetKey)
          } catch {
            self.lastFailures.append([
              "asset": assetKey,
              "canonical": canonical,
              "reason": "\(error)"
            ])
            NSLog("[PrimerAudioEngine] Failed to load primer \(canonical): \(error)")
          }
        }

        let status: String
        if ticket != self.generation.current {
          self.stopActivePlayersLocked()
          self.sounds.removeAll()
          self.idlePlayers.removeAll()
          self.loadedKeys = []
          status = "failed"
        } else if manifest.isEmpty {
          status = "ready"
        } else if loaded == 0 {
          status = "failed"
        } else if self.lastFailures.isEmpty {
          status = "ready"
        } else {
          status = "partial"
        }

        self.initialised = status == "ready"
        self.currentStatus = status
        self.lastInitialisationMs = Date().timeIntervalSince(startWall) * 1000.0

        var payload = self.diagnosticsPayloadLocked()
        payload["count"] = loaded
        payload["requested"] = manifest.count
        payload["failed"] = self.lastFailures
        payload["failedCount"] = self.lastFailures.count
        payload["status"] = status
        DispatchQueue.main.async {
          completion(.success(payload))
        }
      } catch {
        self.initialised = false
        self.currentStatus = "failed"
        self.sessionConfigured = false
        DispatchQueue.main.async {
          completion(.failure(error))
        }
      }
    }
  }

  func handleAppWillResignActive() {
    generation.cancel()
    queue.async {
      self.sessionConfigured = false
      self.stopActivePlayersLocked()
    }
  }

  func handleAppDidBecomeActive() {
    queue.async {
      do {
        try self.configureSession()
        self.stopActivePlayersLocked()
        self.preparePlayersLocked()
      } catch {
        NSLog("[PrimerAudioEngine] Failed to reactivate audio session: \(error)")
      }
    }
  }

  func playAsync(canonicalName: String, gain: Double, delay: Double = 0, offsetSeconds: Double = 0, completion: @escaping ([String: Any]) -> Void) {
    let ticket = generation.current
    let deadline = delay > 0 ? ProcessInfo.processInfo.systemUptime + delay : nil
    playbackBridgeQueue.async {
      let payload = self.play(canonicalName: canonicalName, gain: gain, generationTicket: ticket, deadline: deadline, offsetSeconds: offsetSeconds)
      DispatchQueue.main.async { completion(payload) }
    }
  }

  func play(canonicalName: String, gain: Double, generationTicket: Int? = nil, deadline: Double? = nil, offsetSeconds: Double = 0) -> [String: Any] {
    let ticket = generationTicket ?? generation.current
    return queue.sync {
      let canonical = PrimerAudioEngine.canonicalFileName(from: canonicalName)
      do {
        guard ticket == generation.current, initialised, sounds[canonical] != nil else {
          throw PerformanceAudioOutput.failure("Primer library is not ready or playback was cancelled")
        }
        guard activePlayers.count < 24 else {
          throw PerformanceAudioOutput.failure("Primer voice limit reached")
        }
        try PerformanceAudioOutput.requireSpeaker()
        let player = try dequeuePlayer(for: canonical)
        let identifier = ObjectIdentifier(player)
        activePlayers[identifier] = player
        playerCanonical[identifier] = canonical
        guard offsetSeconds.isFinite, offsetSeconds >= 0, offsetSeconds < player.duration else {
          throw PerformanceAudioOutput.failure("Invalid primer sample offset")
        }
        player.currentTime = offsetSeconds
        voiceGains[ObjectIdentifier(player)] = max(0, min(gain, 1))
        player.volume = Float(max(0, min(gain, 1)) * mixGain)
        let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime }
        if let remaining, remaining <= 0 {
          stopActivePlayersLocked()
          throw PerformanceAudioOutput.failure("Primer scheduling deadline missed")
        }
        let started = ticket == generation.current && (remaining.map { player.play(atTime: player.deviceCurrentTime + $0) } ?? player.play())
        guard started else {
          stopActivePlayersLocked()
          throw PerformanceAudioOutput.failure("Primer start failed or was cancelled")
        }
        currentCanonical = canonical
        lastCanonical = canonical
        lastPlaybackStartedAtMs = Date().timeIntervalSince1970 * 1000
        lastPlaybackError = nil
        return ["mode": deadline == nil ? "immediate" : "scheduled", "assetKey": canonical]
      } catch {
        lastPlaybackError = error.localizedDescription
        return ["mode": "failed", "error": error.localizedDescription]
      }
    }
  }

  func stopAll(completion: (() -> Void)? = nil) {
    generation.cancel()
    queue.async {
      self.stopActivePlayersLocked()
      self.lastCanonical = nil
      self.lastPlaybackStartedAtMs = 0

      for (_, players) in self.idlePlayers {
        for player in players {
          player.stop()
          player.currentTime = 0
        }
      }
      if let completion { DispatchQueue.main.async(execute: completion) }
    }
  }

  func diagnosticsPayload() -> [String: Any] {
    var payload: [String: Any] = [:]
    queue.sync {
      payload = self.diagnosticsPayloadLocked()
    }
    return payload
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    queue.async {
      let identifier = ObjectIdentifier(player)
      guard self.activePlayers.removeValue(forKey: identifier) != nil else { return }
      let canonical = self.playerCanonical[identifier] ?? ""
      player.currentTime = 0
      player.prepareToPlay()
      if !canonical.isEmpty {
        self.enqueueIdle(player, canonical: canonical)
      }
      if self.activePlayers.isEmpty {
        self.currentCanonical = nil
      }
    }
  }

  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    queue.async {
      let identifier = ObjectIdentifier(player)
      let canonical = self.playerCanonical[identifier] ?? "unknown"
      self.activePlayers.removeValue(forKey: identifier)
      self.playerCanonical.removeValue(forKey: identifier)
      self.lastPlaybackError = error?.localizedDescription ?? "Primer decode error"
      self.initialised = false
      self.currentStatus = "failed"
      NSLog("[PrimerAudioEngine] Decode error for \(canonical): \(String(describing: error))")
      if self.activePlayers.isEmpty {
        self.currentCanonical = nil
      }
    }
  }

  private func diagnosticsPayloadLocked() -> [String: Any] {
    let idleCount = idlePlayers.values.reduce(0) { $0 + $1.count }
    var payload: [String: Any] = [
      "status": currentStatus,
      "primerStatus": currentStatus,
      "assets": loadedKeys.sorted(),
      "primerAssetKeys": loadedKeys.sorted(),
      "missing": requestedKeys.filter { !loadedKeys.contains($0) },
      "primerMissing": requestedKeys.filter { !loadedKeys.contains($0) },
      "count": loadedKeys.count,
      "lastPrimerError": lastPlaybackError ?? NSNull(),
      "initialised": initialised,
      "playersActive": activePlayers.count,
      "playersIdle": idleCount,
      "sounds": sounds.count,
      "bufferDurationSec": totalBufferDuration,
      "bufferBytes": totalBufferBytes,
      "initialiseDurationMs": lastInitialisationMs,
      "requested": requestedAssets,
      "failedCount": lastFailures.count,
      "currentCanonical": currentCanonical ?? NSNull(),
      "lastCanonical": lastCanonical ?? NSNull(),
      "lastPlaybackStartedAtMs": lastPlaybackStartedAtMs
    ]
    if !lastFailures.isEmpty {
      payload["failed"] = lastFailures
    }
    return payload
  }

  private func configureSession() throws {
    // AVAudioSession is thread safe. Never main.sync while Flutter waits on this queue.
    do {
      try PerformanceAudioOutput.configure()
      sessionConfigured = true
    } catch {
      sessionConfigured = false
      throw error
    }
  }

  private func preparePlayersLocked() {
    for player in idlePlayers.values.flatMap({ $0 }) {
      player.stop()
      player.currentTime = 0
      player.prepareToPlay()
    }
  }

  @objc private func handleSessionInterruption(_ notification: Notification) {
    guard
      let info = notification.userInfo,
      let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: typeValue)
    else { return }

    switch type {
    case .began:
      generation.cancel()
      queue.async {
        self.sessionConfigured = false
        self.stopActivePlayersLocked()
      }
    case .ended:
      let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
      let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
      queue.async {
        do {
          try self.configureSession()
          if options.contains(.shouldResume) {
            self.stopActivePlayersLocked()
          }
          self.preparePlayersLocked()
        } catch {
          NSLog("[PrimerAudioEngine] Interruption resume failed: \(error)")
        }
      }
    @unknown default:
      break
    }
  }

  private func loadSound(from url: URL) throws -> PrimerSound {
    let data = try Data(contentsOf: url)
    let probe = try AVAudioPlayer(data: data)
    return PrimerSound(
      data: data,
      duration: probe.duration,
      byteCount: data.count
    )
  }

  private func makePlayer(for canonical: String, sound: PrimerSound? = nil) throws -> AVAudioPlayer {
    let tone: PrimerSound
    if let sound {
      tone = sound
    } else if let stored = sounds[canonical] {
      tone = stored
    } else {
      throw NSError(
        domain: "ai.keex.flashlights",
        code: -5,
        userInfo: [NSLocalizedDescriptionKey: "No sound cached for \(canonical)"]
      )
    }

    let player = try AVAudioPlayer(data: tone.data)
    player.delegate = self
    player.numberOfLoops = 0
    player.currentTime = 0
    player.prepareToPlay()
    let identifier = ObjectIdentifier(player)
    playerCanonical[identifier] = canonical
    return player
  }

  private func dequeuePlayer(for canonical: String) throws -> AVAudioPlayer {
    if var players = idlePlayers[canonical], let player = players.popLast() {
      idlePlayers[canonical] = players
      playerCanonical[ObjectIdentifier(player)] = canonical
      return player
    }
    let player = try makePlayer(for: canonical)
    return player
  }

  private func enqueueIdle(_ player: AVAudioPlayer, canonical: String) {
    if !player.isPlaying {
      player.currentTime = 0
    }
    playerCanonical[ObjectIdentifier(player)] = canonical
    var players = idlePlayers[canonical, default: []]
    players.append(player)
    idlePlayers[canonical] = players
  }

  /// Stops any active players and returns them to the idle pool. Must be called on `queue`.
  private func stopActivePlayersLocked() {
    if activePlayers.isEmpty { return }
    for (identifier, player) in activePlayers {
      player.stop()
      player.currentTime = 0
      player.prepareToPlay()
      if let canonical = playerCanonical[identifier] {
        enqueueIdle(player, canonical: canonical)
      }
    }
    activePlayers.removeAll(keepingCapacity: true)
    currentCanonical = nil
  }

  private func locateAssetURL(assetKey: String, canonical: String) -> URL? {
    var candidates: [URL] = []
    func addCandidate(_ url: URL?) {
      guard let url else { return }
      candidates.append(url)
    }

    if let controller = flutterController {
      let lookupKey = controller.lookupKey(forAsset: assetKey)
      addCandidate(Bundle.main.bundleURL.appendingPathComponent(lookupKey))
      if let frameworks = Bundle.main.privateFrameworksURL?
        .appendingPathComponent("App.framework/flutter_assets") {
        addCandidate(frameworks.appendingPathComponent(lookupKey))
      }
    }

    if let frameworks = Bundle.main.privateFrameworksURL?
      .appendingPathComponent("App.framework/flutter_assets") {
      addCandidate(frameworks.appendingPathComponent(assetKey))
      addCandidate(frameworks.appendingPathComponent(canonical))
    }

    addCandidate(Bundle.main.bundleURL
      .appendingPathComponent("flutter_assets/\(assetKey)"))
    addCandidate(Bundle.main.bundleURL
      .appendingPathComponent("available-sounds/primerTones/\(canonical)"))

    let fm = FileManager.default
    var seen = Set<String>()
    for url in candidates {
      let path = url.path
      if seen.contains(path) { continue }
      seen.insert(path)
      if fm.fileExists(atPath: path) {
        return url
      }
    }
    NSLog("[PrimerAudioEngine] Asset not found for \(canonical) (asset: \(assetKey))")
    return nil
  }

  static func canonicalFileName(from raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let slash = trimmed.lastIndex(of: "/") {
      trimmed = String(trimmed[trimmed.index(after: slash)...])
    }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("short") {
      trimmed = "Short" + trimmed.dropFirst(5)
    } else if lower.hasPrefix("long") {
      trimmed = "Long" + trimmed.dropFirst(4)
    }
    if !trimmed.lowercased().hasSuffix(".mp3") {
      trimmed += ".mp3"
    }
    return trimmed
  }
}

private final class SpeakerTestTone {
  private var player: AVAudioPlayer?

  func play(volume: Double, durationMs: Int) -> [String: Any] {
    stop()
    do {
      try PerformanceAudioOutput.configure()
      try PerformanceAudioOutput.requireSpeaker()
      let duration = min(500, max(50, durationMs))
      let samples = 48 * duration
      var data = Data()
      func word(_ value: UInt32, bytes: Int) {
        for index in 0..<bytes { data.append(UInt8((value >> (index * 8)) & 255)) }
      }
      data.append(contentsOf: Array("RIFF".utf8)); word(UInt32(36 + samples * 2), bytes: 4)
      data.append(contentsOf: Array("WAVEfmt ".utf8)); word(16, bytes: 4)
      word(1, bytes: 2); word(1, bytes: 2); word(48000, bytes: 4)
      word(96000, bytes: 4); word(2, bytes: 2); word(16, bytes: 2)
      data.append(contentsOf: Array("data".utf8)); word(UInt32(samples * 2), bytes: 4)
      for index in 0..<samples {
        let fade = min(1, Double(index) / 240, Double(samples - index - 1) / 240)
        let value = Int16(sin(2 * Double.pi * 440 * Double(index) / 48000) * 32767 * fade)
        word(UInt32(UInt16(bitPattern: value)), bytes: 2)
      }
      let test = try AVAudioPlayer(data: data)
      player = test
      test.volume = Float(min(0.2, max(0, volume)))
      guard test.prepareToPlay(), test.play() else {
        throw PerformanceAudioOutput.failure("Cannot play speaker test")
      }
      return ["mode": "immediate", "durationMs": duration]
    } catch {
      stop()
      return ["mode": "failed", "error": error.localizedDescription]
    }
  }

  func stop() { player?.stop(); player = nil }
}

final class PlaybackGeneration {
  private let lock = NSLock()
  private var value = 0
  var current: Int { lock.lock(); defer { lock.unlock() }; return value }
  @discardableResult func cancel() -> Int {
    lock.lock(); defer { lock.unlock() }
    value += 1
    return value
  }
}

private enum PerformanceAudioOutput {
  static func failure(_ message: String) -> NSError {
    NSError(domain: "ai.keex.flashlights.audio", code: -1,
            userInfo: [NSLocalizedDescriptionKey: message])
  }

  static func configure() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: .default, options: [])
    try session.setActive(true, options: [])
  }

  static func requireSpeaker() throws {
    guard diagnostics()["outputReady"] as? Bool == true else {
      throw failure("Built-in speaker output with nonzero volume is required")
    }
  }

  // Technical model class only; never a serial number or unique device ID.
  private static let detectedModel: String = {
    var info = utsname()
    guard uname(&info) == 0 else { return "" }
    return withUnsafePointer(to: &info.machine) {
      String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
    }
  }()

  static func diagnostics() -> [String: Any] {
    let session = AVAudioSession.sharedInstance()
    let outputs = session.currentRoute.outputs
    let speaker = !outputs.isEmpty && outputs.allSatisfy { $0.portType == .builtInSpeaker }
    let route = speaker ? "speaker" : (outputs.isEmpty ? "unavailable" : "external")
    let permission = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    let device = AVCaptureDevice.default(for: .video)
    return [
      "audioRoute": route,
      "outputRoute": speaker ? "builtInSpeaker" : route,
      "outputVolume": Double(session.outputVolume),
      "outputReady": speaker && session.outputVolume > 0,
      "cameraPermission": permission,
      "torchAvailable": permission && device?.hasTorch == true && device?.isTorchAvailable == true,
      "detectedModel": detectedModel,
      "osVersion": UIDevice.current.systemVersion,
      "metadataSource": "native-platform-1",
      "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
      "buildNumber": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    ]
  }
}

final class ElectronicsClipEngine: NSObject, AVAudioPlayerDelegate {
  private let playbackBridgeQueue = DispatchQueue(label: "ai.keex.flashlights.electronics-bridge", qos: .userInitiated)
  private let queue = DispatchQueue(label: "ai.keex.flashlights.electronics-audio", qos: .userInitiated)
  private let generation = PlaybackGeneration()
  private let windowGeneration = PlaybackGeneration()
  private weak var flutterController: FlutterViewController?
  private var idlePlayers: [String: [AVAudioPlayer]] = [:]
  private var assetURLs: [String: URL] = [:]
  private var desiredWindow: Set<String> = []
  private var windowKeys: [String] = []
  private var windowStatus = "failed"
  private var activePlayers: [ObjectIdentifier: AVAudioPlayer] = [:]
  private var componentMix: [String: Double] = ["electronics": 1, "cantamus": 0, "metronome": 0, "reference": 0, "strings": 0]
  private func componentGain(_ asset: String) -> Double {
    let component = asset.contains("cantamus-") ? "cantamus" : asset.contains("metronome") ? "metronome" : asset.contains("reference") ? "reference" : asset.contains("strings") ? "strings" : "electronics"
    return componentMix[component] ?? 0
  }
  func setComponentMix(_ values: [String: Double]) {
    queue.sync {
      componentMix = values.mapValues { $0.isFinite ? min(1, max(0, $0)) : 0 }
      for (id, player) in activePlayers {
        player.volume = Float((voiceGains[id] ?? 1) * componentGain(playerAssets[id] ?? ""))
      }
    }
  }
  private var mixGain: Double = 1
  private var voiceGains: [ObjectIdentifier: Double] = [:]
  func setMixGain(_ value: Double) {
    queue.sync {
      mixGain = value
      voiceGains = voiceGains.filter { activePlayers[$0.key] != nil }
      for (id, player) in activePlayers {
        player.volume = Float((voiceGains[id] ?? 1) * mixGain)
      }
    }
  }
  private var playerAssets: [ObjectIdentifier: String] = [:]
  private var requestedKeys: [String] = []
  private var preparedKeys: [String] = []
  private var failures: [[String: String]] = []
  private var currentStatus = "failed"
  private var initialised = false
  private var lastAsset: String?
  private var lastError: String?
  private var requestedStart: Double = 0
  private var requestedDelay: Double = 0
  private var scheduledWall: Double = 0
  private var startedWall: Double = 0
  private var startDrift: Double = 0
  private var markers: [ObjectIdentifier: DispatchWorkItem] = [:]
  private let maxVoices = 5

  override init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(outputChanged),
      name: AVAudioSession.routeChangeNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
      name: AVAudioSession.interruptionNotification, object: nil)
  }

  deinit { NotificationCenter.default.removeObserver(self) }

  @objc private func outputChanged() {
    if PerformanceAudioOutput.diagnostics()["outputReady"] as? Bool != true { stopAll() }
  }

  @objc private func interrupted(_ notification: Notification) {
    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
    stopAll()
  }

  func attachFlutterController(_ controller: FlutterViewController) { flutterController = controller }

  func initialize(
    with controller: FlutterViewController,
    assetKeys: [String],
    hashes: [String: String],
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    let ticket = generation.cancel()
    windowGeneration.cancel()
    // Flutter lookup runs on its calling thread before entering the audio queue.
    let lookup = Dictionary(assetKeys.map { ($0, controller.lookupKey(forAsset: $0)) },
                            uniquingKeysWith: { first, _ in first })
    queue.async {
      self.stopActivePlayersLocked()
      self.idlePlayers.removeAll()
      self.playerAssets.removeAll()
      self.assetURLs.removeAll()
      self.desiredWindow = []
      self.windowKeys = []
      self.windowStatus = "failed"
      self.requestedKeys = Array(Set(assetKeys)).sorted()
      self.preparedKeys = []
      self.failures = []
      self.initialised = false
      self.currentStatus = "failed"
      self.lastError = nil
      do {
        try PerformanceAudioOutput.configure()
        for key in self.requestedKeys {
          guard ticket == self.generation.current else { break }
          do {
            guard let expected = hashes[key], expected.count == 64,
              expected.allSatisfy({ $0.isHexDigit }) else {
              throw PerformanceAudioOutput.failure("Missing valid SHA-256: \(key)")
            }
            guard let url = self.locateAssetURL(key, lookupKey: lookup[key]) else {
              throw PerformanceAudioOutput.failure("Asset not found: \(key)")
            }
            let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard hash == expected.lowercased() else {
              throw PerformanceAudioOutput.failure("Asset SHA-256 mismatch: \(key)")
            }
            let probe = try AVAudioPlayer(contentsOf: url)
            guard probe.prepareToPlay() else {
              throw PerformanceAudioOutput.failure("Cannot prepare asset: \(key)")
            }
            probe.stop()
            self.assetURLs[key] = url
            self.preparedKeys.append(key)
          } catch {
            self.failures.append(["asset": key, "reason": error.localizedDescription])
          }
        }
        if ticket != self.generation.current {
          self.idlePlayers.removeAll()
          self.playerAssets.removeAll()
          self.assetURLs.removeAll()
          self.preparedKeys = []
          self.failures.append(["asset": "", "reason": "Preparation cancelled by stop or new generation"])
        } else if self.preparedKeys.count == self.requestedKeys.count {
          self.currentStatus = "ready"
        } else if !self.preparedKeys.isEmpty {
          self.currentStatus = "partial"
        }
        self.initialised = self.currentStatus == "ready"
      } catch {
        self.lastError = error.localizedDescription
        self.failures.append(["asset": "", "reason": error.localizedDescription])
      }
      var payload = self.diagnosticsLocked()
      payload["status"] = self.currentStatus
      payload["assets"] = self.preparedKeys
      payload["missing"] = self.requestedKeys.filter { !self.preparedKeys.contains($0) }
      payload["count"] = self.preparedKeys.count
      DispatchQueue.main.async { completion(.success(payload)) }
    }
  }

  func prepareWindow(_ assetKeys: [String], completion: @escaping ([String: Any]) -> Void) {
    let ticket = generation.current
    let windowTicket = windowGeneration.cancel()
    let keys = Array(Set(assetKeys)).sorted()
    queue.async {
      self.windowStatus = "failed"
      self.windowKeys = []
      var ready: [String] = []
      var errors: [[String: String]] = []
      do {
        guard keys.count <= 5 else {
          throw PerformanceAudioOutput.failure("Prepare only current and next section assets")
        }
        guard self.initialised, ticket == self.generation.current,
          windowTicket == self.windowGeneration.current else {
          throw PerformanceAudioOutput.failure("Electronics inventory is not verified or preparation was cancelled")
        }
        self.desiredWindow = Set(keys)
        // Release evicted idle players. A sounding tail keeps its player until completion.
        for key in Array(self.idlePlayers.keys) where !self.desiredWindow.contains(key) {
          for player in self.idlePlayers.removeValue(forKey: key) ?? [] {
            self.playerAssets.removeValue(forKey: ObjectIdentifier(player))
          }
        }
        for key in keys {
          guard ticket == self.generation.current, windowTicket == self.windowGeneration.current else { break }
          do {
            guard let url = self.assetURLs[key] else {
              throw PerformanceAudioOutput.failure("Unverified asset: \(key)")
            }
            var players = self.idlePlayers[key] ?? []
            let activeCount = self.activePlayers.keys.filter { self.playerAssets[$0] == key }.count
            while players.count + activeCount < 2 {
              let player = try AVAudioPlayer(contentsOf: url)
              player.delegate = self
              player.numberOfLoops = 0
              guard player.prepareToPlay() else {
                throw PerformanceAudioOutput.failure("Cannot prepare asset: \(key)")
              }
              players.append(player)
              self.playerAssets[ObjectIdentifier(player)] = key
            }
            self.idlePlayers[key] = players
            guard !players.isEmpty else {
              throw PerformanceAudioOutput.failure("No prepared voice available for \(key)")
            }
            ready.append(key)
          } catch {
            errors.append(["asset": key, "reason": error.localizedDescription])
          }
        }
      } catch {
        errors.append(["asset": "", "reason": error.localizedDescription])
      }
      let cancelled = ticket != self.generation.current || windowTicket != self.windowGeneration.current
      if cancelled { ready = [] }
      self.windowStatus = !cancelled && errors.isEmpty && ready.count == keys.count ? "ready"
        : (ready.isEmpty ? "failed" : "partial")
      self.windowKeys = ready
      if self.windowStatus == "ready" { self.lastError = nil }
      let payload: [String: Any] = ["status": self.windowStatus, "assets": ready,
        "missing": keys.filter { !ready.contains($0) }, "count": ready.count, "failed": errors]
      DispatchQueue.main.async { completion(payload) }
    }
  }

  func playAsync(assetKey: String, gain: Double, startDelayMs: Double = 0,
                 requestedStartAtMs: Double? = nil, offsetSeconds: Double = 0, fadeInSeconds: Double = 0, completion: @escaping ([String: Any]) -> Void) {
    let ticket = generation.current
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, startDelayMs) / 1000
    playbackBridgeQueue.async {
      let payload = self.play(assetKey: assetKey, gain: gain, startDelayMs: startDelayMs,
        requestedStartAtMs: requestedStartAtMs, generationTicket: ticket, monotonicDeadline: deadline, offsetSeconds: offsetSeconds, fadeInSeconds: fadeInSeconds)
      DispatchQueue.main.async { completion(payload) }
    }
  }

  func play(assetKey: String, gain: Double, startDelayMs: Double = 0,
            requestedStartAtMs: Double? = nil, generationTicket: Int? = nil,
            monotonicDeadline: TimeInterval? = nil, offsetSeconds: Double = 0, fadeInSeconds: Double = 0) -> [String: Any] {
    let ticket = generationTicket ?? generation.current
    let deadline = monotonicDeadline ?? (ProcessInfo.processInfo.systemUptime + max(0, startDelayMs) / 1000)
    let wall = Date().timeIntervalSince1970 * 1000 +
      (deadline - ProcessInfo.processInfo.systemUptime) * 1000
    return queue.sync {
      lastAsset = assetKey
      requestedStart = requestedStartAtMs ?? 0
      requestedDelay = max(0, startDelayMs)
      scheduledWall = wall
      lastError = nil
      do {
        guard ticket == generation.current, initialised else {
          throw PerformanceAudioOutput.failure("Electronics library is not ready or playback was cancelled")
        }
        guard windowStatus == "ready", windowKeys.contains(assetKey) else {
          throw PerformanceAudioOutput.failure("Current and next section window is not ready")
        }
        try PerformanceAudioOutput.requireSpeaker()
        guard Self.startIsTimely(deadline: deadline, now: ProcessInfo.processInfo.systemUptime) else {
          throw PerformanceAudioOutput.failure("Stale audio start dropped after native queue delay")
        }
        guard activePlayers.count < maxVoices else {
          throw PerformanceAudioOutput.failure("Electronics overlap limit is \(maxVoices) voices")
        }
        guard var players = idlePlayers[assetKey], let player = players.popLast() else {
          throw PerformanceAudioOutput.failure("Asset is not prepared or all its voices are busy: \(assetKey)")
        }
        guard offsetSeconds.isFinite, offsetSeconds >= 0, offsetSeconds < player.duration else {
          throw PerformanceAudioOutput.failure("Audio offset is outside the prepared recording")
        }
        player.currentTime = offsetSeconds
        idlePlayers[assetKey] = players
        let identifier = ObjectIdentifier(player)
        activePlayers[identifier] = player
        voiceGains[ObjectIdentifier(player)] = max(0, min(gain, 1))
        let fade = min(0.2, max(0, fadeInSeconds.isFinite ? fadeInSeconds : 0))
        player.volume = fade > 0 ? 0 : Float(max(0, min(gain, 1)) * componentGain(assetKey))
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        // deviceCurrentTime is a monotonic hardware clock; never reschedule with wall-clock time.
        let started = remaining > 0.004
          ? player.play(atTime: player.deviceCurrentTime + remaining)
          : player.play()
        guard ticket == generation.current, started else {
          recycleLocked(player)
          throw PerformanceAudioOutput.failure("Start failed or playback was cancelled")
        }
        if fade > 0 {
          queue.asyncAfter(deadline: .now() + remaining) { [weak self, weak player] in
            guard let self, let player, ticket == self.generation.current,
                  self.activePlayers[identifier] != nil else { return }
            // Read current gains here, preserving mute/solo changes while waiting.
            player.setVolume(Float((self.voiceGains[identifier] ?? 0) * self.componentGain(assetKey)), fadeDuration: fade)
          }
        }
        if remaining > 0.004 {
          let marker = DispatchWorkItem { [weak self] in
            guard let self, ticket == self.generation.current,
              self.activePlayers[identifier] != nil else { return }
            // An engine scheduling observation, not a measured acoustic onset.
            self.startedWall = Date().timeIntervalSince1970 * 1000
            self.startDrift = (ProcessInfo.processInfo.systemUptime - deadline) * 1000
            self.markers.removeValue(forKey: identifier)
          }
          markers[identifier] = marker
          queue.asyncAfter(deadline: .now() + remaining, execute: marker)
        } else {
          startedWall = Date().timeIntervalSince1970 * 1000
          startDrift = (ProcessInfo.processInfo.systemUptime - deadline) * 1000
        }
        return schedulePayload(mode: remaining > 0.004 ? "scheduled" : "immediate")
      } catch {
        lastError = error.localizedDescription
        windowStatus = "failed"
        return schedulePayload(mode: "failed")
      }
    }
  }

  func stopAll(completion: (() -> Void)? = nil) {
    generation.cancel()
    windowGeneration.cancel()
    queue.async {
      self.stopActivePlayersLocked()
      if let completion { DispatchQueue.main.async(execute: completion) }
    }
  }

  func handleAppWillResignActive() { stopAll() }

  func handleAppDidBecomeActive() {
    queue.async {
      do { try PerformanceAudioOutput.configure() }
      catch { self.lastError = error.localizedDescription }
      // Reacquiring the audio session never resumes an interrupted cue.
    }
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    queue.async {
      if !flag {
        self.lastError = "Electronics playback did not finish successfully"
        self.windowStatus = "failed"
      }
      self.recycleLocked(player)
    }
  }

  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    queue.async {
      let identifier = ObjectIdentifier(player)
      self.markers.removeValue(forKey: identifier)?.cancel()
      self.activePlayers.removeValue(forKey: identifier)
      self.playerAssets.removeValue(forKey: identifier)
      self.lastError = error?.localizedDescription ?? "Electronics decode error"
      self.currentStatus = "failed"
      self.initialised = false
      self.windowStatus = "failed"
    }
  }

  func diagnosticsPayload() -> [String: Any] { queue.sync { diagnosticsLocked() } }

  private func recycleLocked(_ player: AVAudioPlayer) {
    let identifier = ObjectIdentifier(player)
    guard activePlayers.removeValue(forKey: identifier) != nil else { return }
    markers.removeValue(forKey: identifier)?.cancel()
    player.stop()
    guard let key = playerAssets[identifier], desiredWindow.contains(key) else {
      playerAssets.removeValue(forKey: identifier)
      return
    }
    player.currentTime = 0
    guard player.prepareToPlay() else {
      initialised = false
      currentStatus = "failed"
      windowStatus = "failed"
      lastError = "Cannot reprepare electronics player"
      return
    }
    idlePlayers[key, default: []].append(player)
  }

  private func stopActivePlayersLocked() {
    markers.values.forEach { $0.cancel() }
    markers.removeAll()
    Array(activePlayers.values).forEach { recycleLocked($0) }
  }

  static func startIsTimely(deadline: TimeInterval, now: TimeInterval) -> Bool {
    deadline.isFinite && now.isFinite && now - deadline <= 0.250
  }

  private func diagnosticsLocked() -> [String: Any] {
    [
      "electronicsStatus": currentStatus,
      "electronicsInitialised": initialised,
      "electronicsAssets": preparedKeys.count,
      "electronicsRequested": requestedKeys.count,
      "electronicsAssetKeys": preparedKeys,
      "electronicsMissing": requestedKeys.filter { !preparedKeys.contains($0) },
      "electronicsFailed": failures,
      "electronicsPlayers": activePlayers.count,
      "electronicsVoiceLimit": maxVoices,
      "electronicsGeneration": generation.current,
      "electronicsWindowStatus": windowStatus,
      "electronicsWindowAssets": windowKeys,
      "lastElectronicsAssetKey": lastAsset ?? NSNull(),
      "lastElectronicsError": lastError ?? NSNull(),
      "lastElectronicsRequestedStartAtMs": requestedStart,
      "lastElectronicsRequestedDelayMs": requestedDelay,
      "lastElectronicsPlaybackScheduledAtMs": scheduledWall,
      "lastElectronicsPlaybackStartedAtMs": startedWall,
      "lastElectronicsStartDriftMs": startDrift
    ]
  }

  private func schedulePayload(mode: String) -> [String: Any] {
    ["mode": mode, "assetKey": lastAsset ?? NSNull(), "error": lastError ?? NSNull(),
     "scheduledDelayMs": requestedDelay, "requestedStartAtMs": requestedStart,
     "scheduledStartAtMs": scheduledWall, "lastKnownStartDriftMs": startDrift]
  }

  private func locateAssetURL(_ key: String, lookupKey: String?) -> URL? {
    var candidates: [URL] = []
    if let lookupKey { candidates.append(Bundle.main.bundleURL.appendingPathComponent(lookupKey)) }
    if let frameworks = Bundle.main.privateFrameworksURL {
      candidates.append(frameworks.appendingPathComponent("App.framework/flutter_assets").appendingPathComponent(key))
    }
    candidates.append(Bundle.main.bundleURL.appendingPathComponent("flutter_assets").appendingPathComponent(key))
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
  }
}
