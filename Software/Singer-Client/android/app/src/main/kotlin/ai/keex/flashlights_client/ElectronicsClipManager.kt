package ai.keex.flashlights_client

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.content.res.AssetManager
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.ConcurrentHashMap

internal object TorchAvailability {
    val cameras = ConcurrentHashMap<String, Boolean>()
    @Volatile var lastError: String? = null
}

/** Each cached filename identifies the bytes, never merely the asset basename. */
internal fun verifiedAssetFile(
    assets: AssetManager,
    directory: File,
    lookupKey: String,
    assetKey: String,
    expectedHash: String? = null
): File {
    directory.mkdirs()
    val temporary = File.createTempFile("preparing-", ".tmp", directory)
    try {
        val digest = MessageDigest.getInstance("SHA-256")
        assets.open(lookupKey).use { input ->
            temporary.outputStream().use { output ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                    output.write(buffer, 0, count)
                }
            }
        }
        val hash = digest.digest().joinToString("") { "%02x".format(it) }
        require(expectedHash == null || hash.equals(expectedHash, ignoreCase = true)) {
            "Asset SHA-256 mismatch: $assetKey"
        }
        val extension = assetKey.substringAfterLast('.', "audio").filter { it.isLetterOrDigit() }
        val target = File(directory, "$hash.$extension")
        if (target.exists()) {
            val cachedDigest = MessageDigest.getInstance("SHA-256")
            target.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    cachedDigest.update(buffer, 0, count)
                }
            }
            val cachedHash = cachedDigest.digest().joinToString("") { "%02x".format(it) }
            if (cachedHash == hash) return target
            check(target.delete()) { "Cannot replace corrupt cached asset" }
        }
        check(temporary.renameTo(target)) { "Cannot install verified cached asset" }
        return target
    } finally {
        temporary.delete()
    }
}

internal fun nativeOutputDiagnostics(context: Context): Map<String, Any?> {
    val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    val devices = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
    // Do not silently accept headphones, Bluetooth, HDMI, USB, or a remote route.
    val external = devices.any {
        it.type != AudioDeviceInfo.TYPE_BUILTIN_SPEAKER &&
            it.type != AudioDeviceInfo.TYPE_BUILTIN_EARPIECE &&
            it.type != AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE &&
            it.type != AudioDeviceInfo.TYPE_TELEPHONY
    }
    val speaker = devices.any {
        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER ||
            it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE
    }
    val volume = audio.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() /
        audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
    val permission = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
        PackageManager.PERMISSION_GRANTED
    val hasTorch = runCatching {
        val camera = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
        camera.cameraIdList.any {
            camera.getCameraCharacteristics(it).get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true &&
                TorchAvailability.cameras[it] == true
        }
    }.getOrDefault(false)
    val route = if (external) "external" else if (speaker) "speaker" else "unavailable"
    @Suppress("DEPRECATION")
    val packageInfo = context.packageManager.getPackageInfo(context.packageName, 0)
    @Suppress("DEPRECATION")
    val buildNumber = if (android.os.Build.VERSION.SDK_INT >= 28) {
        packageInfo.longVersionCode.toString()
    } else {
        packageInfo.versionCode.toString()
    }
    return mapOf(
        "audioRoute" to route,
        "outputRoute" to if (route == "speaker") "builtInSpeaker" else route,
        "outputVolume" to volume,
        "outputReady" to (speaker && !external && volume > 0 && audio.mode == AudioManager.MODE_NORMAL),
        "torchAvailable" to (hasTorch && permission),
        "lastTorchError" to TorchAvailability.lastError,
        "cameraPermission" to permission,
        "appVersion" to (packageInfo.versionName ?: "unknown"),
        "buildNumber" to buildNumber,
        "beatTransportCapability" to "android-native-monotonic-1"
    )
}

