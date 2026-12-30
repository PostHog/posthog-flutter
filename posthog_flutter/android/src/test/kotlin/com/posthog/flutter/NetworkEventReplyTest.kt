package com.posthog.flutter

import android.os.Looper
import com.posthog.PostHog
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Dart holds a record's body budget until the reply, so every record gets one, after its work. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class NetworkEventReplyTest {
    private val plugin = PosthogFlutterPlugin()
    private val result = Mockito.mock(MethodChannel.Result::class.java)
    private var sentCount = 0

    @Before
    fun setUp() {
        PostHog.close()
        plugin.networkCaptureGate = { true }
        plugin.networkEventSender = { _, _, _, _, _, _ -> sentCount++ }
    }

    @After
    fun tearDown() {
        plugin.onMethodCall(MethodCall("close", null), Mockito.mock(MethodChannel.Result::class.java))
    }

    @Test
    fun repliesOnlyAfterTheRecordWasSent() {
        val sending = CountDownLatch(1)
        val release = CountDownLatch(1)
        plugin.networkEventSender = { _, _, _, _, _, _ ->
            sending.countDown()
            release.await(5, TimeUnit.SECONDS)
        }

        send()
        assertTrue(sending.await(5, TimeUnit.SECONDS))
        shadowOf(Looper.getMainLooper()).idle()
        Mockito.verifyNoInteractions(result)

        release.countDown()
        assertRepliedOnce()
    }

    @Test
    fun repliesOnceWhenTheGateIsClosed() {
        plugin.networkCaptureGate = { false }

        send()

        assertRepliedOnce()
        assertEquals(0, sentCount)
    }

    @Test
    fun repliesOnceWhenTheSdkIsNotSetUp() {
        plugin.networkCaptureGate = { plugin.isNetworkCaptureEnabled() }

        send()

        assertRepliedOnce()
        assertEquals(0, sentCount)
    }

    @Test
    fun repliesOnceWhenTheRecordIsRestricted() {
        attach()
        val args = mapOf("projectToken" to "reply-test-token", "host" to "http://127.0.0.1:1", "restrictsNetworkRecords" to true)
        plugin.onMethodCall(MethodCall("setup", args), Mockito.mock(MethodChannel.Result::class.java))

        send(hasConfig = false)

        assertRepliedOnce()
        assertEquals(0, sentCount)
    }

    @Test
    fun repliesWithSuccessWhenTheSenderThrows() {
        plugin.networkEventSender = { _, _, _, _, _, _ -> error("sender failed") }

        send()

        assertRepliedOnce()
    }

    @Test
    fun repliesOnceWhenTheEngineIsAlreadyDetached() {
        plugin.onDetachedFromEngine(attach())

        send()

        shadowOf(Looper.getMainLooper()).idle()
        assertOnlyOneSuccess()
        assertEquals(0, sentCount)
    }

    @Test
    fun repliesOnceWhenTheEngineDetachesWhileTheRecordIsQueued() {
        val binding = attach()
        val release = CountDownLatch(1)
        val drained = CountDownLatch(1)
        plugin.networkEventSender = { _, _, _, _, _, _ ->
            sentCount++
            if (sentCount == 1) release.await(5, TimeUnit.SECONDS) else drained.countDown()
        }
        send()
        // The executor runs one record at a time, so the first reply is posted before this one is sent.
        send(Mockito.mock(MethodChannel.Result::class.java))

        plugin.onDetachedFromEngine(binding)
        release.countDown()
        assertTrue(drained.await(5, TimeUnit.SECONDS))

        shadowOf(Looper.getMainLooper()).idle()
        assertOnlyOneSuccess()
    }

    private fun send(
        reply: MethodChannel.Result = result,
        hasConfig: Boolean = true,
    ) {
        val args =
            mapOf(
                "url" to "https://x.test/a",
                "method" to "GET",
                "startTimestampMs" to 1_000L,
                "durationMs" to 50L,
                "responseBody" to "res",
                "hasConfig" to hasConfig,
            )
        plugin.onMethodCall(MethodCall("sendNetworkEvent", args), reply)
    }

    private fun assertRepliedOnce() {
        plugin.awaitSnapshotWork()
        shadowOf(Looper.getMainLooper()).idle()
        assertOnlyOneSuccess()
    }

    private fun assertOnlyOneSuccess() {
        Mockito.verify(result).success(null)
        Mockito.verifyNoMoreInteractions(result)
    }

    @Suppress("DEPRECATION")
    private fun attach(): FlutterPlugin.FlutterPluginBinding {
        val binding = Mockito.mock(FlutterPlugin.FlutterPluginBinding::class.java)
        Mockito.`when`(binding.applicationContext).thenReturn(RuntimeEnvironment.getApplication())
        Mockito.`when`(binding.binaryMessenger).thenReturn(Mockito.mock(BinaryMessenger::class.java))
        Mockito.`when`(binding.flutterEngine).thenReturn(Mockito.mock(FlutterEngine::class.java))
        plugin.onAttachedToEngine(binding)
        return binding
    }
}
