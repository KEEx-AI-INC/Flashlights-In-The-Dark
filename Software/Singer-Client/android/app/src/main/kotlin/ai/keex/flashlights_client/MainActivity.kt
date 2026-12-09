package ai.keex.flashlights_client

import android.Manifest
import android.content.pm.PackageManager
import android.content.Context
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.os.Build
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.SoundPool
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.net.wifi.WifiManager
import android.content.Context.WIFI_SERVICE
import kotlin.math.roundToInt
import android.util.Log
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.content.res.AssetFileDescriptor
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat

class MainActivity : FlutterActivity() {
    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private lateinit var primerAudio: ScheduledPrimerEngine
    private lateinit var electronicsAudio: ElectronicsClipManager
    private lateinit var speakerTest: SpeakerTestTone
    private lateinit var previewPrimerAudio: ScheduledPrimerEngine
    private lateinit var previewElectronicsAudio: ElectronicsClipManager
    // Activity lifecycle and all engine completion callbacks are on the main Looper.
    private var previewForeground = true
    private var liveAudioOwnsOutput = false
    private var ownershipGeneration = 0L
    private var liveDrainCompletedGeneration: Long? = null
    private var previewDrainInFlight: Pair<Long, MutableList<() -> Unit>>? = null
    private val torchCallback = object : CameraManager.TorchCallback() {
        override fun onTorchModeUnavailable(cameraId: String) {
            TorchAvailability.cameras[cameraId] = false
        }
        override fun onTorchModeChanged(cameraId: String, enabled: Boolean) {
            TorchAvailability.cameras[cameraId] = true
        }
    }
    private val outputCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = checkOutputRoute()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = checkOutputRoute()
    }

    private fun stopPreview(done: (() -> Unit)? = null) {
        if (done == null) {
            if (::previewPrimerAudio.isInitialized) previewPrimerAudio.stopAll()
            if (::previewElectronicsAudio.isInitialized) previewElectronicsAudio.stopAll()
            return
        }
        var pending = 2
        val stopped = { if (--pending == 0) done() }
        previewPrimerAudio.stopAll(stopped)
        previewElectronicsAudio.stopAll(stopped)
    }

    private fun checkOutputRoute() {
        if (nativeOutputDiagnostics(applicationContext)["outputReady"] != true) {
            ownershipGeneration++
            stopPreview()
            if (::primerAudio.isInitialized) primerAudio.stopAll()
            if (::electronicsAudio.isInitialized) electronicsAudio.stopAll()
            if (::speakerTest.isInitialized) speakerTest.stop()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        primerAudio = ScheduledPrimerEngine(applicationContext)
        electronicsAudio = ElectronicsClipManager(applicationContext)
        speakerTest = SpeakerTestTone(applicationContext)
        previewPrimerAudio = ScheduledPrimerEngine(applicationContext)
        previewElectronicsAudio = ElectronicsClipManager(applicationContext)
        runCatching {
            (getSystemService(Context.CAMERA_SERVICE) as CameraManager)
                .registerTorchCallback(torchCallback, Handler(Looper.getMainLooper()))
        }.onFailure { TorchAvailability.lastError = it.message ?: "Torch availability unavailable" }
        (getSystemService(Context.AUDIO_SERVICE) as AudioManager)
            .registerAudioDeviceCallback(outputCallback, Handler(Looper.getMainLooper()))
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai.keex.flashlights/torch"
        ).setMethodCallHandler { call, result ->
            if (call.method == "setTorchLevel") {
                val level = call.arguments as Double
                try {
                    setTorchLevel(level)
                    result.success(null)
                } catch (e: Exception) {
                    TorchAvailability.lastError = e.message ?: "Torch failed"
                    Log.e(TAG, "Torch channel error", e)
                    result.error("TORCH_ERROR", e.message, null)
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai.keex.flashlights/client"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "requestCameraPermission" -> {
                    requestCameraPermission(result)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai.keex.flashlights/network"
        ).setMethodCallHandler { call, result ->
            if (call.method == "acquireMulticastLock") {
                acquireMulticastLock()
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "ai.keex.flashlights/audioNative"
        ).setMethodCallHandler { call, result ->
            val isPreview = call.method.startsWith("preview/")
            val method = call.method.removePrefix("preview/")
            if (isPreview && method !in setOf("initializePrimerLibrary", "initializeElectronicsLibrary",
                    "prepareElectronicsWindow", "setPerformanceMix", "playPrimerTone", "playEventClip", "stopPrimerTone")) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (isPreview && method != "stopPrimerTone" && (liveAudioOwnsOutput || !previewForeground)) {
                result.error("PREVIEW_BLOCKED", "Live control owns this phone or the app is backgrounded", null)
                return@setMethodCallHandler
            }
            val primerAudio = if (isPreview) previewPrimerAudio else this.primerAudio
            val electronicsAudio = if (isPreview) previewElectronicsAudio else this.electronicsAudio
            fun dispatch() {
                when (method) {
                    "initializePrimerLibrary" -> {
                        val assets = call.argument<List<String>>("assets") ?: emptyList()
                        primerAudio.initialize(assets) { outcome ->
                            outcome.onSuccess { payload ->
                                result.success(payload + nativeOutputDiagnostics(applicationContext))
                            }.onFailure { error ->
                                result.error("INIT_FAILED", error.message, null)
                            }
                        }
                    }
                    "initializeElectronicsLibrary" -> {
                        val assets = call.argument<List<String>>("assets") ?: emptyList()
                        val hashes = call.argument<Map<String, String>>("hashes")
                            ?: call.argument<Map<String, String>>("assetHashes") ?: emptyMap()
                        electronicsAudio.initialize(assets, hashes) { outcome ->
                            outcome.onSuccess { payload ->
                                result.success(payload + nativeOutputDiagnostics(applicationContext))
                            }.onFailure { error ->
                                result.error("INIT_FAILED", error.message, null)
                            }
                        }
                    }
                    "prepareElectronicsWindow" -> {
                        val assets = call.argument<List<String>>("assets") ?: emptyList()
                        electronicsAudio.prepareWindow(assets) { payload ->
                            result.success(payload + nativeOutputDiagnostics(applicationContext))
                        }
                    }
                    "playPrimerTone" -> {
                        val fileName = call.argument<String>("fileName")
                        if (fileName == null) {
                            result.error("INVALID_ARGUMENTS", "fileName missing", null)
                            return
                        }
                        val volume = (call.argument<Number>("volume") ?: 1.0).toFloat()
                        val delay = (call.argument<Number>("delaySeconds") ?: 0).toDouble()
                        val offset = (call.argument<Number>("offsetSeconds") ?: 0).toDouble()
                        primerAudio.play(fileName, volume, delay, offset) { result.success(it) }
                    }
                    "playEventClip" -> {
                        val offset = (call.argument<Number>("offsetSeconds") ?: 0).toDouble()
                        val assetKey = call.argument<String>("assetKey")
                        if (assetKey == null) {
                            result.error("INVALID_ARGUMENTS", "assetKey missing", null)
                            return
                        }
                        val volume = (call.argument<Number>("volume") ?: 1.0).toFloat()
                        val startDelayMs = (call.argument<Number>("startDelayMs") ?: 0).toLong()
                        val requestedStartAtMs = call.argument<Number>("requestedStartAtMs")?.toLong()
                        electronicsAudio.play(
                                assetKey,
                                volume,
                                startDelayMs,
                                requestedStartAtMs,
                                offset,
                                (call.argument<Number>("fadeInSeconds") ?: 0).toDouble()
                        ) { payload -> result.success(payload + nativeOutputDiagnostics(applicationContext)) }
                    }
                    "setPerformanceMix" -> {
                        val values = (call.arguments as? Map<*, *>)?.mapNotNull { (k, v) ->
                            if (k is String && v is Number) k to v.toFloat() else null
                        }?.toMap() ?: emptyMap()
                        val required = listOf("master", "electronics", "primers", "cantamus", "metronome", "reference", "strings")
                        if (required.any { values[it]?.let { v -> !v.isFinite() || v !in 0f..1f } != false }) {
                            result.error("INVALID_MIX", "Invalid component levels", null)
                        } else {
                            val master = values.getValue("master")
                            primerAudio.setMixGain(master * values.getValue("primers")) {
                                electronicsAudio.setComponentMix(values.mapValues { master * it.value }) { result.success(true) }
                            }
                        }
                    }
                    "playTestTone" -> {
                        val volume = (call.argument<Number>("volume") ?: 0.15).toFloat()
                        val duration = (call.argument<Number>("durationMs") ?: 500).toInt()
                        result.success(speakerTest.play(volume, duration))
                    }
                    "stopPrimerTone" -> {
                        if (!isPreview) speakerTest.stop()
                        val stopGeneration = if (isPreview) ownershipGeneration else ++ownershipGeneration
                        var pending = 2
                        val stopped = {
                            if (--pending == 0) {
                                if (!isPreview && ownershipGeneration == stopGeneration) liveAudioOwnsOutput = false
                                result.success(null)
                            }
                        }
                        primerAudio.stopAll(stopped)
                        electronicsAudio.stopAll(stopped)
                    }
                    "outputDiagnostics" -> result.success(nativeOutputDiagnostics(applicationContext))
                    "diagnostics" -> {
                        val payload = HashMap(primerAudio.diagnostics())
                        payload.putAll(electronicsAudio.diagnostics())
                        result.success(payload + nativeOutputDiagnostics(applicationContext))
                    }
                    else -> result.notImplemented()
                }
            }
            val preparesStandby = method == "prepareElectronicsWindow" && call.argument<Boolean>("standby") == true
            val claimsLiveOutput = !isPreview && !preparesStandby && method in
                setOf("prepareElectronicsWindow", "playPrimerTone", "playEventClip", "playTestTone")
            if (claimsLiveOutput) {
                if (!previewForeground) {
                    result.error("OUTPUT_INACTIVE", "Bring Flashlights to the foreground", null)
                    return@setMethodCallHandler
                }
                liveAudioOwnsOutput = true
                val claimGeneration = ownershipGeneration
                val launch = {
                    if (!previewForeground || !liveAudioOwnsOutput || ownershipGeneration != claimGeneration) {
                        result.error("OUTPUT_CANCELLED", "Live handoff was cancelled", null)
                    } else {
                        dispatch()
                    }
                }
                if (liveDrainCompletedGeneration == claimGeneration) {
                    launch()
                } else {
                    val inFlight = previewDrainInFlight
                    if (inFlight != null && inFlight.first == claimGeneration) {
                        inFlight.second.add(launch)
                    } else {
                        val waits = mutableListOf(launch)
                        previewDrainInFlight = claimGeneration to waits
                        stopPreview {
                            if (previewDrainInFlight?.second === waits) previewDrainInFlight = null
                            if (previewForeground && liveAudioOwnsOutput && ownershipGeneration == claimGeneration) {
                                liveDrainCompletedGeneration = claimGeneration
                            }
                            for (waiting in waits) waiting()
                        }
                    }
                }
            } else {
                dispatch()
            }
        }
    }

    private fun setTorchLevel(level: Double) {
        val cm = getSystemService(Context.CAMERA_SERVICE) as CameraManager

        try {
            val cameraId = cm.cameraIdList.firstOrNull { id ->
                val chars = cm.getCameraCharacteristics(id)
                chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true &&
                    (level <= 0 || TorchAvailability.cameras[id] != false)
            }
            if (cameraId == null) {
                // A device without a torch is already dark; STOP must still stop its audio.
                if (level <= 0) { TorchAvailability.lastError = null; return }
                throw IllegalStateException("No camera with flash available")
            }

            if (level <= 0.0) {
                cm.setTorchMode(cameraId, false)
                TorchAvailability.lastError = null
                return
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val max = cm.getCameraCharacteristics(cameraId)
                    .get(CameraCharacteristics.FLASH_INFO_STRENGTH_MAXIMUM_LEVEL) ?: 1
                val intLevel = (level * max).roundToInt().coerceIn(1, max)
                cm.turnOnTorchWithStrengthLevel(cameraId, intLevel)
            } else {
                cm.setTorchMode(cameraId, true)
            }
            TorchAvailability.lastError = null
        } catch (e: Exception) {
            Log.e(TAG, "Failed to set torch level to $level", e)
            throw e
        }
    }

    private fun acquireMulticastLock() {
        if (multicastLock?.isHeld == true) return

        val wifiManager = applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
            ?: return
        val lock = wifiManager.createMulticastLock("FlashlightsMulticast").apply {
            setReferenceCounted(true)
            acquire()
        }
        multicastLock = lock
    }

    private fun requestCameraPermission(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }

        if (pendingCameraPermissionResult != null) {
            result.error("PERMISSION_IN_PROGRESS", "Camera permission request already pending", null)
            return
        }

        pendingCameraPermissionResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.CAMERA),
            CAMERA_PERMISSION_REQUEST_CODE
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)

        if (requestCode != CAMERA_PERMISSION_REQUEST_CODE) {
            return
        }

        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            runCatching {
                (getSystemService(Context.CAMERA_SERVICE) as CameraManager)
                    .registerTorchCallback(torchCallback, Handler(Looper.getMainLooper()))
            }
        }
        pendingCameraPermissionResult?.success(granted)
        pendingCameraPermissionResult = null
    }

    override fun onResume() {
        super.onResume()
        previewForeground = true
    }

    override fun onPause() {
        previewForeground = false
        ownershipGeneration++
        liveAudioOwnsOutput = false
        stopPreview()
        if (::speakerTest.isInitialized) speakerTest.stop()
        if (::primerAudio.isInitialized) primerAudio.stopAll()
        if (::electronicsAudio.isInitialized) electronicsAudio.stopAll()
        runCatching { setTorchLevel(0.0) }
        super.onPause()
    }

    override fun onDestroy() {
        previewForeground = false
        ownershipGeneration++
        liveAudioOwnsOutput = false
        (getSystemService(Context.CAMERA_SERVICE) as CameraManager).unregisterTorchCallback(torchCallback)
        (getSystemService(Context.AUDIO_SERVICE) as AudioManager).unregisterAudioDeviceCallback(outputCallback)
        if (::speakerTest.isInitialized) speakerTest.stop()
        multicastLock?.let {
            if (it.isHeld) {
                it.release()
            }
        }
        multicastLock = null
        if (::primerAudio.isInitialized) {
            primerAudio.release()
        }
        if (::electronicsAudio.isInitialized) {
            electronicsAudio.release()
        }
        if (::previewPrimerAudio.isInitialized) previewPrimerAudio.release()
        if (::previewElectronicsAudio.isInitialized) previewElectronicsAudio.release()
        super.onDestroy()
    }
}