/** MediaPlayer operations stay on one Looper; cue execution never decodes a new asset. */
internal class ElectronicsClipManager(context: Context) {
    private val appContext = context.applicationContext
    private val directory = File(appContext.cacheDir, "electronicsEventClips-v2")
    private val thread = HandlerThread("FlashlightsPreparedAudio").apply { start() }
    private val handler = Handler(thread.looper)
    private val main = Handler(Looper.getMainLooper())
    private val generation = AtomicInteger(0)
    private val windowGeneration = AtomicInteger(0)
    private val lock = Any()
    private val prepared = mutableMapOf<String, MutableList<MediaPlayer>>()
    private val assetFiles = mutableMapOf<String, File>()
    private var desiredWindow: Set<String> = emptySet()
    private var windowKeys: List<String> = emptyList()
    private var windowStatus = "failed"
    private val active = mutableMapOf<MediaPlayer, String>()
    private val resetting = mutableSetOf<MediaPlayer>()
    private val pendingStarts = mutableMapOf<MediaPlayer, Runnable>()
    private var requested: List<String> = emptyList()
    private var preparedKeys: List<String> = emptyList()
    private var failures: List<Map<String, String>> = emptyList()
    private var status = "failed"
    private var initialised = false
    private var lastAsset: String? = null
    private var lastError: String? = null
    private var requestedStart: Long = 0
    private var delay: Long = 0
    private var scheduledWall: Long = 0
    private var startedWall: Long = 0
    private var startDrift: Long = 0
    private var released = false
    private val voiceGains = mutableMapOf<MediaPlayer, Float>()
    private val fades = mutableMapOf<MediaPlayer, Float>()
    private var componentMix = mapOf("electronics" to 1f)
    private fun component(key: String) = when {
        key.contains("cantamus-") -> "cantamus"
        key.contains("metronome") -> "metronome"
        key.contains("reference") -> "reference"
        key.contains("strings") -> "strings"
        else -> "electronics"
    }
    private fun updateVolume(player: MediaPlayer) {
        val gain = (voiceGains[player] ?: 0f) * (componentMix[component(active[player] ?: "")] ?: 0f) * (fades[player] ?: 1f)
        player.setVolume(gain, gain)
    }
    fun setComponentMix(values: Map<String, Float>, done: () -> Unit) {
        handler.post {
            componentMix = values
            active.keys.toList().forEach { runCatching { updateVolume(it) } }
            main.post(done)
        }
    }

    fun initialize(
        assetKeys: List<String>,
        hashes: Map<String, String>,
        callback: (Result<Map<String, Any?>>) -> Unit
    ) {
        val ticket = synchronized(lock) { generation.incrementAndGet() }
        windowGeneration.incrementAndGet()
        val keys = assetKeys.distinct()
        synchronized(lock) {
            requested = keys
            initialised = false
            status = "failed"
        }
        handler.post {
            stopPlayers()
            prepared.values.flatten().forEach { it.release() }
            prepared.clear()
            assetFiles.clear()
            resetting.clear()
            desiredWindow = emptySet()
            synchronized(lock) { windowKeys = emptyList(); windowStatus = "failed" }
            val errors = mutableListOf<Map<String, String>>()
            for (key in keys) {
                if (ticket != generation.get()) break
                try {
                    require(key.isNotBlank()) { "Empty asset key" }
                    require(hashes[key]?.matches(Regex("[0-9a-fA-F]{64}")) == true) {
                        "Missing valid SHA-256: $key"
                    }
                    val lookup = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(key)
                    val file = verifiedAssetFile(appContext.assets, directory, lookup, key, hashes[key])
                    // Verify decodability without keeping a decoder for every section.
                    makePlayer(file, key).release()
                    assetFiles[key] = file
                } catch (error: Exception) {
                    errors.add(mapOf("asset" to key, "reason" to (error.message ?: "Preparation failed")))
                }
            }
            val cancelled = ticket != generation.get()
            if (cancelled) {
                prepared.values.flatten().forEach { it.release() }
                prepared.clear()
                assetFiles.clear()
                errors.add(mapOf("asset" to "", "reason" to "Preparation cancelled by stop or new generation"))
            }
            synchronized(lock) {
                preparedKeys = assetFiles.keys.sorted()
                failures = errors
                status = when {
                    cancelled -> "failed"
                    preparedKeys.size == keys.size -> "ready"
                    preparedKeys.isEmpty() -> "failed"
                    else -> "partial"
                }
                initialised = status == "ready"
            }
            val result = diagnostics().toMutableMap().apply {
                put("status", status)
                put("count", preparedKeys.size)
                put("assets", preparedKeys)
                put("missing", keys.filterNot { it in preparedKeys })
            }
            main.post { callback(Result.success(result)) }
        }
    }

