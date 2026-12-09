package ai.keex.flashlights_client

import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.runner.RunWith
import org.junit.Test
import org.junit.Assert.*
import android.media.AudioManager
import android.content.Context
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Runs against real Android decoders and players. Emulator output is not physical timing evidence. */
@Suppress("DEPRECATION")
@RunWith(AndroidJUnit4::class)
class NativeRehearsalTest {
    private fun <T> awaitResult(action: ((T) -> Unit) -> Unit): T {
        val latch = CountDownLatch(1)
        var value: T? = null
        action { value = it; latch.countDown() }
        assertTrue("Native callback timed out", latch.await(120, TimeUnit.SECONDS))
        @Suppress("UNCHECKED_CAST") return value as T
    }
    @Test fun testAvailableSourcesSeekMixStopAndRestart() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            io.flutter.FlutterInjector.instance().flutterLoader().startInitialization(context)
            io.flutter.FlutterInjector.instance().flutterLoader().ensureInitializationComplete(context, null)
        }
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        audio.setStreamVolume(AudioManager.STREAM_MUSIC, 4, 0)
        val engine = ElectronicsClipManager(context)
        val primers = ScheduledPrimerEngine(context)
        try {
            val packageJson = JSONObject(context.assets.open("flutter_assets/assets/beat_transport_android.json").bufferedReader().readText())
            val stems = packageJson.getJSONObject("stems")
            val sources = listOf(packageJson.getJSONObject("audio").getJSONObject("stereo"),
                stems.getJSONObject("tenor_l"), stems.getJSONObject("metronome"), stems.getJSONObject("reference"))
            val keys = sources.map { it.getString("file") }
            val hashes = sources.associate { it.getString("file") to it.getString("sha256") }
            val initialized = awaitResult<Result<Map<String, Any?>>> { engine.initialize(keys, hashes, it) }.getOrThrow()
            assertEquals(initialized.toString(), "ready", initialized["status"])
            val window = awaitResult<Map<String, Any?>> { engine.prepareWindow(keys, it) }
            assertEquals(window.toString(), "ready", window["status"])
            awaitResult<Unit> { cb -> engine.setComponentMix(mapOf("electronics" to .1f, "cantamus" to .1f, "metronome" to .1f, "reference" to .1f)) { cb(Unit) } }
            for (key in keys) {
                val started = awaitResult<Map<String, Any?>> { engine.play(key, .2f, 800, null, 30.0, .08, it) }
                assertEquals(started.toString(), "scheduled", started["mode"])
            }
            Thread.sleep(1400)
            val running = engine.diagnostics()
            assertEquals(running.toString(), keys.size, running["electronicsPlayers"])
            assertNull(running.toString(), running["lastElectronicsError"])
            assertTrue((running["lastElectronicsPlaybackStartedAtMs"] as Long) > 0)
            awaitResult<Unit> { cb -> engine.setComponentMix(mapOf("electronics" to 0f, "cantamus" to .1f)) { cb(Unit) } }
            awaitResult<Unit> { cb -> engine.stopAll { cb(Unit) } }
            assertEquals(0, engine.diagnostics()["electronicsPlayers"])
            Thread.sleep(100)
            val restart = awaitResult<Map<String, Any?>> { engine.play(keys[0], .1f, 600, null, 60.0, .08, it) }
            assertEquals(restart.toString(), "scheduled", restart["mode"])
            awaitResult<Unit> { cb -> engine.stopAll { cb(Unit) } }
            Thread.sleep(850)
            assertEquals("STOP must cancel pending starts", 0, engine.diagnostics()["electronicsPlayers"])
            val bank = JSONObject(context.assets.open("flutter_assets/assets/primer_banks.json").bufferedReader().readText())
            val primerKeys = bank.getJSONObject("assets").keys().asSequence().toList().sorted()
            assertEquals("Both approved normal/dry banks", 94, primerKeys.size)
            val preparationStarted = android.os.SystemClock.elapsedRealtime()
            val prepared = awaitResult<Result<Map<String, Any?>>> { primers.initialize(primerKeys, it) }.getOrThrow()
            assertEquals("ready", prepared["status"])
            android.util.Log.i("FlockNativeTest", "Full primer bank: ${primerKeys.size} assets, ${android.os.SystemClock.elapsedRealtime() - preparationStarted} ms")
            for (key in primerKeys.take(2)) {
                val start = awaitResult<Map<String, Any?>> { primers.play(key, .1f, .4, .1, it) }
                assertEquals(start.toString(), "scheduled", start["mode"])
                Thread.sleep(550)
                assertNull(primers.diagnostics().toString(), primers.diagnostics()["lastPrimerError"])
                awaitResult<Unit> { cb -> primers.stopAll { cb(Unit) } }
            }
        } finally { engine.release(); primers.release() }
    }
    @Test fun stopCancelsPreparationInsideDecoder() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            io.flutter.FlutterInjector.instance().flutterLoader().startInitialization(context)
            io.flutter.FlutterInjector.instance().flutterLoader().ensureInitializationComplete(context, null)
        }
        val bank = JSONObject(context.assets.open("flutter_assets/assets/primer_banks.json").bufferedReader().readText())
        val keys = bank.getJSONObject("assets").keys().asSequence().toList().sorted()
        val engine = ScheduledPrimerEngine(context)
        val prepared = CountDownLatch(1)
        val stopped = CountDownLatch(1)
        var preparation: Result<Map<String, Any?>>? = null
        try {
            engine.initialize(keys) { preparation = it; prepared.countDown() }
            Thread.sleep(20)
            engine.stopAll { stopped.countDown() }
            assertTrue("STOP waited for the whole bank", stopped.await(5, TimeUnit.SECONDS))
            assertTrue("Cancelled preparation did not complete", prepared.await(5, TimeUnit.SECONDS))
            assertTrue("Cancelled preparation became ready", preparation?.isFailure == true)
            assertEquals("failed", engine.diagnostics()["status"])
        } finally { engine.release() }
    }

}
