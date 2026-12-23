package com.posthog.flutter

import com.posthog.PostHog
import com.posthog.android.PostHogAndroid
import com.posthog.android.PostHogAndroidConfig
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.ArgumentCaptor
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class TracingIdsTest {
    @Before
    fun setUp() {
        val config =
            PostHogAndroidConfig("tracing-ids-test", "http://127.0.0.1:1").apply {
                preloadFeatureFlags = false
                captureApplicationLifecycleEvents = false
                captureDeepLinks = false
                addBeforeSend { null }
            }
        PostHogAndroid.setup(RuntimeEnvironment.getApplication(), config)
    }

    @After
    fun tearDown() {
        PostHog.close()
    }

    private fun tracingIds(): Map<*, *> {
        val result = Mockito.mock(MethodChannel.Result::class.java)
        PosthogFlutterPlugin().onMethodCall(MethodCall("getTracingIds", null), result)
        val captor = ArgumentCaptor.forClass(Map::class.java)
        Mockito.verify(result).success(captor.capture())
        return captor.value
    }

    @Test
    fun answersTheDistinctIdAndSessionIdAsStrings() {
        PostHog.startSession()
        val sessionId = assertNotNull(PostHog.getSessionId()).toString()
        assertNotEquals("", PostHog.distinctId())

        assertEquals(
            mapOf("distinctId" to PostHog.distinctId(), "sessionId" to sessionId, "optedOut" to false),
            tracingIds(),
        )
    }

    @Test
    fun answersANullSessionIdWhenNoSessionIsActive() {
        PostHog.endSession()

        assertEquals(
            mapOf("distinctId" to PostHog.distinctId(), "sessionId" to null, "optedOut" to false),
            tracingIds(),
        )
    }
}
