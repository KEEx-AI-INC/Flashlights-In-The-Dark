package ai.keex.flashlights_client

import android.content.Context
import android.media.*
import android.os.*
import io.flutter.FlutterInjector
import java.io.ByteArrayOutputStream
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger

/** Decode at preparation, schedule on a dedicated native monotonic queue, never on Flutter's UI thread.
 * AudioTrack start is not a hardware-timestamped launch API: measured device latency remains required.
 */
internal class ScheduledPrimerEngine(context: Context) {
    private val context = context.applicationContext
    private val worker = HandlerThread("FlashlightsPrimerClock", Process.THREAD_PRIORITY_AUDIO).apply { start() }
    private val handler = Handler(worker.looper)
    private val main = Handler(Looper.getMainLooper())
    private val epoch = AtomicInteger()
    private data class Sample(val pcm: ByteArray, val rate: Int, val channels: Int)
    private data class Voice(val track: AudioTrack, val gain: Float, val ticket: Int)
    private val samples = mutableMapOf<String, Sample>()
    private val voices = mutableListOf<Voice>()
    @Volatile private var ready = false
    @Volatile private var keys = emptyList<String>()
    @Volatile private var mix = 1f
    @Volatile private var lastError: String? = null
    @Volatile private var driftMs = 0L
    private fun canonical(key: String) = key.substringAfterLast('/')

    fun initialize(assets: List<String>, callback: (Result<Map<String, Any?>>) -> Unit) {
        val ticket = epoch.get()
        handler.post {
            val result = runCatching {
                if (!(ready && keys == assets.distinct())) {
                    ready = false
                    clearVoices()
                    samples.clear()
                    for (key in assets.distinct()) {
                        check(ticket == epoch.get()) { "Primer preparation stopped" }
                        samples[canonical(key)] = decode(key, ticket)
                    }
                    check(ticket == epoch.get()) { "Primer preparation stopped" }
                    keys = assets.distinct()
                    ready = true
                    lastError = null
                }
                diagnostics()
            }
            if (result.isFailure) { ready = false; lastError = result.exceptionOrNull()?.message }
            main.post { callback(result) }
        }
    }

    fun play(fileName: String, gain: Float, delaySeconds: Double, offsetSeconds: Double,
             callback: (Map<String, Any?>) -> Unit) {
        val ticket = epoch.get()
        val target = SystemClock.uptimeMillis() + (delaySeconds * 1000).toLong()
        handler.post {
            val result = runCatching {
                require(gain.isFinite() && delaySeconds.isFinite() && offsetSeconds.isFinite() && offsetSeconds >= 0)
                check(ticket == epoch.get() && ready) { "Primers not prepared or stopped" }
                check(nativeOutputDiagnostics(context)["outputReady"] == true) { "Built-in speaker required" }
                val sample = samples[canonical(fileName)] ?: error("Unprepared primer $fileName")
                check(voices.size < 24) { "Primer voice limit reached" }
                val frame = (offsetSeconds * sample.rate).toInt()
                val frames = sample.pcm.size / (sample.channels * 2)
                require(frame in 0 until frames) { "Primer seek outside sample" }
                val track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                    .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(sample.rate)
                        .setChannelMask(if (sample.channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO).build())
                    .setTransferMode(AudioTrack.MODE_STATIC).setBufferSizeInBytes(sample.pcm.size).build()
                try {
                    check(track.state != AudioTrack.STATE_UNINITIALIZED)
                    check(track.write(sample.pcm, 0, sample.pcm.size) == sample.pcm.size)
                    check(track.state == AudioTrack.STATE_INITIALIZED)
                    check(track.setPlaybackHeadPosition(frame) == AudioTrack.SUCCESS)
                    val voice = Voice(track, gain.coerceIn(0f, 1f), ticket)
                    voices.add(voice)
                    val start = Runnable {
                        if (ticket != epoch.get()) { remove(voice); return@Runnable }
                        val late = SystemClock.uptimeMillis() - target
                        if (late > 50 || nativeOutputDiagnostics(context)["outputReady"] != true) {
                            lastError = "Late primer or unavailable speaker; attack skipped"
                            remove(voice); return@Runnable
                        }
                        runCatching { track.setVolume(voice.gain * mix); track.play(); driftMs = late }
                            .onFailure { lastError = it.message; remove(voice) }
                        handler.postDelayed({ remove(voice) }, (frames-frame) * 1000L / sample.rate + 100)
                    }
                    handler.postAtTime(start, target.coerceAtLeast(SystemClock.uptimeMillis()))
                } catch (e: Exception) { track.release(); throw e }
                mapOf<String, Any?>("mode" to "scheduled", "assetKey" to fileName)
            }.getOrElse { lastError = it.message; mapOf("mode" to "failed", "error" to it.message) }
            main.post { callback(result) }
        }
    }
    fun setMixGain(value: Float, done: () -> Unit) {
        mix = value.coerceIn(0f, 1f)
        handler.post { voices.forEach { runCatching { it.track.setVolume(it.gain * mix) } }; main.post(done) }
    }
    fun stopAll(done: (() -> Unit)? = null) { epoch.incrementAndGet(); handler.postAtFrontOfQueue { clearVoices(); if (done != null) main.post(done) } }
    private fun remove(voice: Voice) { if (voices.remove(voice)) { runCatching { voice.track.stop() }; voice.track.release() } }
    private fun clearVoices() { voices.toList().forEach { remove(it) } }
    fun diagnostics(): Map<String, Any?> = mapOf("status" to if(ready) "ready" else "failed", "assets" to keys,
        "count" to keys.size, "primerStatus" to if(ready) "ready" else "failed", "primerAssetKeys" to keys,
        "lastPrimerError" to lastError, "lastPrimerNativeQueueDriftMs" to driftMs,
        "scheduledAudioCapability" to "android-native-monotonic-1")
    fun release() { stopAll(); handler.post { samples.clear(); ready = false; worker.quitSafely() } }

