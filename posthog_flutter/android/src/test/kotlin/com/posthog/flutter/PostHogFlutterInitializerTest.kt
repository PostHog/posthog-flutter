package com.posthog.flutter

import android.app.ActivityManager
import android.content.Context
import android.os.Bundle
import android.os.Looper
import android.os.Process
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ProcessLifecycleOwner
import com.posthog.PostHog
import com.posthog.PostHogBeforeSend
import com.posthog.PostHogEvent
import com.posthog.android.PostHogAndroid
import com.posthog.android.PostHogAndroidConfig
import com.posthog.logs.PostHogLogSeverity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowApplication
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28])
class PostHogFlutterInitializerTest {
    private val app = RuntimeEnvironment.getApplication()

    @After
    fun tearDown() {
        PostHog.close()
        PosthogFlutterPlugin.resetNativeBeforeSendForTesting()
    }

    @Test
    fun create_inMainProcess_setsUpFromManifest() {
        setMetaData()

        runInitializer(processName = app.packageName)

        val config = assertNotNull(PostHog.getConfig<PostHogAndroidConfig>())
        assertEquals("posthog-flutter", config.sdkName)
        assertEquals(TEST_HOST, config.host)
        assertFalse(config.captureScreenViews)
        assertFalse(config.captureDeepLinks)
    }

    @Test
    fun create_inSecondaryProcess_skipsSetup() {
        setMetaData()

        assertNoSetup { runInitializer(processName = "${app.packageName}:remote") }
    }

    @Test
    fun create_withAutoInitOff_skipsSetup() {
        setMetaData(autoInit = false)

        assertNoSetup { runInitializer(processName = app.packageName) }
    }

    @Test
    fun create_withoutToken_skipsSetup() {
        setMetaData(token = null)

        assertNoSetup { runInitializer(processName = app.packageName) }
    }

    @Test
    fun addBeforeSend_afterEarlySetup_appliesToEvents() {
        setMetaData()
        runInitializer(processName = app.packageName)

        PosthogFlutterPlugin.addBeforeSend { null }

        val hooks = assertNotNull(PostHog.getConfig<PostHogAndroidConfig>()).beforeSendList
        val result =
            hooks.fold<PostHogBeforeSend, PostHogEvent?>(PostHogEvent("custom", "id", properties = mutableMapOf())) { event, hook ->
                event?.let { hook.run(it) }
            }
        assertNull(result)
    }

    @Test
    fun create_thenAppSetupBeforeLooperRuns_keepsAppConfig() {
        setMetaData()
        ShadowApplication.setProcessName(app.packageName)
        val own = PostHogAndroidConfig("app-own-token", TEST_HOST)

        PostHogFlutterInitializer().create(app)
        PostHogAndroid.setup(app, own)
        shadowOf(Looper.getMainLooper()).idle()

        assertSame(own, PostHog.getConfig<PostHogAndroidConfig>())
    }

    @Test
    fun engineAttach_afterEarlySetup_keepsEarlyConfig() {
        setMetaData()
        runInitializer(processName = app.packageName)
        val early = assertNotNull(PostHog.getConfig<PostHogAndroidConfig>())
        val plugin = PosthogFlutterPlugin()

        attach(plugin)

        assertSame(early, PostHog.getConfig<PostHogAndroidConfig>())
        assertNotSame(early, plugin.lastBuiltConfig)
    }

    @Test
    fun engineAttach_inForeground_afterEarlySetup_keepsAppInForeground() {
        val lifecycle = ProcessLifecycleOwner.get().lifecycle as LifecycleRegistry
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        setMetaData()
        runInitializer(processName = app.packageName)
        val appStates = mutableListOf<String?>()
        assertNotNull(PostHog.getConfig<PostHogAndroidConfig>()).logs.addBeforeSend { record ->
            appStates.add(record.appState)
            null
        }
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        try {
            attach(PosthogFlutterPlugin())
            PostHog.captureLog("after-attach", PostHogLogSeverity.INFO)

            assertEquals(listOf<String?>("foreground"), appStates)
        } finally {
            lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        }
    }

    @Test
    @Config(sdk = [27])
    fun isMainProcess_beforeApi28_readsRunningProcesses() {
        val activityManager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager

        shadowOf(activityManager).setProcesses(listOf(runningProcess(app.packageName)))
        assertTrue(PostHogFlutterInitializer.isMainProcess(app))

        shadowOf(activityManager).setProcesses(listOf(runningProcess("${app.packageName}:remote")))
        assertFalse(PostHogFlutterInitializer.isMainProcess(app))
    }

    private fun runningProcess(name: String) =
        ActivityManager.RunningAppProcessInfo().apply {
            processName = name
            pid = Process.myPid()
        }

    private fun assertNoSetup(block: () -> Unit) {
        val before = PostHog.getConfig<PostHogAndroidConfig>()
        block()
        assertSame(before, PostHog.getConfig<PostHogAndroidConfig>())
    }

    private fun runInitializer(processName: String) {
        ShadowApplication.setProcessName(processName)
        PostHogFlutterInitializer().create(app)
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun setMetaData(
        autoInit: Boolean = true,
        token: String? = "initializer-test-token",
    ) {
        val metaData =
            Bundle().apply {
                putBoolean("com.posthog.posthog.AUTO_INIT", autoInit)
                token?.let { putString("com.posthog.posthog.PROJECT_TOKEN", it) }
                putString("com.posthog.posthog.POSTHOG_HOST", TEST_HOST)
            }
        shadowOf(app.packageManager).getInternalMutablePackageInfo(app.packageName).applicationInfo!!.metaData = metaData
    }

    @Suppress("DEPRECATION")
    private fun attach(plugin: PosthogFlutterPlugin) {
        val binding = Mockito.mock(FlutterPlugin.FlutterPluginBinding::class.java)
        Mockito.`when`(binding.applicationContext).thenReturn(app)
        Mockito.`when`(binding.binaryMessenger).thenReturn(Mockito.mock(BinaryMessenger::class.java))
        Mockito.`when`(binding.flutterEngine).thenReturn(Mockito.mock(FlutterEngine::class.java))
        plugin.onAttachedToEngine(binding)
    }

    private companion object {
        const val TEST_HOST = "http://127.0.0.1:1"
    }
}
