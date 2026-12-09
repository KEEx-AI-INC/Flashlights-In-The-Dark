package ai.keex.flashlights_client

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class LiveTapTimingTest {
    private fun rejected(action: () -> Unit) {
        try { action(); fail("Invalid timing was accepted") } catch (_: IllegalArgumentException) { }
    }
    @Test fun clockSignBoundsAndExpiry() {
        val clock = LiveTapClock.measure(110.0, 100.005, 100.006, 110.011)
        assertEquals(10.0, clock.receiverMinusHost, 1e-9)
        assertEquals(.0051, clock.uncertainty, 1e-9)
        assertTrue(100.011 in clock.hostBounds(110.011))
        clock.hostBounds(115.011)
        rejected { clock.hostBounds(115.012) }
        rejected { clock.hostBounds(110.010) }
        rejected { LiveTapClock.measure(110.0, 100.005, 100.006, 110.1) }
        rejected { LiveTapClock.measure(110.0, 100.006, 100.005, 110.01) }
        rejected { LiveTapClock.measure(Double.NaN, 100.0, 100.0, 110.0) }
    }
    @Test fun lightFollowsActualSourceAcrossTempoChangesAndStops() {
        val plan = LiveTapLightPlan(listOf(0.0 to 0.0, 1.0 to 1.0, 2.0 to .4, 3.0 to 0.0), 4.0)
        assertEquals(0.0, plan.levelAt(.999), 0.0)
        assertEquals(1.0, plan.levelAt(1.0), 0.0)
        assertEquals(.4, plan.levelAt(2.0), 0.0)
        // Faster/slower progression changes only the native source supplied here.
        for (rate in listOf(.6, 1.0, 1.18)) {
            for (tick in 0..400) {
                val source = tick * .01 * rate
                val sample = LiveTapPresentedSample(7, source, 100.0, .002, true)
                assertEquals(plan.levelAt(source), sample.lightLevel(plan, 7, 100.01), 0.0)
            }
        }
        val lit = LiveTapPresentedSample(7, 1.5, 100.0, .002, true)
        assertEquals(0.0, lit.lightLevel(plan, 8, 100.01), 0.0)
        assertEquals(0.0, lit.lightLevel(plan, 7, 100.051), 0.0)
        assertEquals(0.0, lit.lightLevel(plan, 7, 99.9), 0.0)
        assertEquals(0.0, lit.copy(playing=false).lightLevel(plan, 7, 100.01), 0.0)
        assertEquals(0.0, lit.copy(uncertainty=.021).lightLevel(plan, 7, 100.01), 0.0)
        assertEquals(0.0, plan.levelAt(4.0), 0.0)
        assertEquals(0.0, plan.levelAt(Double.NaN), 0.0)
    }
    @Test fun rejectMalformedLightPlans() {
        rejected { LiveTapLightPlan(emptyList(), 4.0) }
        rejected { LiveTapLightPlan(listOf(1.0 to 1.0, 1.0 to 0.0), 4.0) }
        rejected { LiveTapLightPlan(listOf(2.0 to 1.0, 1.0 to 0.0), 4.0) }
        rejected { LiveTapLightPlan(listOf(0.0 to 1.1), 4.0) }
        rejected { LiveTapLightPlan(listOf(0.0 to 1.0), Double.NaN) }
    }
    @Test fun nativeAndroidPlayerChangesTempoWithoutChangingPitchAndStops() {
        val context = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().targetContext
        val manifest = org.json.JSONObject(context.assets.open("flutter_assets/assets/beat_transport_android.json").bufferedReader().readText())
        val path = manifest.getJSONObject("audio").getJSONObject("stereo").getString("file")
        val player = android.media.MediaPlayer()
        try {
            player.setAudioAttributes(android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC).build())
            context.assets.openFd("flutter_assets/$path").use {
                player.setDataSource(it.fileDescriptor, it.startOffset, it.length)
            }
            player.prepare()
            player.setVolume(.1f, .1f)
            player.start()
            Thread.sleep(300)
            for (rate in listOf(.65f, 1.15f, .9f)) {
                player.playbackParams = android.media.PlaybackParams().setSpeed(rate).setPitch(1f)
                Thread.sleep(250)
                val sourceBefore = player.currentPosition
                val before = android.os.SystemClock.elapsedRealtime()
                Thread.sleep(1000)
                val elapsed = android.os.SystemClock.elapsedRealtime() - before
                val advanced = player.currentPosition - sourceBefore
                assertTrue("Native source did not follow rate $rate: $advanced / $elapsed", kotlin.math.abs(advanced - elapsed * rate) < 150)
                assertEquals(1f, player.playbackParams.pitch, .001f)
            }
            player.pause()
            val stopped = player.currentPosition
            Thread.sleep(250)
            assertEquals("Paused native source must not advance", stopped, player.currentPosition)
            player.stop()
        } finally { player.release() }
        // Native media capability only. This does not qualify source-zero
        // scheduling, the live TCP receiver, acoustics, or physical torch output.
    }

}
