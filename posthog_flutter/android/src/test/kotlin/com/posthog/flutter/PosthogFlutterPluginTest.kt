package com.posthog.flutter

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.BadParcelableException
import android.view.Window
import android.view.WindowManager
import com.google.firebase.FirebaseApp
import com.posthog.PostHog
import com.posthog.PostHogBeforeSend
import com.posthog.PostHogCompression
import com.posthog.PostHogConfig
import com.posthog.PostHogEvent
import com.posthog.android.replay.PostHogScreenshotColorMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import org.mockito.ArgumentCaptor
import org.mockito.Mockito
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

/*
 * This demonstrates a simple unit test of the Kotlin portion of this plugin's implementation.
 *
 * Once you have built the plugin's example app, you can run these tests from the command
 * line by running `./gradlew testDebugUnitTest` in the `example/android/` directory, or
 * you can run them directly from IDEs that support JUnit such as Android Studio.
 */

internal class PosthogFlutterPluginTest {
    @BeforeTest
    fun resetSharedRoute() {
        PosthogFlutterPlugin.resetPushIdentityRouteForTesting()
        PosthogFlutterPlugin.resetNativeBeforeSendForTesting()
    }

    @Test
    fun onMethodCall_identify_returnsExpectedValue() {
        val plugin = PosthogFlutterPlugin()

        var arguments = mapOf("userId" to "abc")

        val call = MethodCall("identify", arguments)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_alias_returnsExpectedValue() {
        val plugin = PosthogFlutterPlugin()

        var arguments = mapOf("alias" to "abc")

        val call = MethodCall("alias", arguments)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_sendMetaEvent_acknowledgesDetachedWorkWithoutSynchronousAttachedReply() {
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call = MethodCall("sendMetaEvent", mapOf("width" to 10, "height" to 20, "screen" to "Home"))

        // The stubbed looper drops posts; this case only checks submission.
        val whileAttached: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, whileAttached)
        Mockito.verify(whileAttached, Mockito.never()).success(null)

        plugin.onDetachedFromEngine(binding)

        val afterDetach: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, afterDetach)
        Mockito.verify(afterDetach).success(null)

        // No immediate drop reply proves the executor was recreated.
        plugin.onAttachedToEngine(binding)
        val afterReattach: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, afterReattach)
        Mockito.verify(afterReattach, Mockito.never()).success(null)
        plugin.onDetachedFromEngine(binding)
    }

    @Test
    fun networkCaptureGate_requiresRemoteEnabledAndReplayActive() {
        val plugin = PosthogFlutterPlugin()
        assertTrue(plugin.isNetworkCaptureEnabled(remoteEnabled = true, replayActive = true))
        assertFalse(plugin.isNetworkCaptureEnabled(remoteEnabled = false, replayActive = true))
        assertFalse(plugin.isNetworkCaptureEnabled(remoteEnabled = true, replayActive = false))
        assertTrue(plugin.isNetworkCaptureEnabled(remoteEnabled = null, replayActive = true))
    }

    @Test
    fun networkCaptureGate_isClosedWhenPostHogIsNotSetUp() {
        assertFalse(PosthogFlutterPlugin().isNetworkCaptureEnabled())
    }

    @Test
    fun onMethodCall_sendNetworkEvent_missingArguments_returnsError() {
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)

        PosthogFlutterPlugin().onMethodCall(MethodCall("sendNetworkEvent", mapOf("url" to "u")), mockResult)

        Mockito.verify(mockResult).error(Mockito.eq("INVALID_ARGUMENT"), Mockito.anyString(), Mockito.isNull())
    }

    private class NetworkCalls {
        val sent = java.util.Collections.synchronizedList(mutableListOf<List<Any?>>())
        val gateChecked = CountDownLatch(1)
        val done = CountDownLatch(1)
    }

    private fun pluginWithNetworkSeams(gateOpen: Boolean): Pair<PosthogFlutterPlugin, NetworkCalls> {
        val calls = NetworkCalls()
        val plugin = PosthogFlutterPlugin()
        plugin.networkCaptureGate = {
            calls.gateChecked.countDown()
            gateOpen
        }
        plugin.networkEventSender = { url, method, status, start, duration, size ->
            calls.sent.add(listOf(url, method, status, start, duration, size))
            calls.done.countDown()
        }
        return plugin to calls
    }

    private fun networkArgs(
        start: Number,
        duration: Number,
        size: Number?,
    ) = mapOf(
        "url" to "https://x.test/a?b=1",
        "method" to "POST",
        "statusCode" to 201,
        "startTimestampMs" to start,
        "durationMs" to duration,
        "transferSize" to size,
    )

    @Test
    fun onMethodCall_sendNetworkEvent_gateOpen_sendsParsedValuesForIntAndLongNumbers() {
        listOf(
            networkArgs(1000, 250, 512) to listOf<Any?>("https://x.test/a?b=1", "POST", 201, 1000L, 250L, 512L),
            networkArgs(1700000000000L, 250L, 512L) to listOf<Any?>("https://x.test/a?b=1", "POST", 201, 1700000000000L, 250L, 512L),
        ).forEach { (args, expected) ->
            val (plugin, calls) = pluginWithNetworkSeams(gateOpen = true)
            val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)

            plugin.onMethodCall(MethodCall("sendNetworkEvent", args), mockResult)

            Mockito.verify(mockResult).success(null)
            assertTrue(calls.done.await(5, TimeUnit.SECONDS))
            assertEquals(listOf(expected), calls.sent.toList())
        }
    }

    @Test
    fun onMethodCall_sendNetworkEvent_gateClosed_sendsNothing() {
        val (plugin, calls) = pluginWithNetworkSeams(gateOpen = false)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)

        plugin.onMethodCall(MethodCall("sendNetworkEvent", networkArgs(1000, 250, 512)), mockResult)

        Mockito.verify(mockResult).success(null)
        assertTrue(calls.gateChecked.await(5, TimeUnit.SECONDS))
        plugin.awaitSnapshotWork()
        assertTrue(calls.sent.isEmpty())
    }

    @Test
    fun onMethodCall_setCaptureNativeScreens_returnsSuccess() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("setCaptureNativeScreens", mapOf("enabled" to false))
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun setup_captureTouches_defaultsToTrue() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token", "sessionReplayConfig" to emptyMap<String, Any>())),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        assertTrue(assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig.captureTouches)
    }

    @Test
    fun setup_captureTouches_forwardsFalseWithoutDisablingReplay() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "sessionReplay" to true,
                    "sessionReplayConfig" to mapOf("captureTouches" to false),
                ),
            ),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        val config = assertNotNull(plugin.lastBuiltConfig)
        assertFalse(config.sessionReplayConfig.captureTouches)
        assertTrue(config.sessionReplay)
    }

    @Test
    fun setup_surveysDelegate_staysTheSameInstanceAcrossRepeatedSetup() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        val call = MethodCall("setup", mapOf("projectToken" to "test-token", "surveys" to true))

        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))
        val first = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate

        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))
        val second = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate

        // The native SDK keeps the delegate from the first setup, so a second instance here would
        // render nothing yet still receive every Dart survey action and reject it.
        assertSame(first, second)
    }

    @Test
    fun setup_surveysDelegate_reSetupAfterDetachRepointsTheChannel() {
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val binding = attach(plugin, messenger)
        val call = MethodCall("setup", mapOf("projectToken" to "test-token", "surveys" to true))
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))
        val first = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate
        plugin.onDetachedFromEngine(binding)

        val reattachedMessenger = Mockito.mock(BinaryMessenger::class.java)
        attach(plugin, reattachedMessenger)
        assertNull((first as PostHogFlutterSurveysDelegate).channel)
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        // The reused delegate must reach the engine that is attached now, not the detached one.
        val delegate = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate
        assertSame(first, delegate)
        assertNotNull((delegate as PostHogFlutterSurveysDelegate).channel).invokeMethod("hideSurveys", null)

        Mockito
            .verify(reattachedMessenger)
            .send(Mockito.eq("posthog_flutter"), Mockito.any(), Mockito.any())
        Mockito
            .verify(messenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())
    }

    @Test
    @Suppress("DEPRECATION")
    fun hotRestart_invalidatesTheSurveysChannelUntilSetupAndUnregistersOnDetach() {
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        val setup = MethodCall("setup", mapOf("projectToken" to "test-token", "surveys" to true))
        plugin.onMethodCall(setup, Mockito.mock(MethodChannel.Result::class.java))
        val delegate = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate as PostHogFlutterSurveysDelegate
        val listener = ArgumentCaptor.forClass(FlutterEngine.EngineLifecycleListener::class.java)
        Mockito.verify(binding.flutterEngine).addEngineLifecycleListener(listener.capture())

        listener.value.onPreEngineRestart()

        assertNull(delegate.channel)
        plugin.onMethodCall(setup, Mockito.mock(MethodChannel.Result::class.java))
        assertSame(delegate, assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate)
        assertNotNull(delegate.channel)
        plugin.onDetachedFromEngine(binding)
        Mockito.verify(binding.flutterEngine).removeEngineLifecycleListener(listener.value)
    }

    @Test
    fun detach_releasesSurveysChannel() {
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token", "surveys" to true)),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        val delegate = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate as PostHogFlutterSurveysDelegate

        plugin.onDetachedFromEngine(binding)

        assertNull(delegate.channel)
    }

    @Test
    fun close_releasesSurveysDelegateAndAllowsFreshSetupOnTheSameEngine() {
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        val setup = MethodCall("setup", mapOf("projectToken" to "test-token", "surveys" to true))
        plugin.onMethodCall(setup, Mockito.mock(MethodChannel.Result::class.java))
        val first = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate as PostHogFlutterSurveysDelegate

        val closed = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("close", null), closed)
        Mockito.verify(closed).success(null)
        assertNull(first.channel)

        val action = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("surveyAction", mapOf("type" to "shown")), action)
        Mockito.verify(action).error("InvalidArguments", "Survey delegate not available", null)

        plugin.onMethodCall(setup, Mockito.mock(MethodChannel.Result::class.java))
        val second = assertNotNull(plugin.lastBuiltConfig).surveysConfig.surveysDelegate as PostHogFlutterSurveysDelegate
        assertNotSame(first, second)
        assertNotNull(second.channel)
        plugin.onDetachedFromEngine(binding)
    }

    @Test
    fun setup_verifyScreenshotMaskAlignment_defaultsToFalse() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "sessionReplay" to true,
                    "sessionReplayConfig" to emptyMap<String, Any>(),
                ),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        assertFalse(assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig.verifyScreenshotMaskAlignment)
    }

    @Test
    fun setup_verifyScreenshotMaskAlignment_forwardsTrue() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "sessionReplay" to true,
                    "sessionReplayConfig" to mapOf("verifyScreenshotMaskAlignment" to true),
                ),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        assertTrue(assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig.verifyScreenshotMaskAlignment)
    }

    @Test
    fun setup_throttleDelayMs_forwardsToNativeReplayConfig() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "sessionReplay" to true,
                    "sessionReplayConfig" to mapOf("throttleDelayMs" to 2500),
                ),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        assertEquals(2500L, assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig.throttleDelayMs)
    }

    @Test
    fun setup_compression_defaultsToGzip() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf("projectToken" to "test-token"),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        assertEquals(PostHogCompression.GZIP, assertNotNull(plugin.lastBuiltConfig).compression)
    }

    @Test
    fun setup_compression_none_forwardsToNativeConfig() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "compression" to "none",
                ),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        assertEquals(PostHogCompression.NONE, assertNotNull(plugin.lastBuiltConfig).compression)
    }

    @Test
    fun setup_captureAiSettings_forwardToNativeConfig() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        val call =
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "captureAiCompression" to "none",
                    "captureAiMaxQueueSize" to 7,
                    "captureAiTimeoutSeconds" to 90,
                    "captureAiMaxEventBytes" to 1024,
                ),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))

        val config = assertNotNull(plugin.lastBuiltConfig)
        assertEquals(PostHogCompression.NONE, config.captureAiCompression)
        assertEquals(7, config.captureAiMaxQueueSize)
        assertEquals(90, config.captureAiTimeout)
        assertEquals(1024, config.captureAiMaxEventBytes)
    }

    @Test
    fun setup_captureAiSettings_unsetKeepNativeDefaults() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))

        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token")),
            Mockito.mock(MethodChannel.Result::class.java),
        )

        val config = assertNotNull(plugin.lastBuiltConfig)
        assertEquals(PostHogCompression.GZIP, config.captureAiCompression)
        assertEquals(PostHogConfig.DEFAULT_CAPTURE_AI_MAX_QUEUE_SIZE, config.captureAiMaxQueueSize)
        assertEquals(PostHogConfig.DEFAULT_CAPTURE_AI_TIMEOUT_SECONDS, config.captureAiTimeout)
        assertEquals(PostHogConfig.DEFAULT_CAPTURE_AI_MAX_EVENT_BYTES, config.captureAiMaxEventBytes)
    }

    /** Runs setup with [setupArgs] and returns a lookup from event name to its properties after the native beforeSend hooks. */
    private fun nativeBeforeSendAfterSetup(setupArgs: Map<String, Any>): (eventName: String) -> Map<String, Any>? {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(MethodCall("setup", setupArgs), Mockito.mock(MethodChannel.Result::class.java))
        val beforeSend = assertNotNull(plugin.lastBuiltConfig).beforeSendList
        return { eventName ->
            beforeSend
                .fold(PostHogEvent(eventName, "id", properties = mutableMapOf())) { event, hook ->
                    assertNotNull(hook.run(event))
                }.properties
        }
    }

    @Test
    fun setup_flutterVersion_addedOnlyToInstallAndUpdateEvents() {
        val propertiesOf = nativeBeforeSendAfterSetup(mapOf("projectToken" to "test-token", "flutterVersion" to "3.35.0"))

        assertEquals("3.35.0", propertiesOf("Application Installed")?.get("\$flutter_version"))
        assertEquals("3.35.0", propertiesOf("Application Updated")?.get("\$flutter_version"))
        assertNull(propertiesOf("Application Opened")?.get("\$flutter_version"))
        assertNull(propertiesOf("custom")?.get("\$flutter_version"))
    }

    @Test
    fun setup_addBeforeSend_runsAfterTheFlutterVersionHook() {
        val seen = mutableListOf<Any?>()
        PosthogFlutterPlugin.addBeforeSend { event ->
            seen.add(event.properties?.get("\$flutter_version"))
            null
        }
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token", "flutterVersion" to "3.35.0")),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        val beforeSend = assertNotNull(plugin.lastBuiltConfig).beforeSendList

        val result =
            beforeSend.fold<PostHogBeforeSend, PostHogEvent?>(
                PostHogEvent("Application Installed", "id", properties = mutableMapOf()),
            ) { event, hook -> event?.let { hook.run(it) } }

        assertNull(result)
        assertEquals(listOf<Any?>("3.35.0"), seen)
    }

    @Test
    fun runNativeBeforeSend_copiedEvent_keepsIncomingOptions() {
        var seen: Any? = null
        PosthogFlutterPlugin.addBeforeSend { event -> event.copy(event = "renamed") }
        PosthogFlutterPlugin.addBeforeSend { event ->
            seen = event.options?.get("process_person_profile")
            event
        }
        val event = PostHogEvent("custom", "id", properties = mutableMapOf())
        event.options = mutableMapOf("process_person_profile" to false)

        val result = assertNotNull(PosthogFlutterPlugin.runNativeBeforeSend(event))

        assertEquals(false, seen)
        assertEquals(false, result.options?.get("process_person_profile"))
    }

    @Test
    fun runNativeBeforeSend_copiedEvent_keepsPreviousHookOptions() {
        PosthogFlutterPlugin.addBeforeSend { event ->
            event.copy().also { it.options = mutableMapOf("cookieless_mode" to true) }
        }
        PosthogFlutterPlugin.addBeforeSend { event -> event.copy(event = "step2") }

        val result = assertNotNull(PosthogFlutterPlugin.runNativeBeforeSend(PostHogEvent("custom", "id", properties = mutableMapOf())))

        assertEquals("step2", result.event)
        assertEquals(true, result.options?.get("cookieless_mode"))
    }

    @Test
    fun runNativeBeforeSend_clearedOptionsAfterCopy_staysCleared() {
        PosthogFlutterPlugin.addBeforeSend { event -> event.copy(event = "renamed") }
        PosthogFlutterPlugin.addBeforeSend { event ->
            event.options = null
            event
        }
        val event = PostHogEvent("custom", "id", properties = mutableMapOf())
        event.options = mutableMapOf("process_person_profile" to false)

        val result = assertNotNull(PosthogFlutterPlugin.runNativeBeforeSend(event))

        assertNull(result.options)
        assertNull(event.options)
    }

    @Test
    fun setup_disableGeoIp_forwardsTrueToNativeConfig() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token", "disableGeoIp" to true)),
            Mockito.mock(MethodChannel.Result::class.java),
        )

        assertTrue(assertNotNull(plugin.lastBuiltConfig).disableGeoIp)
    }

    @Test
    fun setup_disableGeoIp_forwardsFalseToNativeConfig() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token", "disableGeoIp" to false)),
            Mockito.mock(MethodChannel.Result::class.java),
        )

        assertFalse(assertNotNull(plugin.lastBuiltConfig).disableGeoIp)
    }

    @Test
    fun setup_disableGeoIp_defaultsToFalse() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall("setup", mapOf("projectToken" to "test-token")),
            Mockito.mock(MethodChannel.Result::class.java),
        )

        assertFalse(assertNotNull(plugin.lastBuiltConfig).disableGeoIp)
    }

    @Test
    fun setup_screenshotControls_preserveDefaults() {
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        try {
            plugin.onMethodCall(
                MethodCall(
                    "setup",
                    mapOf(
                        "projectToken" to "test-token",
                        "sessionReplay" to true,
                        "sessionReplayConfig" to emptyMap<String, Any>(),
                    ),
                ),
                Mockito.mock(MethodChannel.Result::class.java),
            )

            val replay = assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig
            assertNull(replay.screenshotScale)
            assertEquals(30, replay.screenshotCompressionQuality)
            assertEquals(PostHogScreenshotColorMode.ARGB_8888, replay.screenshotColorMode)
        } finally {
            plugin.onDetachedFromEngine(binding)
        }
    }

    @Test
    fun setup_screenshotControls_forwardValuesAndNativeClamping() {
        for ((scale, quality) in listOf(0.333 to 75, 0.0 to -1, 2.0 to 101)) {
            val plugin = PosthogFlutterPlugin()
            val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
            try {
                plugin.onMethodCall(
                    MethodCall(
                        "setup",
                        mapOf(
                            "projectToken" to "test-token",
                            "sessionReplay" to true,
                            "sessionReplayConfig" to
                                mapOf(
                                    "captureNativeScreens" to true,
                                    "screenshotScale" to scale,
                                    "screenshotCompressionQuality" to quality,
                                    "screenshotColorMode" to "rgb565",
                                ),
                        ),
                    ),
                    Mockito.mock(MethodChannel.Result::class.java),
                )

                val replay = assertNotNull(plugin.lastBuiltConfig).sessionReplayConfig
                assertEquals(scale.toFloat().coerceIn(0.1f, 1f), replay.screenshotScale)
                assertEquals(quality.coerceIn(0, 100), replay.screenshotCompressionQuality)
                assertEquals(PostHogScreenshotColorMode.RGB_565, replay.screenshotColorMode)
            } finally {
                plugin.onDetachedFromEngine(binding)
            }
        }
    }

    @Test
    fun onMethodCall_captureLog_acknowledgesValidArguments() {
        val plugin = PosthogFlutterPlugin()

        val arguments =
            mapOf(
                "body" to "checkout completed",
                "level" to "warn",
                "attributes" to mapOf("order_id" to "ord_789"),
                "traceId" to "4bf92f3577b34da6a3ce929d0e0e4736",
                "spanId" to "00f067aa0ba902b7",
                "traceFlags" to 1,
            )

        val call = MethodCall("captureLog", arguments)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_captureLog_missingBody_returnsError() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("captureLog", mapOf<String, Any>())
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).error(
            Mockito.eq("PosthogFlutterException"),
            Mockito.any(),
            Mockito.isNull(),
        )
    }

    @Test
    fun onMethodCall_captureNativeScreenshots_noActivity_returnsEmptyList() {
        val plugin = PosthogFlutterPlugin()

        val call =
            MethodCall(
                "captureNativeScreenshots",
                mapOf("views" to listOf(mapOf("x" to 0, "y" to 0, "width" to 10, "height" to 10))),
            )
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(emptyList<ByteArray?>())
    }

    private fun attachActivityWithWindowFlags(plugin: PosthogFlutterPlugin): WindowManager.LayoutParams {
        val attributes = Mockito.mock(WindowManager.LayoutParams::class.java)
        val window = Mockito.mock(Window::class.java)
        Mockito.`when`(window.attributes).thenReturn(attributes)
        val activity = Mockito.mock(Activity::class.java)
        Mockito.`when`(activity.window).thenReturn(window)
        val binding = Mockito.mock(ActivityPluginBinding::class.java)
        Mockito.`when`(binding.activity).thenReturn(activity)
        plugin.onAttachedToActivity(binding)
        return attributes
    }

    private fun reportedState(plugin: PosthogFlutterPlugin): Map<*, *> {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("getSessionReplayState", null), result)
        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        return captor.value
    }

    private fun reportedSecure(plugin: PosthogFlutterPlugin): Any? {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("getSessionReplayState", null), result)
        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        return captor.value["secure"]
    }

    @Test
    fun getSessionReplayState_reportsTheWindowSecureFlag() {
        val plugin = PosthogFlutterPlugin()
        val attributes = attachActivityWithWindowFlags(plugin)

        assertEquals(false, reportedSecure(plugin))
        attributes.flags = WindowManager.LayoutParams.FLAG_SECURE
        assertEquals(true, reportedSecure(plugin))
    }

    @Test
    fun getSessionReplayState_includesResolvedMaskFlags() {
        val plugin = PosthogFlutterPlugin()
        plugin.resolvedMaskFlags = { false to true }

        val state = reportedState(plugin)

        assertEquals(false, state["maskAllTexts"])
        assertEquals(true, state["maskAllImages"])
    }

    @Test
    fun getSessionReplayState_omitsMaskFlagsWhenUnavailable() {
        val state = reportedState(PosthogFlutterPlugin())

        assertFalse(state.containsKey("maskAllTexts"))
        assertFalse(state.containsKey("maskAllImages"))
    }

    @Test
    fun getTracingIds_answersBothIdsInOneMap() {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        PosthogFlutterPlugin().onMethodCall(MethodCall("getTracingIds", null), result)

        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        assertEquals(setOf("distinctId", "sessionId", "optedOut"), captor.value.keys)
    }

    @Test
    fun getTracingIds_reportsOptedOutBeforeSetupAndAfterClose() {
        val plugin = PosthogFlutterPlugin()
        plugin.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
        assertEquals(true, tracingIds(plugin)["optedOut"])

        setUpNativeSdk()
        assertEquals(false, tracingIds(plugin)["optedOut"])

        plugin.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
        assertEquals(true, tracingIds(plugin)["optedOut"])
    }

    @Test
    fun getTracingIds_followsOptOutAndOptIn() {
        val plugin = PosthogFlutterPlugin()
        setUpNativeSdk()
        try {
            val optedIn = tracingIds(plugin)
            assertEquals(false, optedIn["optedOut"])
            assertTrue((optedIn["distinctId"] as String).isNotEmpty())

            plugin.onMethodCall(MethodCall("disable", null), Mockito.mock(MethodChannel.Result::class.java))
            assertEquals(true, tracingIds(plugin)["optedOut"])

            plugin.onMethodCall(MethodCall("enable", null), Mockito.mock(MethodChannel.Result::class.java))
            assertEquals(false, tracingIds(plugin)["optedOut"])
        } finally {
            plugin.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
        }
    }

    // PostHogAndroid.setup needs a real Context, so set up the core SDK the plugin reads from.
    private fun setUpNativeSdk() {
        PostHog.close()
        PostHog.setup(
            PostHogConfig("test-token", "http://127.0.0.1:1").apply {
                preloadFeatureFlags = false
            },
        )
    }

    private fun tracingIds(plugin: PosthogFlutterPlugin): Map<*, *> {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("getTracingIds", null), result)
        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        return captor.value
    }

    @Test
    fun setup_maskFlags_reachSessionReplayConfigWhenSessionReplayIsOff() {
        val plugin = PosthogFlutterPlugin()
        attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(
            MethodCall(
                "setup",
                mapOf(
                    "projectToken" to "test-token",
                    "sessionReplay" to false,
                    "sessionReplayConfig" to mapOf("maskAllTexts" to false, "maskAllImages" to false),
                ),
            ),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        val config = assertNotNull(plugin.lastBuiltConfig)
        assertFalse(config.sessionReplay)
        assertFalse(config.sessionReplayConfig.maskAllTextInputs)
        assertFalse(config.sessionReplayConfig.maskAllImages)
    }

    @Test
    fun frameCapturedOnSecureWindow_isMaskedAfterTheFlagClears() {
        val plugin = PosthogFlutterPlugin()
        attachActivityWithWindowFlags(plugin)

        assertTrue(plugin.isFrameMasked(secureAtCapture = true))
    }

    @Test
    fun frameSentOnSecureWindow_isMaskedOnlyWhileTheFlagIsSet() {
        val plugin = PosthogFlutterPlugin()
        val attributes = attachActivityWithWindowFlags(plugin)

        assertFalse(plugin.isFrameMasked(secureAtCapture = false))
        attributes.flags = WindowManager.LayoutParams.FLAG_SECURE
        assertTrue(plugin.isFrameMasked(secureAtCapture = false))
    }

    @Test
    fun onMethodCall_captureNativeScreenshots_emptyViews_returnsEmptyList() {
        val plugin = PosthogFlutterPlugin()
        val binding = Mockito.mock(ActivityPluginBinding::class.java)
        Mockito.`when`(binding.activity).thenReturn(Mockito.mock(Activity::class.java))
        plugin.onAttachedToActivity(binding)

        val call = MethodCall("captureNativeScreenshots", mapOf("views" to emptyList<Map<String, Int>>()))
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(emptyList<ByteArray?>())
    }

    @Test
    fun onMethodCall_captureNativeScreenshots_zeroDimensionEntry_producesNullInResult() {
        val plugin = PosthogFlutterPlugin()
        val binding = Mockito.mock(ActivityPluginBinding::class.java)
        Mockito.`when`(binding.activity).thenReturn(Mockito.mock(Activity::class.java))
        plugin.onAttachedToActivity(binding)

        // Zero-dimension guard fires before any activity view access, so
        // captureNext inserts null and advances without crashing.
        val call =
            MethodCall(
                "captureNativeScreenshots",
                mapOf(
                    "views" to
                        listOf(
                            mapOf("x" to 0, "y" to 0, "width" to 0, "height" to 10),
                            mapOf("x" to 0, "y" to 0, "width" to 10, "height" to 0),
                            mapOf("x" to 0, "y" to 0, "width" to 0, "height" to 0),
                        ),
                ),
            )
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        @Suppress("UNCHECKED_CAST")
        val captor = org.mockito.ArgumentCaptor.forClass(List::class.java) as org.mockito.ArgumentCaptor<List<ByteArray?>>
        Mockito.verify(mockResult).success(captor.capture())
        assertEquals(listOf(null, null, null), captor.value)
        Mockito.verify(binding.activity, Mockito.never()).findViewById<android.view.View>(android.R.id.content)
    }

    @Test
    fun onMethodCall_getFeatureFlagResult_missingKey_returnsError() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("getFeatureFlagResult", mapOf<String, Any>())
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).error(
            Mockito.eq("PosthogFlutterException"),
            Mockito.eq("Missing argument: key"),
            Mockito.isNull(),
        )
    }

    @Test
    fun bootstrapConfigFromMap_fullMap_decodesAllFields() {
        val config =
            bootstrapConfigFromMap(
                mapOf(
                    "distinctId" to "user-123",
                    "isIdentifiedId" to true,
                    "featureFlags" to mapOf("beta-ui" to "variant-a", "legacy" to true),
                    "featureFlagPayloads" to mapOf("beta-ui" to mapOf("color" to "blue")),
                ),
            )

        assertEquals("user-123", config.distinctId)
        assertTrue(config.isIdentifiedId)
        assertEquals(mapOf("beta-ui" to "variant-a", "legacy" to true), config.featureFlags)
        assertEquals(mapOf("beta-ui" to mapOf("color" to "blue")), config.featureFlagPayloads)
    }

    @Test
    fun bootstrapConfigFromMap_emptyMap_usesDefaults() {
        val config = bootstrapConfigFromMap(emptyMap())

        assertNull(config.distinctId)
        assertFalse(config.isIdentifiedId)
        assertNull(config.featureFlags)
        assertNull(config.featureFlagPayloads)
    }

    @Test
    fun bootstrapConfigFromMap_wrongTypes_fallBackToDefaults() {
        val config =
            bootstrapConfigFromMap(
                mapOf(
                    "distinctId" to 42,
                    "isIdentifiedId" to "yes",
                    "featureFlags" to listOf("beta-ui"),
                ),
            )

        assertNull(config.distinctId)
        assertFalse(config.isIdentifiedId)
        assertNull(config.featureFlags)
        assertNull(config.featureFlagPayloads)
    }

    @Test
    fun onMethodCall_registerPushNotificationToken_withAppId_returnsSuccess() {
        val plugin = PosthogFlutterPlugin()

        val call =
            MethodCall(
                "registerPushNotificationToken",
                mapOf("deviceToken" to "token-abc", "appId" to "my-firebase-project"),
            )
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_registerPushNotificationToken_missingDeviceToken_returnsError() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("registerPushNotificationToken", mapOf<String, Any>())
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).error(
            Mockito.eq("PosthogFlutterException"),
            Mockito.eq("Missing argument: deviceToken"),
            Mockito.isNull(),
        )
    }

    @Test
    fun onMethodCall_registerPushNotificationToken_noAppIdAndNoFirebase_reportsSkip() {
        val plugin = PosthogFlutterPlugin()

        // The FirebaseApp stub isn't initialized, so the reflective project-id
        // fallback finds nothing; the missing id is reported as an error so Dart
        // logs the skip instead of seeing a false success.
        FirebaseApp.projectId = null
        val call = MethodCall("registerPushNotificationToken", mapOf("deviceToken" to "token-abc"))
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).error(
            Mockito.eq("PosthogFlutterException"),
            Mockito.contains("no appId provided"),
            Mockito.isNull(),
        )
        Mockito.verify(mockResult, Mockito.never()).success(Mockito.any())
    }

    @Test
    fun onMethodCall_registerPushNotificationToken_noAppIdWithFirebase_returnsSuccess() {
        val plugin = PosthogFlutterPlugin()

        // With the stub initialized, the reflective fallback resolves a project
        // id and registration proceeds instead of erroring.
        FirebaseApp.projectId = "stub-project"
        try {
            val call = MethodCall("registerPushNotificationToken", mapOf("deviceToken" to "token-abc"))
            val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
            plugin.onMethodCall(call, mockResult)

            Mockito.verify(mockResult).success(null)
            Mockito.verify(mockResult, Mockito.never()).error(Mockito.any(), Mockito.any(), Mockito.any())
        } finally {
            FirebaseApp.projectId = null
        }
    }

    @Test
    fun onMethodCall_registerPushNotificationToken_blankDeviceToken_returnsError() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("registerPushNotificationToken", mapOf("deviceToken" to "  "))
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).error(
            Mockito.eq("PosthogFlutterException"),
            Mockito.eq("Missing argument: deviceToken"),
            Mockito.isNull(),
        )
        Mockito.verify(mockResult, Mockito.never()).success(Mockito.any())
    }

    @Test
    fun onMethodCall_unregisterPushNotificationToken_returnsSuccess() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("unregisterPushNotificationToken", null)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_capturePushNotificationOpened_acceptsIosShapedArguments() {
        val plugin = PosthogFlutterPlugin()

        // subtitle has no Android counterpart; it must be ignored rather than
        // rejected, so iOS-shaped calls from shared Dart code still succeed.
        val call =
            MethodCall(
                "capturePushNotificationOpened",
                mapOf(
                    "title" to "Title",
                    "subtitle" to "Subtitle",
                    "body" to "Body",
                    "payload" to mapOf("posthog" to """{"campaign_id":"x"}"""),
                    "action" to "reply",
                ),
            )
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onMethodCall_capturePushNotificationOpened_noArguments_returnsSuccess() {
        val plugin = PosthogFlutterPlugin()

        val call = MethodCall("capturePushNotificationOpened", mapOf<String, Any>())
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(call, mockResult)

        Mockito.verify(mockResult).success(null)
    }

    @Test
    fun onNewIntent_trayTap_isCapturedAndRememberedForSetupToReplay() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin)
        val captured = recordCaptures(plugin)
        val intent = trayIntent("m1")

        assertFalse(listener.onNewIntent(intent))
        assertEquals(listOf<Intent?>(intent), captured)
        assertSame(intent, plugin.pendingPushIntent)
    }

    @Test
    fun onNewIntent_withoutMessageId_isNotRemembered() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin)

        assertFalse(listener.onNewIntent(Mockito.mock(Intent::class.java)))
        assertNull(plugin.pendingPushIntent)
    }

    @Test
    fun onNewIntent_unreadableExtras_isNotRememberedAndDoesNotThrow() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin)
        val intent = Mockito.mock(Intent::class.java)
        Mockito
            .`when`(intent.getStringExtra("google.message_id"))
            .thenThrow(BadParcelableException("unknown extra class"))

        assertFalse(listener.onNewIntent(intent))
        assertNull(plugin.pendingPushIntent)
    }

    @Test
    fun onNewIntent_secondTrayTap_supersedesTheFirst() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin)
        val second = trayIntent("m2")

        listener.onNewIntent(trayIntent("m1"))
        listener.onNewIntent(second)

        assertSame(second, plugin.pendingPushIntent)
    }

    @Test
    fun launchIntentReplay_capturesTheRememberedTapOverTheActivityIntent() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin, activityWithIntent(trayIntent("stale-launch")))
        val captured = recordCaptures(plugin)
        val tap = trayIntent("m1")
        listener.onNewIntent(tap)

        plugin.capturePushNotificationOpenedFromLaunchIntent()

        assertSame(tap, captured.last())
        assertNull(plugin.pendingPushIntent)
    }

    @Test
    fun launchIntentReplay_withoutRememberedTap_capturesTheActivityIntent() {
        val plugin = PosthogFlutterPlugin()
        val launch = trayIntent("launch")
        attachActivity(plugin, activityWithIntent(launch))
        val captured = recordCaptures(plugin)

        plugin.capturePushNotificationOpenedFromLaunchIntent()

        assertEquals(listOf<Intent?>(launch), captured)
    }

    @Test
    fun launchIntentReplay_replaysTheRememberedTapOnlyOnce() {
        val plugin = PosthogFlutterPlugin()
        val launch = trayIntent("launch")
        val listener = attachActivity(plugin, activityWithIntent(launch))
        val captured = recordCaptures(plugin)
        listener.onNewIntent(trayIntent("m1"))

        plugin.capturePushNotificationOpenedFromLaunchIntent()
        plugin.capturePushNotificationOpenedFromLaunchIntent()

        assertSame(launch, captured.last())
    }

    @Test
    fun onDetachedFromActivity_dropsTheRememberedTap() {
        val plugin = PosthogFlutterPlugin()
        val listener = attachActivity(plugin)
        listener.onNewIntent(trayIntent("m1"))

        plugin.onDetachedFromActivity()

        assertNull(plugin.pendingPushIntent)
    }

    private fun trayIntent(messageId: String): Intent =
        Mockito.mock(Intent::class.java).also {
            Mockito.`when`(it.getStringExtra("google.message_id")).thenReturn(messageId)
        }

    private fun activityWithIntent(intent: Intent): Activity =
        Mockito.mock(Activity::class.java).also {
            Mockito.`when`(it.intent).thenReturn(intent)
        }

    private fun recordCaptures(plugin: PosthogFlutterPlugin): List<Intent?> =
        mutableListOf<Intent?>().also { captured ->
            plugin.capturePushNotificationOpened = { captured += it }
        }

    private fun attachActivity(
        plugin: PosthogFlutterPlugin,
        activity: Activity = Mockito.mock(Activity::class.java),
    ): PluginRegistry.NewIntentListener {
        val binding = Mockito.mock(ActivityPluginBinding::class.java)
        Mockito.`when`(binding.activity).thenReturn(activity)
        plugin.onAttachedToActivity(binding)
        val captor = ArgumentCaptor.forClass(PluginRegistry.NewIntentListener::class.java)
        Mockito.verify(binding).addOnNewIntentListener(captor.capture())
        return captor.value
    }

    // The stubbed test Looper makes runOnMainThread run inline (myLooper and
    // getMainLooper both default to null), so mint round trips are synchronous here.

    @Suppress("DEPRECATION")
    private fun attach(
        plugin: PosthogFlutterPlugin,
        messenger: BinaryMessenger,
    ): FlutterPlugin.FlutterPluginBinding {
        val binding = Mockito.mock(FlutterPlugin.FlutterPluginBinding::class.java)
        Mockito.`when`(binding.applicationContext).thenReturn(Mockito.mock(Context::class.java))
        Mockito.`when`(binding.binaryMessenger).thenReturn(messenger)
        Mockito.`when`(binding.flutterEngine).thenReturn(Mockito.mock(FlutterEngine::class.java))
        plugin.onAttachedToEngine(binding)
        return binding
    }

    private fun setupWithIdentityProvider(plugin: PosthogFlutterPlugin): (String, String, (String?) -> Unit) -> Unit {
        val call =
            MethodCall(
                "setup",
                mapOf("projectToken" to "test-token", "pushIdentityProviderEnabled" to true),
            )
        plugin.onMethodCall(call, Mockito.mock(MethodChannel.Result::class.java))
        return assertNotNull(plugin.lastBuiltConfig?.pushIdentityProvider)
    }

    private fun replyToMint(
        messenger: BinaryMessenger,
        response: ByteBuffer?,
        invocation: Int = 1,
    ): MethodCall {
        val messageCaptor = ArgumentCaptor.forClass(ByteBuffer::class.java)
        val replyCaptor = ArgumentCaptor.forClass(BinaryMessenger.BinaryReply::class.java)
        Mockito
            .verify(messenger, Mockito.times(invocation))
            .send(Mockito.eq("posthog_flutter"), messageCaptor.capture(), replyCaptor.capture())
        val message = messageCaptor.value.also { it.rewind() }
        replyCaptor.value.reply(response)
        return StandardMethodCodec.INSTANCE.decodeMethodCall(message)
    }

    private fun successEnvelope(value: Any?): ByteBuffer = StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(value).also { it.rewind() }

    private data class ProviderHarness(
        val plugin: PosthogFlutterPlugin,
        val messenger: BinaryMessenger,
        val binding: FlutterPlugin.FlutterPluginBinding,
        val provider: (String, String, (String?) -> Unit) -> Unit,
    )

    private fun pluginWithProvider(): ProviderHarness {
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val binding = attach(plugin, messenger)
        return ProviderHarness(plugin, messenger, binding, setupWithIdentityProvider(plugin))
    }

    @Test
    fun pushIdentityProvider_mintsThroughEngineThatRanSetup() {
        val owner = pluginWithProvider()

        var minted: String? = null
        owner.provider("user-1", "com.example.app") { minted = it }

        val sent = replyToMint(owner.messenger, successEnvelope("minted-token"))
        assertEquals("pushIdentityProvider", sent.method)
        assertEquals(
            mapOf("distinctId" to "user-1", "appId" to "com.example.app"),
            sent.arguments,
        )
        assertEquals("minted-token", minted)
    }

    @Test
    fun pushIdentityProvider_dartError_declinesWithNullToken() {
        val owner = pluginWithProvider()

        var minted: String? = "sentinel"
        owner.provider("user-1", "com.example.app") { minted = it }
        replyToMint(
            owner.messenger,
            StandardMethodCodec.INSTANCE
                .encodeErrorEnvelope("MINT_FAILED", "backend down", null)
                .also { it.rewind() },
        )

        assertNull(minted)
    }

    @Test
    fun pushIdentityProvider_notImplemented_declinesWithNullToken() {
        val owner = pluginWithProvider()

        var minted: String? = "sentinel"
        owner.provider("user-1", "com.example.app") { minted = it }
        // A null binary reply is how the channel signals notImplemented.
        replyToMint(owner.messenger, null)

        assertNull(minted)
    }

    @Test
    fun pushIdentityProvider_secondarySetupNeitherStealsNorOrphansRoute() {
        val owner = pluginWithProvider()

        // A background isolate (firebase_messaging pattern) legitimately re-runs
        // setup() with the same provider-enabled config. The native SDK no-ops
        // the duplicate setup; the mint route must stay with the live owner...
        val background = PosthogFlutterPlugin()
        val backgroundMessenger = Mockito.mock(BinaryMessenger::class.java)
        val backgroundBinding = attach(background, backgroundMessenger)
        setupWithIdentityProvider(background)

        var minted: String? = null
        owner.provider("user-1", "app") { minted = it }
        replyToMint(owner.messenger, successEnvelope("tok-1"))
        assertEquals("tok-1", minted)
        Mockito
            .verify(backgroundMessenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())

        // ...and its detach must not orphan the owner's route.
        background.onDetachedFromEngine(backgroundBinding)
        owner.provider("user-1", "app") { minted = it }
        replyToMint(owner.messenger, successEnvelope("tok-2"), invocation = 2)
        assertEquals("tok-2", minted)
    }

    @Test
    fun pushIdentityProvider_secondaryEngineNeitherStealsNorClearsRoute() {
        val owner = pluginWithProvider()

        // A secondary engine (firebase_messaging-style background isolate)
        // attaches without running setup: it must not steal the mint route...
        val background = PosthogFlutterPlugin()
        val backgroundMessenger = Mockito.mock(BinaryMessenger::class.java)
        val backgroundBinding = attach(background, backgroundMessenger)

        var minted: String? = null
        owner.provider("user-1", "app") { minted = it }
        replyToMint(owner.messenger, successEnvelope("tok-1"))
        assertEquals("tok-1", minted)
        Mockito
            .verify(backgroundMessenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())

        // ...nor null it when it detaches.
        background.onDetachedFromEngine(backgroundBinding)
        owner.provider("user-1", "app") { minted = it }
        replyToMint(owner.messenger, successEnvelope("tok-2"), invocation = 2)
        assertEquals("tok-2", minted)
    }

    @Test
    fun pushIdentityProvider_declinesPromptlyAfterOwnerDetach() {
        val owner = pluginWithProvider()

        // Declines synchronously instead of stalling the native 10s mint
        // watchdog on a dead messenger.
        owner.plugin.onDetachedFromEngine(owner.binding)
        var declined = false
        owner.provider("user-1", "app") { declined = it == null }

        assertTrue(declined)
        Mockito
            .verify(owner.messenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())
    }

    @Test
    fun pushIdentityProvider_reSetupAfterDetachRepointsRoute() {
        val owner = pluginWithProvider()
        owner.plugin.onDetachedFromEngine(owner.binding)

        val reattachedMessenger = Mockito.mock(BinaryMessenger::class.java)
        attach(owner.plugin, reattachedMessenger)
        setupWithIdentityProvider(owner.plugin)

        var minted: String? = null
        owner.provider("user-1", "app") { minted = it }
        replyToMint(reattachedMessenger, successEnvelope("tok-3"))
        assertEquals("tok-3", minted)
    }

    @Test
    fun pushIdentityProvider_ownerDetachPromotesSurvivingSetupEngine() {
        // The orphaning ordering: a background isolate sets up first and owns the
        // route, the main engine sets up during the overlap (anchor skipped), then
        // the background engine dies. The route must promote to the surviving main
        // engine instead of declining for the rest of the process.
        val background = pluginWithProvider()

        val main = PosthogFlutterPlugin()
        val mainMessenger = Mockito.mock(BinaryMessenger::class.java)
        attach(main, mainMessenger)
        setupWithIdentityProvider(main)

        background.plugin.onDetachedFromEngine(background.binding)

        var minted: String? = null
        background.provider("user-1", "app") { minted = it }
        replyToMint(mainMessenger, successEnvelope("tok-main"))
        assertEquals("tok-main", minted)
        Mockito
            .verify(background.messenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())
    }

    @Test
    fun pushIdentityProvider_detachedCandidateIsNeverPromoted() {
        // A candidate that detached before the owner must not be resurrected:
        // owner detach with no survivors declines instead of routing to a dead channel.
        val owner = pluginWithProvider()

        val background = PosthogFlutterPlugin()
        val backgroundMessenger = Mockito.mock(BinaryMessenger::class.java)
        val backgroundBinding = attach(background, backgroundMessenger)
        setupWithIdentityProvider(background)

        background.onDetachedFromEngine(backgroundBinding)
        owner.plugin.onDetachedFromEngine(owner.binding)

        var declined = false
        owner.provider("user-1", "app") { declined = it == null }

        assertTrue(declined)
        Mockito
            .verify(backgroundMessenger, Mockito.never())
            .send(Mockito.any(), Mockito.any(), Mockito.any())
    }

    @Test
    fun `toChannelValue keeps primitive arrays the codec can send`() {
        val values = listOf(intArrayOf(1), longArrayOf(2L), floatArrayOf(3f), doubleArrayOf(4.0), byteArrayOf(5))

        values.forEach { assertSame(it, toChannelValue(it)) }
    }
}
