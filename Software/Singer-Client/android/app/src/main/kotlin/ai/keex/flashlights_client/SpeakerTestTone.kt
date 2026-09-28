package ai.keex.flashlights_client

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import kotlin.math.PI
import kotlin.math.sin

/** Explicit singer check: a quiet, bounded 440-Hz tone independent of show assets. */
internal class SpeakerTestTone(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private var track: AudioTrack? = null
    private var generation = 0

    fun play(volume: Float, durationMs: Int): Map<String, Any?> {
        stop()
        return try {
            check(nativeOutputDiagnostics(context)["outputReady"] == true) {
                "Built-in speaker output with nonzero volume is required"
            }
            val duration = durationMs.coerceIn(50, 500)
            val samples = ShortArray(48 * duration) { index ->
                val fade = minOf(1.0, index / 240.0, (48 * duration - index - 1) / 240.0)
                (sin(2 * PI * 440 * index / 48000) * 32767 * fade).toInt().toShort()
            }
            val player = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(48000)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STATIC)
                .setBufferSizeInBytes(samples.size * 2).build()
            track = player
            check(player.write(samples, 0, samples.size) == samples.size) { "Cannot prepare speaker test" }
            player.setVolume(volume.coerceIn(0f, 0.2f))
            player.play()
            val ticket = generation
            handler.postDelayed({ if (ticket == generation) stop() }, duration.toLong())
            mapOf("mode" to "immediate", "durationMs" to duration)
        } catch (error: Exception) {
            stop()
            mapOf("mode" to "failed", "error" to (error.message ?: "Speaker test failed"))
        }
    }

    fun stop() {
        generation += 1
        handler.removeCallbacksAndMessages(null)
        track?.let { player ->
            runCatching { player.stop() }
            player.release()
        }
        track = null
    }
}