    fun prepareWindow(assetKeys: List<String>, callback: (Map<String, Any?>) -> Unit) {
        val ticket = generation.get()
        val windowTicket = windowGeneration.incrementAndGet()
        val keys = assetKeys.distinct()
        synchronized(lock) { windowStatus = "failed"; windowKeys = emptyList() }
        handler.post {
            val errors = mutableListOf<Map<String, String>>()
            val ready = mutableListOf<String>()
            try {
                check(keys.size <= 5) { "Prepare only current and next section assets" }
                check(synchronized(lock) { initialised }) { "Electronics inventory is not verified" }
                check(ticket == generation.get() && windowTicket == windowGeneration.get()) { "Preparation cancelled" }
                desiredWindow = keys.toSet()
                // Retain active tails, but release every idle decoder outside the new window.
                for ((key, players) in prepared.toMap()) {
                    if (key !in desiredWindow) {
                        players.filterNot { active.containsKey(it) }.toList().forEach { discard(it) }
                    }
                }
                for (key in keys) {
                    if (ticket != generation.get() || windowTicket != windowGeneration.get()) break
                    try {
                        val file = assetFiles[key] ?: error("Unverified asset: $key")
                        val players = prepared.getOrPut(key) { mutableListOf() }
                        while (players.size < if (keys.size <= 2) 2 else 1) players.add(makePlayer(file, key))
                        check(players.any { !active.containsKey(it) && !resetting.contains(it) }) {
                            "No prepared voice available for $key"
                        }
                        ready.add(key)
                    } catch (error: Exception) {
                        errors.add(mapOf("asset" to key, "reason" to (error.message ?: "Preparation failed")))
                    }
                }
            } catch (error: Exception) {
                errors.add(mapOf("asset" to "", "reason" to (error.message ?: "Preparation failed")))
            }
            val cancelled = ticket != generation.get() || windowTicket != windowGeneration.get()
            if (cancelled) ready.clear()
            val resultStatus = when {
                !cancelled && errors.isEmpty() && ready.size == keys.size -> "ready"
                ready.isEmpty() -> "failed"
                else -> "partial"
            }
            synchronized(lock) {
                windowKeys = ready.sorted()
                windowStatus = resultStatus
                if (resultStatus == "ready") lastError = null
            }
            val payload = mapOf("status" to resultStatus, "assets" to ready.sorted(),
                "missing" to keys.filterNot { it in ready }, "count" to ready.size, "failed" to errors)
            main.post { callback(payload) }
        }
    }

    private fun makePlayer(file: File, key: String): MediaPlayer {
        val player = MediaPlayer()
        try {
            player.setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            player.setDataSource(file.absolutePath)
            player.prepare()
            player.setOnSeekCompleteListener { reset -> resetting.remove(reset) }
            player.setOnCompletionListener { completed -> recycle(completed) }
            player.setOnErrorListener { failed, what, extra ->
                synchronized(lock) {
                    lastError = "Playback error $what/$extra for $key"
                    windowStatus = "failed"
                }
                discard(failed)
                true
            }
            return player
        } catch (error: Exception) {
            player.release()
            throw error
        }
    }

