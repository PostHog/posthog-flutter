package com.posthog.flutter

import android.os.Looper
import com.posthog.PostHog
import com.posthog.android.PostHogAndroidConfig
import com.posthog.android.replay.PostHogReplayIntegration
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.ArgumentCaptor
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNotSame
import kotlin.test.assertSame
import kotlin.test.assertTrue

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class PosthogFlutterPluginSetupTest {
    private val plugin = PosthogFlutterPlugin()

    @After
    fun tearDown() {
        // close() doesn't stop the detector.
        plugin.onMethodCall(
            MethodCall("setCaptureNativeScreens", mapOf("enabled" to false)),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        shadowOf(Looper.getMainLooper()).idle()
        PostHog.close()
    }

    @Test
    fun setup_twice_keepsActiveReplayIntegration() {
        attach()
        val args = setupArgs(maskAllTexts = false, maskAllImages = false)

        setup(args)
        val active = activeReplayIntegration()
        setup(args)

        assertNotSame(PostHog.getConfig<PostHogAndroidConfig>(), plugin.lastBuiltConfig)
        assertSame(active, plugin.replayIntegration())
    }

    @Test
    fun setup_twice_reportsMaskFlagsFromActiveIntegration() {
        attach()

        setup(setupArgs(maskAllTexts = false, maskAllImages = false))
        setup(setupArgs(maskAllTexts = true, maskAllImages = true))

        val state = reportedState()
        assertEquals(false, state["maskAllTexts"])
        assertEquals(false, state["maskAllImages"])
    }

    @Test
    fun setup_afterClose_usesNewActiveConfig() {
        attach()
        setup(setupArgs(maskAllTexts = false, maskAllImages = false))
        val first = activeReplayIntegration()
        assertSame(first, plugin.replayIntegration())

        plugin.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
        setup(setupArgs(maskAllTexts = true, maskAllImages = true))

        val second = activeReplayIntegration()
        assertNotSame(first, second)
        assertSame(second, plugin.replayIntegration())
        val state = reportedState()
        assertEquals(true, state["maskAllTexts"])
        assertEquals(true, state["maskAllImages"])
    }

    @Test
    fun setup_withReplayOff_startsDetectorForLaterManualRecording() {
        attach()

        setup(setupArgs(sessionReplay = false, captureNativeScreens = true))
        shadowOf(Looper.getMainLooper()).idle()

        assertTrue(plugin.occlusionDetectorRunning)
        assertNotNull(plugin.replayIntegration())
    }

    @Test
    fun setup_withNativeScreensOff_leavesDetectorStopped() {
        attach()

        setup(setupArgs(sessionReplay = true, captureNativeScreens = false))
        shadowOf(Looper.getMainLooper()).idle()

        assertFalse(plugin.occlusionDetectorRunning)
    }

    private fun activeReplayIntegration(): PostHogReplayIntegration {
        val config = assertNotNull(PostHog.getConfig<PostHogAndroidConfig>())
        assertSame(config, plugin.lastBuiltConfig)
        return config.integrations.filterIsInstance<PostHogReplayIntegration>().first()
    }

    private fun setupArgs(
        maskAllTexts: Boolean = false,
        maskAllImages: Boolean = false,
        sessionReplay: Boolean = true,
        captureNativeScreens: Boolean = false,
    ): Map<String, Any> =
        mapOf(
            "projectToken" to "setup-test-token",
            "host" to "http://127.0.0.1:1",
            "sessionReplay" to sessionReplay,
            "preloadFeatureFlags" to false,
            "captureApplicationLifecycleEvents" to false,
            "sessionReplayConfig" to
                mapOf(
                    "maskAllTexts" to maskAllTexts,
                    "maskAllImages" to maskAllImages,
                    "captureNativeScreens" to captureNativeScreens,
                ),
        )

    private fun setup(args: Map<String, Any>) {
        plugin.onMethodCall(MethodCall("setup", args), Mockito.mock(MethodChannel.Result::class.java))
    }

    private fun reportedState(): Map<*, *> {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("getSessionReplayState", null), result)
        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        return captor.value
    }

    @Suppress("DEPRECATION")
    private fun attach() {
        val binding = Mockito.mock(FlutterPlugin.FlutterPluginBinding::class.java)
        Mockito.`when`(binding.applicationContext).thenReturn(RuntimeEnvironment.getApplication())
        Mockito.`when`(binding.binaryMessenger).thenReturn(Mockito.mock(BinaryMessenger::class.java))
        Mockito.`when`(binding.flutterEngine).thenReturn(Mockito.mock(FlutterEngine::class.java))
        plugin.onAttachedToEngine(binding)
    }
}
