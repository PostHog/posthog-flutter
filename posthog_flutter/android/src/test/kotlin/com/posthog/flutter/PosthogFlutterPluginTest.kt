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
import com.posthog.PostHogIntegration
import com.posthog.PostHogInterface
import com.posthog.android.PostHogAndroidConfig
import com.posthog.android.replay.PostHogScreenshotColorMode
import com.posthog.internal.PostHogDateProvider
import com.posthog.internal.PostHogMemoryPreferences
import com.posthog.internal.replay.PostHogReplayNetworkMirrorState
import com.posthog.internal.replay.PostHogSessionReplayHandler
import com.posthog.internal.replay.PostHogWrapperNetworkStartState
import com.posthog.internal.replay.RREvent
import com.posthog.internal.replay.RRPluginEvent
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
import java.util.Date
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
        PostHog.close()
        PostHog.resetSharedInstance()
        closeFromDart()
        PosthogFlutterPlugin.clearReplayMirrorPluginsForTesting()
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
        assertFalse(plugin.isNetworkCaptureEnabled(remoteEnabled = null, replayActive = true))
    }

    @Test
    fun networkCaptureGate_isClosedWhenPostHogIsNotSetUp() {
        assertFalse(PosthogFlutterPlugin().isNetworkCaptureEnabled())
    }

    @Test
    fun networkCaptureGate_staysOpenDuringASessionRotationAndClosesOnStopAndOptOut() {
        val plugin = PosthogFlutterPlugin()
        listOf({ PostHog.stopSessionReplay() }, { PostHog.optOut() }).forEach { turnOff ->
            val handler = setUpNativeReplaySdk(recordHeaders = false, recordBody = false)
            val mirror = PostHog.getReplayNetworkMirrorState()
            assertTrue(plugin.isNetworkCaptureEnabled())

            // The SDK turns the handler off for a rotation until the main thread restarts it.
            assertNotNull(PostHog.getConfig<PostHogConfig>()).replayNetworkState.beginSessionRotation()
            handler.stop()
            assertFalse(PostHog.isSessionReplayActive())
            assertTrue(plugin.isNetworkCaptureEnabled())
            val args =
                networkArgs(System.currentTimeMillis(), 20, 512) +
                    mapOf(
                        "startMirrorState" to "active",
                        "replayActivationGeneration" to mirror.replayActivationGeneration,
                        "stopGeneration" to mirror.stopGeneration,
                        "lifecycleGeneration" to mirror.networkLifecycleGeneration,
                    )
            plugin.onMethodCall(MethodCall("sendNetworkEvent", args), Mockito.mock(MethodChannel.Result::class.java))
            plugin.awaitSnapshotWork()
            assertEquals(1, capturedNetworkRequests(handler).size)

            turnOff()
            assertFalse(plugin.isNetworkCaptureEnabled())
            handler.start(resumeCurrent = true)
            assertFalse(plugin.isNetworkCaptureEnabled())
        }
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

            assertTrue(calls.done.await(5, TimeUnit.SECONDS))
            assertEquals(listOf(expected), calls.sent.toList())
        }
    }

    @Test
    fun onMethodCall_sendNetworkEvent_gateClosed_sendsNothing() {
        val (plugin, calls) = pluginWithNetworkSeams(gateOpen = false)
        val mockResult: MethodChannel.Result = Mockito.mock(MethodChannel.Result::class.java)

        plugin.onMethodCall(MethodCall("sendNetworkEvent", networkArgs(1000, 250, 512)), mockResult)

        assertTrue(calls.gateChecked.await(5, TimeUnit.SECONDS))
        plugin.awaitSnapshotWork()
        assertTrue(calls.sent.isEmpty())
    }

    @Test
    fun onMethodCall_sendNetworkEvent_forwardsPayloadFieldsAndMirrorMetadata() {
        val cases =
            listOf(
                Triple(
                    "active",
                    PostHogWrapperNetworkStartState.ACTIVE,
                    mapOf<Any?, Any?>(
                        "accept" to "application/json",
                        1 to "bad",
                        "x-num" to 42,
                    ),
                ) to
                    mapOf("accept" to "application/json"),
                Triple("knownInactive", PostHogWrapperNetworkStartState.KNOWN_INACTIVE, emptyMap<Any?, Any?>()) to null,
                Triple("known-inactive", PostHogWrapperNetworkStartState.KNOWN_INACTIVE, "not-a-map") to null,
                Triple("unknown", PostHogWrapperNetworkStartState.UNKNOWN, null) to null,
                Triple(null, PostHogWrapperNetworkStartState.UNKNOWN, null) to null,
            )

        cases.forEach { (input, expectedReqHeaders) ->
            val (rawStartState, expectedStartState, rawReqHeaders) = input
            val received = mutableListOf<List<Any?>>()
            val done = CountDownLatch(1)
            val plugin = PosthogFlutterPlugin()
            plugin.networkCaptureGate = { true }
            plugin.wrapperNetworkEventSender = {
                url,
                method,
                status,
                start,
                duration,
                size,
                reqHeaders,
                resHeaders,
                reqBody,
                resBody,
                startState,
                actGen,
                stopGen,
                lifeGen,
                ->
                received.add(
                    listOf(
                        url,
                        method,
                        status,
                        start,
                        duration,
                        size,
                        reqHeaders,
                        resHeaders,
                        reqBody,
                        resBody,
                        startState,
                        actGen,
                        stopGen,
                        lifeGen,
                    ),
                )
                done.countDown()
            }

            val args =
                mutableMapOf<String, Any?>(
                    "url" to "https://x.test/payload",
                    "method" to "POST",
                    "statusCode" to 201,
                    "startTimestampMs" to 1_000L,
                    "durationMs" to 50L,
                    "transferSize" to 256L,
                    "requestHeaders" to rawReqHeaders,
                    "responseHeaders" to mapOf<Any?, Any?>("content-type" to "application/json", "bad" to true),
                    "requestBody" to """{"hello":"world"}""",
                    "responseBody" to """{"ok":true}""",
                    "startMirrorState" to rawStartState,
                    "replayActivationGeneration" to 3,
                    "stopGeneration" to 1L,
                    "lifecycleGeneration" to 7,
                )
            val result = Mockito.mock(MethodChannel.Result::class.java)
            plugin.onMethodCall(MethodCall("sendNetworkEvent", args), result)

            assertTrue(done.await(5, TimeUnit.SECONDS))
            assertEquals(
                listOf<Any?>(
                    "https://x.test/payload",
                    "POST",
                    201,
                    1_000L,
                    50L,
                    256L,
                    expectedReqHeaders,
                    mapOf("content-type" to "application/json"),
                    """{"hello":"world"}""",
                    """{"ok":true}""",
                    expectedStartState,
                    3L,
                    1L,
                    7L,
                ),
                received.single(),
            )
        }
    }

    private class FakeReplayHandler(
        private var active: Boolean,
    ) : PostHogIntegration,
        PostHogSessionReplayHandler {
        val capturedEvents = java.util.Collections.synchronizedList(mutableListOf<RREvent>())

        override fun start(resumeCurrent: Boolean) {
            active = true
        }

        override fun stop() {
            active = false
        }

        override fun isActive(): Boolean = active

        override fun debugProperties(): Map<String, Any> = mapOf("\$recording_status" to if (active) "active" else "disabled")

        override fun onEvent(
            event: String,
            properties: Map<String, Any>?,
        ) {}

        override fun onSessionIdChanged() {}

        override fun captureReplayEvents(events: List<RREvent>): Boolean {
            capturedEvents.addAll(events)
            return true
        }
    }

    private fun setUpNativeReplaySdk(
        recordHeaders: Boolean,
        recordBody: Boolean,
        networkTimingEnabled: Boolean = true,
        freshSharedInstance: Boolean = false,
        config: PostHogConfig = PostHogConfig("test-token", "http://127.0.0.1:1"),
    ): FakeReplayHandler {
        PostHog.close()
        val handler = FakeReplayHandler(active = true)
        val prefs =
            PostHogMemoryPreferences().apply {
                setValue("capturePerformance", mapOf("network_timing" to networkTimingEnabled))
                setValue(
                    "sessionReplay",
                    mapOf(
                        "endpoint" to "/s/",
                        "networkPayloadCapture" to
                            mapOf(
                                "recordHeaders" to recordHeaders,
                                "recordBody" to recordBody,
                            ),
                    ),
                )
            }
        config.apply {
            preloadFeatureFlags = false
            sendFeatureFlagEvent = false
            cachePreferences = prefs
            sessionReplay = true
            addIntegration(handler)
        }
        if (freshSharedInstance) {
            PostHog.overrideSharedInstance(PostHog.with(config))
        } else {
            PostHog.setup(config)
        }
        return handler
    }

    private fun capturedNetworkRequests(handler: FakeReplayHandler): List<Map<*, *>> =
        handler.capturedEvents
            .filterIsInstance<RRPluginEvent>()
            .flatMap { event ->
                val payload = (event.data as Map<*, *>)["payload"] as Map<*, *>
                (payload["requests"] as List<*>).filterIsInstance<Map<*, *>>()
            }

    @Test
    fun onSessionReplayStateChanged_pushesMirrorUpdatesAndUnregistersOnDetach() {
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val binding = attach(plugin, messenger)
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            val initialActive = PostHog.getReplayNetworkMirrorState()
            assertTrue(initialActive.replayActive)

            PostHog.stopSessionReplay()

            val stateCalls = replayStateCalls(messenger)
            assertTrue(stateCalls.size >= 2)
            val latest = stateCalls.last().first.arguments as Map<*, *>
            assertEquals(false, latest["isActive"])
            assertEquals(true, latest["remoteNetworkTiming"])
            assertEquals(true, latest["remoteNetworkHeaders"])
            assertEquals(false, latest["remoteNetworkBodies"])
            assertEquals(true, latest["explicitlyStopped"])
            assertEquals(initialActive.replayActivationGeneration, latest["replayActivationGeneration"])
            assertEquals(initialActive.stopGeneration + 1L, latest["stopGeneration"])
            assertEquals(initialActive.networkLifecycleGeneration, latest["lifecycleGeneration"])
            assertEquals(false, latest["optedOut"])

            val countBeforeDetach = stateCalls.size
            plugin.onDetachedFromEngine(binding)
            PostHog.startSessionReplay()
            val countAfterDetach = replayStateCalls(messenger).size
            assertEquals(countBeforeDetach, countAfterDetach)
        } finally {
            plugin.onDetachedFromEngine(binding)
            PostHog.close()
        }
    }

    @Test
    fun onSessionReplayStateChanged_afterFlagsLoad_staysOffTheFlagsChannel() {
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val flagsSent = CountDownLatch(1)
        val binding = attach(plugin, messenger)
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            // Runs after the plugin's own subscription, which was added on attach.
            PostHog.onFeatureFlags { flagsSent.countDown() }
            PostHog.reloadFeatureFlags()
            assertTrue(flagsSent.await(5, TimeUnit.SECONDS))
            val countBeforeStop = replayStateCalls(messenger).size

            PostHog.stopSessionReplay()

            assertEquals(countBeforeStop + 1, replayStateCalls(messenger).size)
            assertEquals(true, (replayStateCalls(messenger).last().first.arguments as Map<*, *>)["explicitlyStopped"])
            assertEquals(listOf("onFeatureFlagsCallback"), capturedMethodCalls(messenger).map { it.first.method }.distinct())
        } finally {
            plugin.onDetachedFromEngine(binding)
            PostHog.close()
        }
    }

    @Test
    fun onSessionReplayStateChanged_fansOutAcrossEnginesAndUnregistersOnLastDetach() {
        val listenerRegistrations = mutableListOf<Boolean>()
        PosthogFlutterPlugin.setReplayMirrorStateListener = { listener ->
            listenerRegistrations.add(listener != null)
            PostHog.setReplayNetworkMirrorStateListener(listener)
        }

        val primary = PosthogFlutterPlugin()
        val primaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        val primaryBinding = attach(primary, primaryMessenger)
        assertEquals(listOf(true), listenerRegistrations)

        val secondary = PosthogFlutterPlugin()
        val secondaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        var secondaryBinding: FlutterPlugin.FlutterPluginBinding? = null
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            val activeState = PostHog.getReplayNetworkMirrorState()

            secondaryBinding = attach(secondary, secondaryMessenger)
            assertEquals(listOf(true), listenerRegistrations)
            val secondaryInitialCalls =
                replayStateCalls(secondaryMessenger)
            assertEquals(1, secondaryInitialCalls.size)
            val secondaryInitial = secondaryInitialCalls.single().first.arguments as Map<*, *>
            assertEquals(true, secondaryInitial["isActive"])
            assertEquals(true, secondaryInitial["remoteNetworkTiming"])
            assertEquals(true, secondaryInitial["remoteNetworkHeaders"])
            assertEquals(false, secondaryInitial["remoteNetworkBodies"])
            assertEquals(false, secondaryInitial["explicitlyStopped"])
            assertEquals(activeState.replayActivationGeneration, secondaryInitial["replayActivationGeneration"])

            PostHog.stopSessionReplay()
            val primaryAfterStop = replayStateCalls(primaryMessenger)
            val secondaryAfterStop = replayStateCalls(secondaryMessenger)
            assertEquals(false, (primaryAfterStop.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(true, (primaryAfterStop.last().first.arguments as Map<*, *>)["explicitlyStopped"])
            assertEquals(false, (secondaryAfterStop.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(true, (secondaryAfterStop.last().first.arguments as Map<*, *>)["explicitlyStopped"])

            // Detaching the secondary engine must not unregister the primary engine or clear the global listener.
            secondary.onDetachedFromEngine(secondaryBinding)
            assertEquals(listOf(true), listenerRegistrations)
            val secondaryCountAfterDetach =
                replayStateCalls(secondaryMessenger).size
            val primaryCountBeforeRestart =
                replayStateCalls(primaryMessenger).size

            PostHog.startSessionReplay()
            val primaryAfterRestart = replayStateCalls(primaryMessenger)
            val secondaryAfterRestart = replayStateCalls(secondaryMessenger)
            assertTrue(primaryAfterRestart.size > primaryCountBeforeRestart)
            assertEquals(true, (primaryAfterRestart.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(false, (primaryAfterRestart.last().first.arguments as Map<*, *>)["explicitlyStopped"])
            assertEquals(secondaryCountAfterDetach, secondaryAfterRestart.size)

            // Detaching the last remaining engine unregisters the global listener with null.
            primary.onDetachedFromEngine(primaryBinding)
            assertEquals(listOf(true, false), listenerRegistrations)
            val primaryCountAfterFinalDetach =
                replayStateCalls(primaryMessenger).size
            PostHog.stopSessionReplay()
            assertEquals(
                primaryCountAfterFinalDetach,
                replayStateCalls(primaryMessenger).size,
            )
            assertEquals(
                secondaryCountAfterDetach,
                replayStateCalls(secondaryMessenger).size,
            )
        } finally {
            secondaryBinding?.let { secondary.onDetachedFromEngine(it) }
            primary.onDetachedFromEngine(primaryBinding)
            PosthogFlutterPlugin.clearReplayMirrorPluginsForTesting()
            PostHog.close()
        }
    }

    @Test
    fun onAttachedToEngine_whenSdkAlreadyInitialized_pushesCurrentSessionReplayState() {
        PosthogFlutterPlugin.clearReplayMirrorPluginsForTesting()
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        var binding: FlutterPlugin.FlutterPluginBinding? = null
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            val mirror = PostHog.getReplayNetworkMirrorState()

            binding = attach(plugin, messenger)

            val stateCalls = replayStateCalls(messenger)
            assertTrue(stateCalls.isNotEmpty())
            val pushed = stateCalls.last().first.arguments as Map<*, *>
            assertEquals(true, pushed["isActive"])
            assertEquals(true, pushed["remoteNetworkTiming"])
            assertEquals(true, pushed["remoteNetworkHeaders"])
            assertEquals(false, pushed["remoteNetworkBodies"])
            assertEquals(false, pushed["explicitlyStopped"])
            assertEquals(mirror.replayActivationGeneration, pushed["replayActivationGeneration"])
            assertEquals(mirror.stopGeneration, pushed["stopGeneration"])
            assertEquals(mirror.networkLifecycleGeneration, pushed["lifecycleGeneration"])
            assertEquals(false, pushed["optedOut"])
        } finally {
            binding?.let { plugin.onDetachedFromEngine(it) }
            PostHog.close()
        }
    }

    @Test
    fun onAttachedToEngine_beforeSetup_firstEngineDoesNotPushSessionReplayState() {
        // Ensure the synchronous inactive callback fires on registration even if an earlier
        // test in this JVM initialized and closed the shared PostHog instance.
        PosthogFlutterPlugin.setReplayMirrorStateListener = { listener ->
            var firedSynchronously = false
            val wrapped =
                listener?.let { delegate ->
                    { state: PostHogReplayNetworkMirrorState ->
                        firedSynchronously = true
                        delegate(state)
                    }
                }
            PostHog.setReplayNetworkMirrorStateListener(wrapped)
            if (wrapped != null && !firedSynchronously && PostHog.distinctId().isEmpty()) {
                wrapped(PostHog.getReplayNetworkMirrorState())
            }
        }
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val binding = attach(plugin, messenger)
        try {
            val preSetupCalls =
                replayStateCalls(messenger)
            assertEquals(0, preSetupCalls.size)

            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())

            val postSetupCalls =
                replayStateCalls(messenger)
            assertTrue(postSetupCalls.isNotEmpty())
            val latest = postSetupCalls.last().first.arguments as Map<*, *>
            assertEquals(true, latest["isActive"])
            assertEquals(false, latest["optedOut"])
        } finally {
            plugin.onDetachedFromEngine(binding)
            PosthogFlutterPlugin.clearReplayMirrorPluginsForTesting()
            PostHog.close()
        }
    }

    @Test
    fun onAttachedToEngine_beforeSetup_secondEngineDoesNotPushSessionReplayState() {
        val primary = PosthogFlutterPlugin()
        val primaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        val primaryBinding = attach(primary, primaryMessenger)

        val secondary = PosthogFlutterPlugin()
        val secondaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        val secondaryBinding = attach(secondary, secondaryMessenger)
        try {
            assertEquals(
                0,
                replayStateCalls(primaryMessenger).size,
            )
            assertEquals(
                0,
                replayStateCalls(secondaryMessenger).size,
            )

            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())

            val primaryLatest =
                replayStateCalls(primaryMessenger)
                    .last()
                    .first
                    .arguments as Map<*, *>
            val secondaryLatest =
                replayStateCalls(secondaryMessenger)
                    .last()
                    .first
                    .arguments as Map<*, *>
            assertEquals(true, primaryLatest["isActive"])
            assertEquals(false, primaryLatest["optedOut"])
            assertEquals(true, secondaryLatest["isActive"])
            assertEquals(false, secondaryLatest["optedOut"])
        } finally {
            secondary.onDetachedFromEngine(secondaryBinding)
            primary.onDetachedFromEngine(primaryBinding)
            PostHog.close()
        }
    }

    @Test
    fun onAttachedToEngine_whenAlreadyInitialized_pushesOncePerEngineAndForwardsTransitions() {
        val primary = PosthogFlutterPlugin()
        val primaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        val secondary = PosthogFlutterPlugin()
        val secondaryMessenger = Mockito.mock(BinaryMessenger::class.java)
        var primaryBinding: FlutterPlugin.FlutterPluginBinding? = null
        var secondaryBinding: FlutterPlugin.FlutterPluginBinding? = null
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            val mirror = PostHog.getReplayNetworkMirrorState()

            primaryBinding = attach(primary, primaryMessenger)
            val primaryAfterAttach =
                replayStateCalls(primaryMessenger)
            assertEquals(1, primaryAfterAttach.size)
            val primaryInitial = primaryAfterAttach.single().first.arguments as Map<*, *>
            assertEquals(true, primaryInitial["isActive"])
            assertEquals(false, primaryInitial["optedOut"])
            assertEquals(mirror.networkLifecycleGeneration, primaryInitial["lifecycleGeneration"])

            secondaryBinding = attach(secondary, secondaryMessenger)
            val secondaryAfterAttach =
                replayStateCalls(secondaryMessenger)
            assertEquals(1, secondaryAfterAttach.size)
            assertEquals(
                1,
                replayStateCalls(primaryMessenger).size,
            )
            val secondaryInitial = secondaryAfterAttach.single().first.arguments as Map<*, *>
            assertEquals(true, secondaryInitial["isActive"])
            assertEquals(false, secondaryInitial["optedOut"])

            primary.onMethodCall(MethodCall("disable", null), Mockito.mock(MethodChannel.Result::class.java))
            val primaryAfterDisable =
                replayStateCalls(primaryMessenger)
            val secondaryAfterDisable =
                replayStateCalls(secondaryMessenger)
            assertTrue(primaryAfterDisable.size > 1)
            assertTrue(secondaryAfterDisable.size > 1)
            assertEquals(true, (primaryAfterDisable.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(false, (primaryAfterDisable.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(true, (secondaryAfterDisable.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(false, (secondaryAfterDisable.last().first.arguments as Map<*, *>)["isActive"])

            val primaryCountBeforeEnable = primaryAfterDisable.size
            val secondaryCountBeforeEnable = secondaryAfterDisable.size
            primary.onMethodCall(MethodCall("enable", null), Mockito.mock(MethodChannel.Result::class.java))
            val primaryAfterEnable =
                replayStateCalls(primaryMessenger)
            val secondaryAfterEnable =
                replayStateCalls(secondaryMessenger)
            assertTrue(primaryAfterEnable.size > primaryCountBeforeEnable)
            assertTrue(secondaryAfterEnable.size > secondaryCountBeforeEnable)
            assertEquals(false, (primaryAfterEnable.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(true, (primaryAfterEnable.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(false, (secondaryAfterEnable.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(true, (secondaryAfterEnable.last().first.arguments as Map<*, *>)["isActive"])

            val primaryCountBeforeClose = primaryAfterEnable.size
            val secondaryCountBeforeClose = secondaryAfterEnable.size
            primary.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
            val primaryAfterClose =
                replayStateCalls(primaryMessenger)
            val secondaryAfterClose =
                replayStateCalls(secondaryMessenger)
            assertTrue(primaryAfterClose.size > primaryCountBeforeClose)
            assertTrue(secondaryAfterClose.size > secondaryCountBeforeClose)
            assertEquals(true, (primaryAfterClose.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(false, (primaryAfterClose.last().first.arguments as Map<*, *>)["isActive"])
            assertEquals(true, (secondaryAfterClose.last().first.arguments as Map<*, *>)["optedOut"])
            assertEquals(false, (secondaryAfterClose.last().first.arguments as Map<*, *>)["isActive"])
        } finally {
            secondaryBinding?.let { secondary.onDetachedFromEngine(it) }
            primaryBinding?.let { primary.onDetachedFromEngine(it) }
            PostHog.close()
        }
    }

    @Test
    fun setup_whenAlreadyInitialized_pushesCurrentSessionReplayState() {
        val plugin = PosthogFlutterPlugin()
        val messenger = Mockito.mock(BinaryMessenger::class.java)
        val binding = attach(plugin, messenger)
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false)
            assertTrue(handler.isActive())
            val mirror = PostHog.getReplayNetworkMirrorState()
            val countBeforeSetup = replayStateCalls(messenger).size

            val result = Mockito.mock(MethodChannel.Result::class.java)
            plugin.onMethodCall(MethodCall("setup", mapOf("projectToken" to "test-token")), result)

            Mockito.verify(result).success(null)
            val stateCalls = replayStateCalls(messenger)
            assertEquals(countBeforeSetup + 1, stateCalls.size)
            val pushed = stateCalls.last().first.arguments as Map<*, *>
            assertEquals(true, pushed["isActive"])
            assertEquals(true, pushed["remoteNetworkTiming"])
            assertEquals(true, pushed["remoteNetworkHeaders"])
            assertEquals(false, pushed["remoteNetworkBodies"])
            assertEquals(false, pushed["explicitlyStopped"])
            assertEquals(mirror.replayActivationGeneration, pushed["replayActivationGeneration"])
            assertEquals(mirror.stopGeneration, pushed["stopGeneration"])
            assertEquals(mirror.networkLifecycleGeneration, pushed["lifecycleGeneration"])
            assertEquals(false, pushed["optedOut"])
        } finally {
            plugin.onDetachedFromEngine(binding)
            PostHog.close()
        }
    }

    @Test
    fun sendNetworkEvent_nativeGate_enforcesGenerationsAndStripsDisallowedPayloads() {
        val plugin = PosthogFlutterPlugin()
        try {
            val handler = setUpNativeReplaySdk(recordHeaders = true, recordBody = false, freshSharedInstance = true)
            val activeMirror = PostHog.getReplayNetworkMirrorState()
            assertTrue(activeMirror.replayActive)
            assertEquals(0L, activeMirror.stopGeneration)
            assertEquals(0L, activeMirror.networkLifecycleGeneration)

            val now = System.currentTimeMillis()

            fun send(
                url: String,
                startState: String,
                actGen: Long? = null,
                stopGen: Long? = null,
                lifeGen: Long? = null,
            ) {
                val result = Mockito.mock(MethodChannel.Result::class.java)
                plugin.onMethodCall(
                    MethodCall(
                        "sendNetworkEvent",
                        mapOf(
                            "url" to url,
                            "method" to "POST",
                            "statusCode" to 200,
                            "startTimestampMs" to now,
                            "durationMs" to 20L,
                            "requestHeaders" to mapOf("x-req" to "1"),
                            "responseHeaders" to mapOf("x-res" to "2"),
                            "requestBody" to "req-secret",
                            "responseBody" to "res-secret",
                            "startMirrorState" to startState,
                            "replayActivationGeneration" to actGen,
                            "stopGeneration" to stopGen,
                            "lifecycleGeneration" to lifeGen,
                        ),
                    ),
                    result,
                )
                plugin.awaitSnapshotWork()
            }

            // ACTIVE with matching generations keeps allowed headers and strips disallowed bodies.
            send(
                url = "https://x.test/active-headers-only",
                startState = "active",
                actGen = activeMirror.replayActivationGeneration,
                stopGen = activeMirror.stopGeneration,
                lifeGen = activeMirror.networkLifecycleGeneration,
            )
            // UNKNOWN with stopGeneration == 0 is allowed timing-only (headers and bodies stripped).
            send(url = "https://x.test/unknown-before-stop", startState = "unknown")

            // Stop and restart: prior generations and UNKNOWN (stopGeneration > 0) must be dropped.
            PostHog.stopSessionReplay()
            PostHog.startSessionReplay()
            val secondMirror = PostHog.getReplayNetworkMirrorState()
            assertEquals(activeMirror.stopGeneration + 1L, secondMirror.stopGeneration)
            assertEquals(activeMirror.replayActivationGeneration + 1L, secondMirror.replayActivationGeneration)

            send(
                url = "https://x.test/stale-active",
                startState = "active",
                actGen = activeMirror.replayActivationGeneration,
                stopGen = activeMirror.stopGeneration,
                lifeGen = activeMirror.networkLifecycleGeneration,
            )
            send(url = "https://x.test/unknown-after-stop", startState = "unknown")

            // Reset bumps lifecycleGeneration, so pre-reset matching generations are dropped.
            PostHog.reset()
            send(
                url = "https://x.test/stale-lifecycle",
                startState = "active",
                actGen = secondMirror.replayActivationGeneration,
                stopGen = secondMirror.stopGeneration,
                lifeGen = secondMirror.networkLifecycleGeneration,
            )

            val requests = capturedNetworkRequests(handler)
            assertEquals(
                listOf("https://x.test/active-headers-only", "https://x.test/unknown-before-stop"),
                requests.map { it["name"] },
            )
            val activeReq = requests[0]
            assertEquals(mapOf("x-req" to "1"), activeReq["requestHeaders"])
            assertEquals(mapOf("x-res" to "2"), activeReq["responseHeaders"])
            assertFalse(activeReq.containsKey("requestBody"))
            assertFalse(activeReq.containsKey("responseBody"))

            val unknownReq = requests[1]
            assertFalse(unknownReq.containsKey("requestHeaders"))
            assertFalse(unknownReq.containsKey("responseHeaders"))
            assertFalse(unknownReq.containsKey("requestBody"))
            assertFalse(unknownReq.containsKey("responseBody"))

            // When both remote headers and bodies are enabled, ACTIVE keeps all four fields.
            val fullHandler = setUpNativeReplaySdk(recordHeaders = true, recordBody = true)
            val fullMirror = PostHog.getReplayNetworkMirrorState()
            send(
                url = "https://x.test/active-full",
                startState = "active",
                actGen = fullMirror.replayActivationGeneration,
                stopGen = fullMirror.stopGeneration,
                lifeGen = fullMirror.networkLifecycleGeneration,
            )
            val fullReq = capturedNetworkRequests(fullHandler).single()
            assertEquals(mapOf("x-req" to "1"), fullReq["requestHeaders"])
            assertEquals(mapOf("x-res" to "2"), fullReq["responseHeaders"])
            assertEquals("req-secret", fullReq["requestBody"])
            assertEquals("res-secret", fullReq["responseBody"])
        } finally {
            PostHog.close()
            PostHog.resetSharedInstance()
        }
    }

    private class ShiftedClock(
        private val offsetMs: Long,
    ) : PostHogDateProvider {
        override fun currentDate() = Date(currentTimeMillis())

        override fun addSecondsToCurrentDate(seconds: Int) = Date(currentTimeMillis() + seconds * 1000L)

        override fun currentTimeMillis() = System.currentTimeMillis() + offsetMs

        override fun nanoTime() = System.nanoTime()
    }

    @Test
    fun sendNetworkEvent_productionSender_sendsTimingFieldsOnTheReplayClock() {
        val offsetMs = 3_600_000L
        val config = PostHogAndroidConfig("test-token", "http://127.0.0.1:1").apply { dateProvider = ShiftedClock(offsetMs) }
        val handler = setUpNativeReplaySdk(recordHeaders = false, recordBody = false, config = config)
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        try {
            // The plugin takes the replay clock from the config of the SDK that is already set up.
            plugin.onMethodCall(
                MethodCall("setup", mapOf("projectToken" to "test-token")),
                Mockito.mock(MethodChannel.Result::class.java),
            )
            val mirror = PostHog.getReplayNetworkMirrorState()
            val start = System.currentTimeMillis()
            val args =
                networkArgs(start, 250, 512) +
                    mapOf(
                        "startMirrorState" to "active",
                        "replayActivationGeneration" to mirror.replayActivationGeneration,
                        "stopGeneration" to mirror.stopGeneration,
                        "lifecycleGeneration" to mirror.networkLifecycleGeneration,
                    )

            plugin.onMethodCall(MethodCall("sendNetworkEvent", args), Mockito.mock(MethodChannel.Result::class.java))
            plugin.awaitSnapshotWork()

            val request = capturedNetworkRequests(handler).single()
            assertEquals(201, request["responseStatus"])
            assertEquals(250L, request["duration"])
            assertEquals(512L, request["transferSize"])
            val requestStart = request["timestamp"] as Long
            // The two clocks are read one after the other, so the shift can be slightly smaller.
            assertTrue(requestStart - start in offsetMs - 5_000..offsetMs, "shift: ${requestStart - start}")
            val event = handler.capturedEvents.filterIsInstance<RRPluginEvent>().single()
            assertEquals(requestStart + 250L, event.timestamp)
        } finally {
            plugin.onDetachedFromEngine(binding)
            PostHog.close()
        }
    }

    private fun setUpFromDart(restrictsNetworkRecords: Boolean?): MethodChannel.Result {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        val args = mapOf("projectToken" to "test-token", "restrictsNetworkRecords" to restrictsNetworkRecords)
        val plugin = PosthogFlutterPlugin()
        val binding = attach(plugin, Mockito.mock(BinaryMessenger::class.java))
        plugin.onMethodCall(MethodCall("setup", args.filterValues { it != null }), result)
        plugin.onDetachedFromEngine(binding)
        return result
    }

    private fun closeFromDart() {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        PosthogFlutterPlugin().onMethodCall(MethodCall("close", null), result)
        Mockito.verify(result).success(null)
    }

    /** Sends a record from another engine than the one that ran setup. */
    private fun sentRecordCount(hasConfig: Boolean?): Int {
        val (plugin, calls) = pluginWithNetworkSeams(gateOpen = true)
        val result = Mockito.mock(MethodChannel.Result::class.java)
        val args = networkArgs(1000, 250, 512) + ("hasConfig" to hasConfig)
        plugin.onMethodCall(MethodCall("sendNetworkEvent", args.filterValues { it != null }), result)
        plugin.awaitSnapshotWork()
        return calls.sent.size
    }

    @Test
    fun sendNetworkEvent_afterRestrictedSetup_dropsOnlyRecordsWithoutConfig() {
        setUpNativeSdk()
        setUpFromDart(restrictsNetworkRecords = true)

        assertEquals(0, sentRecordCount(hasConfig = false))
        assertEquals(1, sentRecordCount(hasConfig = true))
        assertEquals(1, sentRecordCount(hasConfig = null))
    }

    @Test
    fun sendNetworkEvent_withoutConfig_isSentWhenNoSetupRestrictsRecords() {
        setUpNativeSdk()
        listOf(false, null).forEach { restricts ->
            setUpFromDart(restrictsNetworkRecords = restricts)

            assertEquals(1, sentRecordCount(hasConfig = false))
        }
    }

    @Test
    fun networkRecordRestriction_outlivesALaterUnrestrictedSetup() {
        setUpNativeSdk()
        setUpFromDart(restrictsNetworkRecords = true)
        setUpFromDart(restrictsNetworkRecords = false)

        assertEquals(0, sentRecordCount(hasConfig = false))
    }

    @Test
    fun close_clearsTheNetworkRecordRestriction() {
        setUpNativeSdk()
        setUpFromDart(restrictsNetworkRecords = true)
        closeFromDart()

        assertEquals(1, sentRecordCount(hasConfig = false))
    }

    @Test
    fun setup_restrictsNetworkRecordsWhenTheSdkIsAlreadySetUp() {
        setUpNativeSdk()
        assertEquals(1, sentRecordCount(hasConfig = false))

        Mockito.verify(setUpFromDart(restrictsNetworkRecords = true)).success(null)

        assertEquals(0, sentRecordCount(hasConfig = false))
    }

    /** Holds the plugin's snapshot executor inside a first record until the returned latch opens. */
    private fun blockSnapshotExecutor(plugin: PosthogFlutterPlugin): CountDownLatch {
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        val gate = plugin.networkCaptureGate
        plugin.networkCaptureGate = {
            if (release.count > 0) {
                blocked.countDown()
                release.await(5, TimeUnit.SECONDS)
                false
            } else {
                gate()
            }
        }
        plugin.onMethodCall(
            MethodCall("sendNetworkEvent", networkArgs(1000, 250, 512)),
            Mockito.mock(MethodChannel.Result::class.java),
        )
        assertTrue(blocked.await(5, TimeUnit.SECONDS))
        return release
    }

    @Test
    fun setup_restricted_dropsRecordsWithoutConfigThatAreAlreadyQueued() {
        setUpNativeSdk()
        val (plugin, calls) = pluginWithNetworkSeams(gateOpen = true)
        val release = blockSnapshotExecutor(plugin)
        plugin.onMethodCall(
            MethodCall("sendNetworkEvent", networkArgs(1000, 250, 512) + ("hasConfig" to false)),
            Mockito.mock(MethodChannel.Result::class.java),
        )

        setUpFromDart(restrictsNetworkRecords = true)
        release.countDown()
        plugin.awaitSnapshotWork()

        assertTrue(calls.sent.isEmpty())
    }

    @Test
    fun close_doesNotLetQueuedRestrictedRecordsReachTheNextSetup() {
        try {
            setUpNativeReplaySdk(recordHeaders = true, recordBody = true, freshSharedInstance = true)
            setUpFromDart(restrictsNetworkRecords = true)
            val plugin = PosthogFlutterPlugin()
            val release = blockSnapshotExecutor(plugin)

            fun send(
                url: String,
                hasConfig: Boolean,
            ) {
                val mirror = PostHog.getReplayNetworkMirrorState()
                val args =
                    networkArgs(System.currentTimeMillis(), 20, 512) +
                        mapOf(
                            "url" to url,
                            "hasConfig" to hasConfig,
                            "startMirrorState" to "active",
                            "replayActivationGeneration" to mirror.replayActivationGeneration,
                            "stopGeneration" to mirror.stopGeneration,
                            "lifecycleGeneration" to mirror.networkLifecycleGeneration,
                        )
                plugin.onMethodCall(MethodCall("sendNetworkEvent", args), Mockito.mock(MethodChannel.Result::class.java))
            }
            send("https://x.test/queued", hasConfig = false)

            closeFromDart()
            val nextHandler = setUpNativeReplaySdk(recordHeaders = true, recordBody = true)
            send("https://x.test/fresh", hasConfig = true)
            release.countDown()
            plugin.awaitSnapshotWork()

            assertEquals(listOf<Any?>("https://x.test/fresh"), capturedNetworkRequests(nextHandler).map { it["name"] })
        } finally {
            PostHog.close()
            PostHog.resetSharedInstance()
        }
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

        assertEquals(
            listOf("hideSurveys"),
            capturedMethodCalls(reattachedMessenger).map { it.first.method }.filter { it == "hideSurveys" },
        )
        assertNoMethodSent(messenger, "hideSurveys")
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

        val defaults = PostHogConfig("test-token")
        val config = assertNotNull(plugin.lastBuiltConfig)
        assertEquals(PostHogCompression.GZIP, config.captureAiCompression)
        assertEquals(defaults.captureAiMaxQueueSize, config.captureAiMaxQueueSize)
        assertEquals(defaults.captureAiTimeout, config.captureAiTimeout)
        assertEquals(defaults.captureAiMaxEventBytes, config.captureAiMaxEventBytes)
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
    fun getSessionReplayState_includesMirrorStateFields() {
        val plugin = PosthogFlutterPlugin()
        plugin.replayNetworkMirrorState = {
            PostHogReplayNetworkMirrorState(
                replayActive = true,
                explicitlyStopped = true,
                replayActivationGeneration = 4L,
                stopGeneration = 2L,
                networkLifecycleGeneration = 9L,
                captureNetworkTimingRemotely = true,
                captureNetworkHeadersRemotely = true,
                captureNetworkBodyRemotely = false,
            )
        }

        val state = reportedState(plugin)

        assertEquals(true, state["isActive"])
        assertEquals(true, state["remoteNetworkTiming"])
        assertEquals(true, state["remoteNetworkHeaders"])
        assertEquals(false, state["remoteNetworkBodies"])
        assertEquals(true, state["explicitlyStopped"])
        assertEquals(4L, state["replayActivationGeneration"])
        assertEquals(2L, state["stopGeneration"])
        assertEquals(9L, state["lifecycleGeneration"])
        assertEquals(false, state["optedOut"])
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

    private fun replayStateCalls(messenger: BinaryMessenger): List<Pair<MethodCall, BinaryMessenger.BinaryReply?>> =
        capturedMethodCalls(messenger, "posthog_flutter/replay_state")
            .filter { it.first.method == "onSessionReplayStateChanged" }

    private fun capturedMethodCalls(
        messenger: BinaryMessenger,
        channel: String = "posthog_flutter",
    ): List<Pair<MethodCall, BinaryMessenger.BinaryReply?>> =
        Mockito
            .mockingDetails(messenger)
            .invocations
            .filter { it.method.name == "send" && it.arguments[0] == channel }
            .map { invocation ->
                val buffer = (invocation.arguments[1] as ByteBuffer).duplicate().also { it.rewind() }
                val reply = invocation.arguments.getOrNull(2) as? BinaryMessenger.BinaryReply
                StandardMethodCodec.INSTANCE.decodeMethodCall(buffer) to reply
            }

    private fun assertNoMethodSent(
        messenger: BinaryMessenger,
        method: String,
    ) {
        assertTrue(capturedMethodCalls(messenger).none { it.first.method == method })
    }

    private fun replyToMint(
        messenger: BinaryMessenger,
        response: ByteBuffer?,
        invocation: Int = 1,
    ): MethodCall {
        val mintCalls = capturedMethodCalls(messenger).filter { it.first.method == "pushIdentityProvider" }
        assertEquals(invocation, mintCalls.size)
        val (call, reply) = mintCalls.last()
        assertNotNull(reply).reply(response)
        return call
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
        assertNoMethodSent(backgroundMessenger, "pushIdentityProvider")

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
        assertNoMethodSent(backgroundMessenger, "pushIdentityProvider")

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
        assertNoMethodSent(owner.messenger, "pushIdentityProvider")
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
        assertNoMethodSent(background.messenger, "pushIdentityProvider")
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
        assertNoMethodSent(backgroundMessenger, "pushIdentityProvider")
    }

    @Test
    fun `toChannelValue keeps primitive arrays the codec can send`() {
        val values = listOf(intArrayOf(1), longArrayOf(2L), floatArrayOf(3f), doubleArrayOf(4.0), byteArrayOf(5))

        values.forEach { assertSame(it, toChannelValue(it)) }
    }
}