    fun play(
        assetKey: String,
        volume: Float,
        startDelayMs: Long,
        requestedStartAtMs: Long?,
        offsetSeconds: Double = 0.0,
        fadeInSeconds: Double = 0.0,
        callback: (Map<String, Any?>) -> Unit
    ) {
        val ticket = generation.get()
        val targetUptime = SystemClock.uptimeMillis() + startDelayMs.coerceAtLeast(0)
        val wall = System.currentTimeMillis() + startDelayMs.coerceAtLeast(0)
        handler.post {
            var mode = "failed"
            synchronized(lock) {
                lastAsset = assetKey
                requestedStart = requestedStartAtMs ?: 0
                delay = startDelayMs.coerceAtLeast(0)
                scheduledWall = wall
                lastError = null
            }
            try {
                check(ticket == generation.get() && !released) { "Playback cancelled" }
                check(synchronized(lock) { initialised }) { "Electronics library is not ready" }
                check(synchronized(lock) { windowStatus == "ready" && assetKey in windowKeys }) {
                    "Current and next section window is not ready"
                }
                check(nativeOutputDiagnostics(appContext)["outputReady"] == true) {
                    "Built-in speaker output with nonzero volume is required"
                }
                check(active.size < MAX_VOICES) { "Electronics overlap limit is $MAX_VOICES voices" }
                val player = prepared[assetKey]?.firstOrNull {
                    !active.containsKey(it) && !resetting.contains(it)
                }
                    ?: error("Asset is not prepared or all its voices are busy: $assetKey")
                require(offsetSeconds.isFinite() && offsetSeconds >= 0 && offsetSeconds * 1000 < player.duration) { "Invalid audio seek" }
                synchronized(lock) { active[player] = assetKey }
                voiceGains[player] = volume.coerceIn(0f, 1f)
                fades[player] = if (fadeInSeconds > 0) 0f else 1f
                updateVolume(player)
                val start = Runnable {
                    try {
                        check(nativeOutputDiagnostics(appContext)["outputReady"] == true) { "Speaker output changed" }
                        synchronized(lock) {
                            if (ticket != generation.get() || !active.containsKey(player)) return@Runnable
                            check(SystemClock.uptimeMillis() - targetUptime <= MAX_START_LATENESS_MS) {
                                "Stale audio start dropped after native queue delay"
                            }
                            player.start()
                            if (fadeInSeconds > 0) {
                                val fadeMs = (fadeInSeconds.coerceIn(0.0, 0.2) * 1000).toLong()
                                for (step in 1..8) handler.postDelayed({
                                    if (ticket == generation.get() && active.containsKey(player)) {
                                        fades[player] = step / 8f
                                        runCatching { updateVolume(player) }
                                    }
                                }, fadeMs * step / 8)
                            }
                            startedWall = System.currentTimeMillis()
                            startDrift = SystemClock.uptimeMillis() - targetUptime
                        }
                        pendingStarts.remove(player)
                    } catch (error: Exception) {
                        synchronized(lock) {
                            lastError = error.message ?: "Start failed"
                            windowStatus = "failed"
                        }
                        recycle(player)
                    }
                }
                pendingStarts[player] = start
                // Seek asynchronously before the absolute native deadline. Late seeks fail closed.
                player.setOnSeekCompleteListener {
                    resetting.remove(player)
                    if (ticket == generation.get() && active.containsKey(player)) {
                        handler.postAtTime(start, targetUptime.coerceAtLeast(SystemClock.uptimeMillis()))
                    }
                }
                if (offsetSeconds > 0) {
                    resetting.add(player)
                    if (android.os.Build.VERSION.SDK_INT >= 26) player.seekTo((offsetSeconds * 1000).toLong(), MediaPlayer.SEEK_CLOSEST)
                    else @Suppress("DEPRECATION") player.seekTo((offsetSeconds * 1000).toInt())
                } else handler.postAtTime(start, targetUptime.coerceAtLeast(SystemClock.uptimeMillis()))
                mode = "scheduled"
            } catch (error: Exception) {
                synchronized(lock) {
                    lastError = error.message ?: "Playback failed"
                    windowStatus = "failed"
                }
            }
            val payload = synchronized(lock) {
                mapOf("mode" to mode, "assetKey" to assetKey,
                    "scheduledDelayMs" to delay, "requestedStartAtMs" to requestedStart,
                    "scheduledStartAtMs" to scheduledWall, "lastKnownStartDriftMs" to startDrift,
                    "error" to lastError)
            }
            main.post { callback(payload) }
        }
    }