private const val CAMERA_PERMISSION_REQUEST_CODE = 1407
private class PrimerToneManager(context: Context) {
    private val appContext = context.applicationContext
    private val assetManager = appContext.assets
    private val flutterLoader = FlutterInjector.instance().flutterLoader()
    private val cacheDirectory: File = File(appContext.cacheDir, "primerTones").apply {
        if (!exists()) {
            mkdirs()
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private val soundPool: SoundPool = SoundPool.Builder()
        .setMaxStreams(MAX_SOUND_STREAMS)
        .setAudioAttributes(
            AudioAttributes.Builder()
                // Treat primers as media so they play even if the device is in vibrate mode.
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build()
        )
        .build()

    private val lock = Any()
    private val soundIds: MutableMap<String, Int> = mutableMapOf()
    private val durationsMs: MutableMap<String, Long> = mutableMapOf()
    private val activeStreams = Collections.synchronizedSet(mutableSetOf<Int>())
    private val cleanupTasks = ConcurrentHashMap<Int, Runnable>()
    private val streamCanonical = ConcurrentHashMap<Int, String>()
    private var totalBytes: Long = 0
    private var totalDurationMs: Long = 0
    private var initialised = false
    private var initialising = false
    private val pendingCallbacks = mutableListOf<(Result<Map<String, Any?>>) -> Unit>()
    private var requestedAssetKeys: List<String> = emptyList()
    private var preparedAssetKeys: List<String> = emptyList()
    private var readinessStatus = "failed"
    private var lastPlaybackError: String? = null
    private var lastCanonical: String? = null
    private var lastPlaybackStartedAtMs: Long = 0L

    fun initialize(assetKeys: List<String>, callback: (Result<Map<String, Any?>>) -> Unit) {
        val startInitialisation: Boolean
        synchronized(lock) {
            if (initialised && requestedAssetKeys == assetKeys) {
                callback(Result.success(diagnosticsLocked()))
                return
            }
            pendingCallbacks.add(callback)
            if (initialising) {
                return
            }
            initialising = true
            requestedAssetKeys = assetKeys.distinct()
            startInitialisation = true
        }

        if (startInitialisation) {
            executor.execute {
                val outcome = runCatching { performInitialization(assetKeys.distinct()) }
                val callbacks = mutableListOf<(Result<Map<String, Any?>>) -> Unit>()
                synchronized(lock) {
                    initialising = false
                    if (outcome.isSuccess) {
                        initialised = readinessStatus == "ready"
                    }
                    callbacks.addAll(pendingCallbacks)
                    pendingCallbacks.clear()
                }
                callbacks.forEach { cb ->
                    handler.post { cb(outcome) }
                }
            }
        }
    }

    fun play(fileName: String, volume: Float): Map<String, Any?> {
        val canonical = canonicalName(fileName)
        val soundId: Int
        val duration: Long
        synchronized(lock) {
            if (!initialised) {
                lastPlaybackError = "Primer library is not ready"
                return mapOf("mode" to "failed", "error" to lastPlaybackError)
            }
            soundId = soundIds[canonical] ?: run {
                lastPlaybackError = "Primer asset is not prepared: $fileName"
                return mapOf("mode" to "failed", "error" to lastPlaybackError)
            }
            duration = durationsMs[canonical] ?: 0L
        }

        if (nativeOutputDiagnostics(appContext)["outputReady"] != true) {
            lastPlaybackError = "Built-in speaker output with nonzero volume is required"
            return mapOf("mode" to "failed", "error" to lastPlaybackError)
        }
        val clamped = volume.coerceIn(0f, 1f)
        val streamId = soundPool.play(soundId, clamped, clamped, /* priority */ 1, /* loop */ 0, /* rate */ 1f)
        if (streamId == 0) {
            lastPlaybackError = "SoundPool failed to start $canonical"
            return mapOf("mode" to "failed", "error" to lastPlaybackError)
        }

        activeStreams.add(streamId)
        streamCanonical[streamId] = canonical
        synchronized(lock) {
            lastCanonical = canonical
            lastPlaybackStartedAtMs = SystemClock.elapsedRealtime()
        }
        val cleanupDelay = if (duration > 0) duration + STREAM_CLEANUP_PADDING_MS else DEFAULT_STREAM_DURATION_MS
        val cleanup = Runnable {
            activeStreams.remove(streamId)
            cleanupTasks.remove(streamId)
            streamCanonical.remove(streamId)
        }
        cleanupTasks[streamId] = cleanup
        handler.postDelayed(cleanup, cleanupDelay)
        lastPlaybackError = null
        return mapOf("mode" to "immediate", "assetKey" to canonical)
    }

    fun stopAll() {
        val toStop = mutableListOf<Int>()
        synchronized(lock) {
            toStop.addAll(activeStreams)
            activeStreams.clear()
            cleanupTasks.values.forEach { handler.removeCallbacks(it) }
            cleanupTasks.clear()
            streamCanonical.clear()
            lastCanonical = null
            lastPlaybackStartedAtMs = 0L
        }
        toStop.forEach { soundPool.stop(it) }
        soundPool.autoPause()
    }

    fun diagnostics(): Map<String, Any?> = synchronized(lock) { diagnosticsLocked() }

    fun release() {
        soundPool.setOnLoadCompleteListener(null)
        synchronized(lock) {
            cleanupTasks.values.forEach { handler.removeCallbacks(it) }
            cleanupTasks.clear()
            activeStreams.clear()
            streamCanonical.clear()
            pendingCallbacks.clear()
            initialised = false
            initialising = false
            lastCanonical = null
            lastPlaybackStartedAtMs = 0L
        }
        soundPool.release()
        executor.shutdownNow()
    }

    private fun performInitialization(assetKeys: List<String>): Map<String, Any?> {
        stopAll()
        synchronized(lock) {
            soundIds.values.forEach { soundPool.unload(it) }
            soundIds.clear()
            preparedAssetKeys = emptyList()
            readinessStatus = "failed"
        }
        if (assetKeys.isEmpty()) {
            synchronized(lock) {
                soundIds.clear()
                durationsMs.clear()
                totalBytes = 0
                totalDurationMs = 0
                readinessStatus = "ready"
                initialised = true
                activeStreams.clear()
                cleanupTasks.values.forEach { handler.removeCallbacks(it) }
                cleanupTasks.clear()
                streamCanonical.clear()
                lastCanonical = null
                lastPlaybackStartedAtMs = 0L
            }
            return diagnosticsLocked()
        }

        val pending = preparePendingSounds(assetKeys)
        val latch = CountDownLatch(pending.size)
        val loadStatuses = ConcurrentHashMap<Int, Int>()
        val lookup = ConcurrentHashMap<Int, PendingSound>()

        soundPool.setOnLoadCompleteListener { _, sampleId, status ->
            loadStatuses[sampleId] = status
            lookup.remove(sampleId)
            latch.countDown()
        }

        for (spec in pending) {
            val soundId = when {
                spec.afd != null -> soundPool.load(spec.afd, PRIORITY_NORMAL)
                spec.file != null -> soundPool.load(spec.file.absolutePath, PRIORITY_NORMAL)
                else -> 0
            }
            spec.soundId = soundId
            if (soundId == 0) {
                latch.countDown()
            } else {
                lookup[soundId] = spec
            }
        }

        if (pending.isNotEmpty()) {
            latch.await(15, TimeUnit.SECONDS)
        }

        soundPool.setOnLoadCompleteListener(null)
        pending.forEach { it.afd?.close() }

        var loadedCount = 0
        synchronized(lock) {
            soundIds.clear()
            durationsMs.clear()
            totalBytes = 0
            totalDurationMs = 0
            activeStreams.clear()
            cleanupTasks.values.forEach { handler.removeCallbacks(it) }
            cleanupTasks.clear()
            streamCanonical.clear()
            lastCanonical = null
            lastPlaybackStartedAtMs = 0L

            for (spec in pending) {
                val status = loadStatuses[spec.soundId]
                if (spec.soundId != 0 && status == STATUS_SUCCESS) {
                    soundIds[spec.canonical] = spec.soundId
                    durationsMs[spec.canonical] = spec.durationMs
                    if (spec.bytes > 0) {
                        totalBytes += spec.bytes
                    }
                    totalDurationMs += spec.durationMs
                    loadedCount += 1
                    preparedAssetKeys = preparedAssetKeys + spec.assetKey
                } else if (spec.soundId != 0) {
                    soundPool.unload(spec.soundId)
                }
            }
        }

        synchronized(lock) {
            readinessStatus = when {
                loadedCount == assetKeys.size -> "ready"
                loadedCount == 0 -> "failed"
                else -> "partial"
            }
            initialised = readinessStatus == "ready"
        }
        return diagnostics().toMutableMap().apply {
            this["count"] = loadedCount
        }
    }

    private fun diagnosticsLocked(): HashMap<String, Any?> {
        return hashMapOf(
            "status" to readinessStatus,
            "primerStatus" to readinessStatus,
            "assets" to preparedAssetKeys.sorted(),
            "primerAssetKeys" to preparedAssetKeys.sorted(),
            "missing" to requestedAssetKeys.filterNot { it in preparedAssetKeys },
            "primerMissing" to requestedAssetKeys.filterNot { it in preparedAssetKeys },
            "count" to preparedAssetKeys.size,
            "lastPrimerError" to lastPlaybackError,
            "initialised" to initialised,
            "sounds" to soundIds.size,
            "activeStreams" to activeStreams.size,
            "totalDurationMs" to totalDurationMs,
            "totalBytes" to totalBytes,
            "maxStreams" to MAX_SOUND_STREAMS,
            "lastCanonical" to lastCanonical,
            "lastPlaybackStartedAtMs" to lastPlaybackStartedAtMs,
            "concurrentStreamLimit" to MAX_SOUND_STREAMS
        )
    }

    private fun preparePendingSounds(assetKeys: List<String>): List<PendingSound> {
        val pending = mutableListOf<PendingSound>()
        for (assetKey in assetKeys) {
            val canonical = canonicalName(assetKey)
            if (canonical.isEmpty()) continue
            val lookupKey = flutterLoader.getLookupKeyForAsset(assetKey)
            try {
                val afd = assetManager.openFd(lookupKey)
                val duration = extractDuration(afd)
                val bytes = if (afd.length >= 0) afd.length else 0L
                pending += PendingSound(assetKey, canonical, afd, null, bytes, duration)
            } catch (openError: IOException) {
                try {
                    val file = materialiseAsset(lookupKey, canonical)
                    val duration = extractDuration(file)
                    pending += PendingSound(assetKey, canonical, null, file, file.length(), duration)
                } catch (cacheError: IOException) {
                    Log.e(TAG, "Failed to cache primer $assetKey", cacheError)
                }
            }
        }
        return pending
    }

    private fun materialiseAsset(lookupKey: String, canonical: String): File =
        verifiedAssetFile(assetManager, cacheDirectory, lookupKey, canonical)

    private fun extractDuration(afd: AssetFileDescriptor): Long {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(afd.fileDescriptor, afd.startOffset, afd.length)
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
        } catch (e: Exception) {
            Log.w(TAG, "Duration lookup failed for descriptor", e)
            0L
        } finally {
            retriever.release()
        }
    }

    private fun extractDuration(file: File): Long {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
        } catch (e: Exception) {
            Log.w(TAG, "Duration lookup failed for file ${file.name}", e)
            0L
        } finally {
            retriever.release()
        }
    }

    private fun canonicalName(value: String): String {
        var trimmed = value.trim()
        val parts = trimmed.split("/")
        if (parts.isNotEmpty()) {
            trimmed = parts.last()
        }
        val lower = trimmed.lowercase()
        trimmed = when {
            lower.startsWith("short") -> "Short" + trimmed.substring(5)
            lower.startsWith("long") -> "Long" + trimmed.substring(4)
            else -> trimmed
        }
        return if (trimmed.lowercase().endsWith(".mp3")) trimmed else "$trimmed.mp3"
    }

    private data class PendingSound(
        val assetKey: String,
        val canonical: String,
        val afd: AssetFileDescriptor?,
        val file: File?,
        val bytes: Long,
        val durationMs: Long,
        var soundId: Int = 0
    )

    companion object {
        private const val PRIORITY_NORMAL = 1
        private const val STATUS_SUCCESS = 0
        private const val MAX_SOUND_STREAMS = 24
        private const val STREAM_CLEANUP_PADDING_MS = 32L
        private const val DEFAULT_STREAM_DURATION_MS = 4000L
    }
}

private const val TAG = "FlashlightsClient"