    private fun decode(key: String, ticket: Int): Sample {
        check(ticket == epoch.get()) { "Primer preparation stopped" }
        val lookup = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset(key)
        val file = verifiedAssetFile(context.assets, java.io.File(context.cacheDir,"primerPCMSource"), lookup, key)
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(file.absolutePath)
            val index = (0 until extractor.trackCount).first { extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true }
            extractor.selectTrack(index)
            val format = extractor.getTrackFormat(index)
            codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec.configure(format, null, null, 0); codec.start()
            var rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var encoding = AudioFormat.ENCODING_PCM_16BIT
            val output = ByteArrayOutputStream()
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            val deadline = SystemClock.elapsedRealtime() + 15000
            while (true) {
                check(ticket == epoch.get()) { "Primer preparation stopped" }
                check(SystemClock.elapsedRealtime() < deadline) { "Primer decoder timeout" }
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(0)
                    if (i >= 0) {
                        val buffer = codec.getInputBuffer(i)!!
                        val size = extractor.readSampleData(buffer, 0)
                        if (size < 0) { codec.queueInputBuffer(i,0,0,0,MediaCodec.BUFFER_FLAG_END_OF_STREAM); inputDone=true }
                        else { codec.queueInputBuffer(i,0,size,extractor.sampleTime,0); extractor.advance() }
                    }
                }
                val i = codec.dequeueOutputBuffer(info, 1000)
                if (i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = codec.outputFormat
                    rate=f.getInteger(MediaFormat.KEY_SAMPLE_RATE); channels=f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    encoding=if(f.containsKey(MediaFormat.KEY_PCM_ENCODING)) f.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT
                } else if (i >= 0) {
                    val b=codec.getOutputBuffer(i)!!; b.position(info.offset); b.limit(info.offset+info.size)
                    if (encoding == AudioFormat.ENCODING_PCM_FLOAT) {
                        b.order(ByteOrder.LITTLE_ENDIAN)
                        while(b.remaining()>=4) { val v=(b.float.coerceIn(-1f,1f)*32767).toInt(); output.write(v and 255); output.write((v shr 8) and 255) }
                    } else { check(encoding == AudioFormat.ENCODING_PCM_16BIT); val bytes=ByteArray(info.size); b.get(bytes); output.write(bytes) }
                    codec.releaseOutputBuffer(i,false)
                    if(info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
            check(channels in 1..2 && output.size()>0) { "Unsupported primer PCM" }
            return Sample(output.toByteArray(),rate,channels)
        } finally { runCatching { codec?.stop() }; codec?.release(); extractor.release() }
    }
}