    fun stopAll(done: (() -> Unit)? = null) {
        // Invalidate immediately, including preparation that has not returned to its Looper.
        synchronized(lock) { generation.incrementAndGet() }
        windowGeneration.incrementAndGet()
        handler.postAtFrontOfQueue { stopPlayers(); if (done != null) main.post(done) }
    }

    private fun stopPlayers() {
        pendingStarts.values.forEach { handler.removeCallbacks(it) }
        pendingStarts.clear()
        active.keys.toList().forEach { recycle(it) }
    }

    private fun recycle(player: MediaPlayer) {
        pendingStarts.remove(player)?.let { handler.removeCallbacks(it) }
        synchronized(lock) { active.remove(player) }
        voiceGains.remove(player); fades.remove(player)
        player.setOnSeekCompleteListener { resetting.remove(it) }
        val key = prepared.entries.firstOrNull { player in it.value }?.key
        if (key !in desiredWindow) { discard(player); return }
        try {
            if (player.isPlaying) player.pause()
            resetting.add(player)
            player.seekTo(0)
        } catch (error: Exception) {
            synchronized(lock) {
                lastError = error.message ?: "Cannot reset prepared player"
                initialised = false
                status = "failed"
                windowStatus = "failed"
            }
            discard(player)
        }
    }

    private fun discard(player: MediaPlayer) {
        pendingStarts.remove(player)?.let { handler.removeCallbacks(it) }
        synchronized(lock) { active.remove(player) }
        voiceGains.remove(player); fades.remove(player)
        player.setOnSeekCompleteListener { resetting.remove(it) }
        resetting.remove(player)
        prepared.values.forEach { it.remove(player) }
        player.release()
    }

    fun diagnostics(): Map<String, Any?> = synchronized(lock) {
        mapOf("electronicsStatus" to status, "electronicsInitialised" to initialised,
            "electronicsAssets" to preparedKeys.size, "electronicsRequested" to requested.size,
            "electronicsAssetKeys" to preparedKeys, "electronicsMissing" to requested.filterNot { it in preparedKeys },
            "electronicsFailed" to failures, "electronicsPlayers" to active.size,
            "electronicsVoiceLimit" to MAX_VOICES, "electronicsGeneration" to generation.get(),
            "electronicsWindowStatus" to windowStatus, "electronicsWindowAssets" to windowKeys,
            "lastElectronicsAssetKey" to lastAsset, "lastElectronicsError" to lastError,
            "lastElectronicsRequestedStartAtMs" to requestedStart,
            "lastElectronicsRequestedDelayMs" to delay, "lastElectronicsPlaybackScheduledAtMs" to scheduledWall,
            "lastElectronicsPlaybackStartedAtMs" to startedWall, "lastElectronicsStartDriftMs" to startDrift)
    }

    fun release() {
        synchronized(lock) { generation.incrementAndGet() }
        windowGeneration.incrementAndGet()
        handler.postAtFrontOfQueue {
            released = true
            stopPlayers()
            prepared.values.flatten().forEach { it.release() }
            prepared.clear()
            assetFiles.clear()
            synchronized(lock) { initialised = false; status = "failed"; preparedKeys = emptyList() }
            thread.quitSafely()
        }
    }

    companion object {
        private const val MAX_VOICES = 5
        private const val MAX_START_LATENESS_MS = 250L
    }
}
