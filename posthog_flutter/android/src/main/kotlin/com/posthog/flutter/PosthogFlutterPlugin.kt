package com.posthog.flutter

import android.app.Activity
import android.app.Application
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.PixelCopy
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager.LayoutParams.FLAG_SECURE
import androidx.annotation.RequiresApi
import androidx.annotation.VisibleForTesting
import com.posthog.PersonProfiles
import com.posthog.PostHog
import com.posthog.PostHogBeforeSend
import com.posthog.PostHogBootstrapConfig
import com.posthog.PostHogCompression
import com.posthog.PostHogConfig
import com.posthog.PostHogEvent
import com.posthog.PostHogFeatureFlagsLoaded
import com.posthog.PostHogFeatureFlagsSubscription
import com.posthog.android.PostHogAndroid
import com.posthog.android.PostHogAndroidConfig
import com.posthog.android.internal.getApplicationInfo
import com.posthog.android.replay.PostHogInternalReplayApi
import com.posthog.android.replay.PostHogReplayIntegration
import com.posthog.android.replay.PostHogScreenshotColorMode
import com.posthog.internal.PostHogSessionManager
import com.posthog.logs.PostHogLogSeverity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import java.util.Date
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

private const val FLUTTER_VIEW_CLASS_PREFIX = "io.flutter"
private const val OCCLUSION_TICK_MS = 1000L

// The extra posthog-android reads a tray tap from, and dedupes it by.
private const val GOOGLE_MESSAGE_ID = "google.message_id"

// Ticks a not-occluded read must repeat before it ends an episode. Both the
// active and the inactive path debounce, and they have to agree.
private const val END_DEBOUNCE_TICKS = 1

private const val BRIDGE_FAILURE_STRIKE_LIMIT = 3

private const val BUILT_EVENT_TIMEOUT_MS = 60_000L

/** PosthogFlutterPlugin */
class PosthogFlutterPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodCallHandler {
    // / The MethodChannel that will be the communication between Flutter and native Android
    // /
    // / This local reference serves to register the plugin with the Flutter Engine and unregister it
    // / when the Flutter Engine is detached from the Activity
    private lateinit var channel: MethodChannel

    private lateinit var applicationContext: Context
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var application: Application? = null

    private var postHogConfig: PostHogAndroidConfig? = null

    // Events built for the Dart beforeSend callbacks, keyed by uuid, until Dart
    // sends or drops them. Main-thread confined, like the channel callbacks.
    // An event whose callbacks haven't finished after BUILT_EVENT_TIMEOUT_MS is
    // dropped on the next build, so a callback that never completes can't keep
    // it in memory.
    // setup and close clear it, so a build can't be sent through a reconfigured SDK.
    private val builtEvents = mutableMapOf<String, Pair<PostHogEvent, Long>>()

    // Test seam: captures the built config even if setup() throws (mock Context in
    // unit tests). postHogConfig only tracks the config native accepted, so production
    // readers never see a rejected one.
    @VisibleForTesting
    internal var lastBuiltConfig: PostHogAndroidConfig? = null

    // Occluded = host activity STOPPED (not just paused — a translucent/dialog
    // activity pauses the host while Flutter stays visible) AND one of our own
    // activities resumed on top (a stopped host alone is just backgrounding).
    // Out-of-process covers (Custom Tabs, Google Pay) are intentionally missed.
    @Volatile
    private var isHostActivityStopped = false

    // Dart's feature flags lifecycle, sent with setup, reset and close. Each
    // flags notification carries the one current when it fired, so Dart can
    // drop loads from before a reset or close.
    @Volatile
    private var flagsGeneration = 0

    // A count, not a boolean: under multi-resume (Android 10+ split-screen)
    // two non-host activities can be resumed at once, and pausing one must
    // not read as "nothing covers the host" while the other still does.
    @Volatile
    private var otherResumedCount = 0

    private val activityLifecycleCallbacks =
        object : Application.ActivityLifecycleCallbacks {
            override fun onActivityResumed(act: Activity) {
                if (act !== activity) {
                    otherResumedCount++
                    nudgeOcclusionDetector()
                }
            }

            override fun onActivityPaused(act: Activity) {
                // Floor at zero: a pause for a resume we never observed (the
                // callbacks registered while it was already resumed) must not
                // underflow the count.
                if (act !== activity && otherResumedCount > 0) {
                    otherResumedCount--
                }
            }

            override fun onActivityCreated(
                act: Activity,
                savedInstanceState: Bundle?,
            ) {}

            override fun onActivityStarted(act: Activity) {
                if (act === activity) {
                    isHostActivityStopped = false
                    nudgeOcclusionDetector()
                }
            }

            override fun onActivityStopped(act: Activity) {
                if (act === activity) {
                    isHostActivityStopped = true
                    nudgeOcclusionDetector()
                }
            }

            override fun onActivitySaveInstanceState(
                act: Activity,
                outState: Bundle,
            ) {}

            override fun onActivityDestroyed(act: Activity) {}
        }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var bitmapExportExecutor = Executors.newSingleThreadExecutor()

    // Single-threaded so a meta event can never be overtaken by the frame
    // it describes.
    private var snapshotSendExecutor = Executors.newSingleThreadExecutor()

    // The native SDK stamps its replay events (touches, bridged frames) with
    // config.dateProvider, which prefers the network-time clock on API 33+ and
    // can diverge from System.currentTimeMillis. Replay is ordered by
    // timestamp, so Flutter frames must use the same clock.
    private val snapshotSender = SnapshotSender(currentTimeMillis = ::replayTimeMillis)

    @VisibleForTesting
    internal var networkCaptureGate: () -> Boolean = { isNetworkCaptureEnabled() }

    @VisibleForTesting
    internal var networkEventSender: (String, String, Int?, Long, Long, Long?) -> Unit = { url, method, status, start, duration, size ->
        snapshotSender.sendNetworkEvent(url, method, status, start, duration, size)
    }

    @VisibleForTesting
    internal fun awaitSnapshotWork() {
        snapshotSendExecutor.submit {}.get(5, TimeUnit.SECONDS)
    }

    private fun replayTimeMillis(): Long = postHogConfig?.dateProvider?.currentTimeMillis() ?: System.currentTimeMillis()

    private var flutterSurveysDelegate: PostHogFlutterSurveysDelegate? = null

    private var featureFlagsSubscription: PostHogFeatureFlagsSubscription? = null
    private val engineLifecycleListener =
        object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {
                // Hot restart replaces Dart without detaching the native plugin.
                flutterSurveysDelegate?.detachFromEngine()
            }

            override fun onEngineWillDestroy() {}
        }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        if (bitmapExportExecutor.isShutdown) {
            bitmapExportExecutor = Executors.newSingleThreadExecutor()
        }
        if (snapshotSendExecutor.isShutdown) {
            snapshotSendExecutor = Executors.newSingleThreadExecutor()
        }
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "posthog_flutter")

        this.applicationContext = flutterPluginBinding.applicationContext
        // Before initPlugin, so this also catches the first load of a native auto-init.
        featureFlagsSubscription?.unsubscribe()
        featureFlagsSubscription =
            PostHog.onFeatureFlags { loaded ->
                Log.i("PostHogFlutter", "Android onFeatureFlags triggered. Notifying Dart.")
                invokeFlutterMethod(
                    "onFeatureFlagsCallback",
                    loaded.toFlutterMap() + ("generation" to flagsGeneration),
                )
            }
        initPlugin()

        channel.setMethodCallHandler(this)
        @Suppress("DEPRECATION")
        val engine = flutterPluginBinding.flutterEngine
        engine.addEngineLifecycleListener(engineLifecycleListener)
    }

    private fun initPlugin() {
        try {
            val ai = getApplicationInfo(applicationContext)
            val bundle = ai.metaData ?: Bundle()
            val autoInit = bundle.getBoolean("com.posthog.posthog.AUTO_INIT", true)

            if (!autoInit) {
                Log.i("PostHog", "com.posthog.posthog.AUTO_INIT is disabled!")
                return
            }

            val projectToken = bundle.getString("com.posthog.posthog.PROJECT_TOKEN")?.trim()

            if (projectToken.isNullOrEmpty()) {
                Log.e("PostHog", "com.posthog.posthog.PROJECT_TOKEN must be provided!")
                return
            }

            val host =
                bundle
                    .getString("com.posthog.posthog.POSTHOG_HOST", PostHogConfig.DEFAULT_HOST)
                    ?.trim()
                    ?.takeIf { it.isNotEmpty() }
                    ?: PostHogConfig.DEFAULT_HOST
            // Check new key first, then legacy key, default to true
            val captureApplicationLifecycleEvents =
                if (bundle.containsKey("com.posthog.posthog.CAPTURE_APPLICATION_LIFECYCLE_EVENTS")) {
                    bundle.getBoolean("com.posthog.posthog.CAPTURE_APPLICATION_LIFECYCLE_EVENTS", true)
                } else {
                    bundle.getBoolean("com.posthog.posthog.TRACK_APPLICATION_LIFECYCLE_EVENTS", true)
                }
            val debug = bundle.getBoolean("com.posthog.posthog.DEBUG", false)
            val capturePushNotificationSubscriptions =
                bundle.getBoolean("com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_SUBSCRIPTIONS", true)
            val capturePushNotificationOpened =
                bundle.getBoolean("com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_OPENED", true)

            val posthogConfig = mutableMapOf<String, Any>()
            posthogConfig["projectToken"] = projectToken
            posthogConfig["host"] = host
            posthogConfig["captureApplicationLifecycleEvents"] = captureApplicationLifecycleEvents
            posthogConfig["debug"] = debug
            posthogConfig["capturePushNotificationSubscriptions"] = capturePushNotificationSubscriptions
            posthogConfig["capturePushNotificationOpened"] = capturePushNotificationOpened

            setupPostHog(posthogConfig)
        } catch (e: Throwable) {
            Log.e("PostHog", "initPlugin error: $e")
        }
    }

    override fun onMethodCall(
        call: MethodCall,
        result: Result,
    ) {
        when (call.method) {
            "setup" -> {
                setup(call, result)
            }

            "identify" -> {
                identify(call, result)
            }

            "setPersonProperties" -> {
                setPersonProperties(call, result)
            }

            "capture" -> {
                capture(call, result)
            }

            "captureAi" -> {
                captureAi(call, result)
            }

            "captureFeatureView" -> {
                captureFeatureView(call, result)
            }

            "captureFeatureInteraction" -> {
                captureFeatureInteraction(call, result)
            }

            "screen" -> {
                screen(call, result)
            }

            "buildEvent" -> {
                buildEvent(call, result)
            }

            "sendBuiltEvent" -> {
                sendBuiltEvent(call, result)
            }

            "discardBuiltEvent" -> {
                discardBuiltEvent(call, result)
            }

            "captureLog" -> {
                captureLog(call, result)
            }

            "alias" -> {
                alias(call, result)
            }

            "distinctId" -> {
                distinctId(result)
            }

            "reset" -> {
                updateFlagsGeneration(call)
                reset(result)
            }

            "disable" -> {
                disable(result)
            }

            "enable" -> {
                enable(result)
            }

            "isOptOut" -> {
                isOptOut(result)
            }

            "isFeatureEnabled" -> {
                isFeatureEnabled(call, result)
            }

            "reloadFeatureFlags" -> {
                reloadFeatureFlags(result)
            }

            "setPersonPropertiesForFlags" -> {
                setPersonPropertiesForFlags(call, result)
            }

            "resetPersonPropertiesForFlags" -> {
                resetPersonPropertiesForFlags(result)
            }

            "setGroupPropertiesForFlags" -> {
                setGroupPropertiesForFlags(call, result)
            }

            "resetGroupPropertiesForFlags" -> {
                resetGroupPropertiesForFlags(call, result)
            }

            "group" -> {
                group(call, result)
            }

            "getFeatureFlag" -> {
                getFeatureFlag(call, result)
            }

            "getFeatureFlagResult" -> {
                getFeatureFlagResult(call, result)
            }

            "getAllFeatureFlags" -> {
                getAllFeatureFlags(result)
            }

            "register" -> {
                register(call, result)
            }

            "unregister" -> {
                unregister(call, result)
            }

            "registerOptions" -> {
                registerOptions(call, result)
            }

            "unregisterOptions" -> {
                unregisterOptions(call, result)
            }

            "setAppLanguage" -> {
                setAppLanguage(call, result)
            }

            "debug" -> {
                debug(call, result)
            }

            "flush" -> {
                flush(result)
            }

            "captureException" -> {
                captureException(call, result)
            }

            "addExceptionStep" -> {
                addExceptionStep(call, result)
            }

            "close" -> {
                updateFlagsGeneration(call)
                close(result)
            }

            "registerPushNotificationToken" -> {
                registerPushNotificationToken(call, result)
            }

            "unregisterPushNotificationToken" -> {
                unregisterPushNotificationToken(result)
            }

            "capturePushNotificationOpened" -> {
                capturePushNotificationOpened(call, result)
            }

            "sendMetaEvent" -> {
                handleMetaEvent(call, result)
            }

            "sendNetworkEvent" -> {
                handleNetworkEvent(call, result)
            }

            "sendFullSnapshot" -> {
                handleSendFullSnapshot(call, result)
            }

            "captureNativeScreenshots" -> {
                handleCaptureNativeScreenshots(call, result)
            }

            "enableNativeBridge" -> {
                try {
                    // Episode-scoped: a stale enable must not re-arm the bridge
                    // for an episode Dart never handed off.
                    val episode = call.argument<Int>("episode")
                    val accepted =
                        isOccluded &&
                            episode == occlusionEpisode &&
                            replayIntegration() != null &&
                            isSessionReplayActive()
                    if (accepted) {
                        bridgeEnabled = true
                        nudgeOcclusionDetector()
                    }
                    result.success(accepted)
                } catch (e: Throwable) {
                    // A decline never throws across the channel; Dart falls
                    // back to the placeholder.
                    result.success(false)
                }
            }

            "setCaptureNativeScreens" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                mainHandler.post {
                    if (enabled) {
                        startOcclusionDetector()
                    } else {
                        disableOcclusionDetector()
                    }
                }
                result.success(null)
            }

            "isSessionReplayActive" -> {
                result.success(isSessionReplayActive())
            }

            "getSessionReplayState" -> {
                result.success(getSessionReplayState())
            }

            "startSessionRecording" -> {
                startSessionRecording(call, result)
            }

            "stopSessionRecording" -> {
                stopSessionRecording(result)
            }

            "getSessionId" -> {
                getSessionId(result)
            }

            "openUrl" -> {
                openUrl(call, result)
            }

            "surveyAction" -> {
                handleSurveyAction(call, result)
            }

            else -> {
                result.notImplemented()
            }
        }
    }

    private fun isSessionReplayActive(): Boolean = PostHog.isSessionReplayActive()

    // peekSessionId(), not getSessionId(): the expiring accessor would rotate the
    // session from this read, moving where the idle and maximum-duration bounds
    // are applied. The send still resolves an expiring id, as it always has.
    private fun getSessionReplayState(): Map<String, Any?> {
        val state =
            mutableMapOf<String, Any?>(
                "isActive" to isSessionReplayActive(),
                "sessionId" to PostHogSessionManager.peekSessionId()?.toString(),
                "secure" to isWindowSecure(),
            )
        resolvedMaskFlags()?.let { (maskAllTexts, maskAllImages) ->
            state["maskAllTexts"] = maskAllTexts
            state["maskAllImages"] = maskAllImages
        }
        return state
    }

    @VisibleForTesting
    internal var resolvedMaskFlags: () -> Pair<Boolean, Boolean>? = ::resolvedMaskFlagsFromIntegration

    @OptIn(PostHogInternalReplayApi::class)
    private fun resolvedMaskFlagsFromIntegration(): Pair<Boolean, Boolean>? =
        replayIntegration()?.let { it.resolvedMaskAllTextInputs() to it.resolvedMaskAllImages() }

    private fun isWindowSecure(): Boolean = ((activity?.window?.attributes?.flags ?: 0) and FLAG_SECURE) != 0

    // Dart's capture-time value plus a send-time re-check, so a frame stays masked
    // if FLAG_SECURE clears (e.g. the secure screen is popped) before it's sent.
    @VisibleForTesting
    internal fun isFrameMasked(secureAtCapture: Boolean): Boolean = secureAtCapture || isWindowSecure()

    private fun startSessionRecording(
        call: MethodCall,
        result: Result,
    ) {
        val resumeCurrent = call.arguments as? Boolean ?: true
        PostHog.startSessionReplay(resumeCurrent)
        result.success(null)
    }

    private fun stopSessionRecording(result: Result) {
        PostHog.stopSessionReplay()
        result.success(null)
    }

    private fun handleMetaEvent(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val width = call.argument<Int>("width") ?: 0
            val height = call.argument<Int>("height") ?: 0
            val screen = call.argument<String>("screen") ?: ""

            if (width == 0 || height == 0) {
                result.error("INVALID_ARGUMENT", "Width or height is 0", null)
                return
            }

            val timestampMs = replayTimeMillis()
            submitSnapshotWork(result) { snapshotSender.sendMetaEvent(width, height, screen, timestampMs) }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    @VisibleForTesting
    internal fun isNetworkCaptureEnabled(
        remoteEnabled: Boolean? = PostHog.getConfig<PostHogConfig>()?.remoteConfigHolder?.isCaptureNetworkTimingEnabled(),
        replayActive: Boolean = isSessionReplayActive(),
    ): Boolean = (remoteEnabled ?: true) && replayActive

    private fun handleNetworkEvent(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val url = call.argument<String>("url")
            val method = call.argument<String>("method")
            val startMs = call.argument<Number>("startTimestampMs")?.toLong()
            val durationMs = call.argument<Number>("durationMs")?.toLong()
            if (url == null || method == null || startMs == null || durationMs == null) {
                result.error("INVALID_ARGUMENT", "Missing network event arguments", null)
                return
            }
            val statusCode = call.argument<Number>("statusCode")?.toInt()
            val transferSize = call.argument<Number>("transferSize")?.toLong()

            // Dart doesn't await the reply; the work runs on the snapshot executor so it
            // stays ordered after queued meta and full-snapshot work.
            result.success(null)
            try {
                snapshotSendExecutor.execute {
                    try {
                        if (networkCaptureGate()) {
                            networkEventSender(url, method, statusCode, startMs, durationMs, transferSize)
                        }
                    } catch (e: Throwable) {
                        Log.w("PostHog", "Network request dropped: $e")
                    }
                }
            } catch (e: Throwable) {
                // Already replied above, so a submit failure must not reach the outer result.error.
                Log.w("PostHog", "Network request dropped, executor is shut down: $e")
            }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    // Replying after the work keeps Dart's await as backpressure: a
    // throttleDelay below the encode time self-regulates instead of growing
    // the queue. Rejection means the engine detached; drop, don't throw.
    private fun submitSnapshotWork(
        result: Result,
        work: () -> Unit,
    ) {
        try {
            snapshotSendExecutor.execute {
                try {
                    work()
                    postSnapshotReply { result.success(null) }
                } catch (e: Throwable) {
                    postSnapshotReply {
                        result.error("PosthogFlutterException", e.localizedMessage, null)
                    }
                }
            }
        } catch (e: RejectedExecutionException) {
            Log.w("PostHog", "Replay snapshot dropped, executor is shut down: $e")
            result.success(null)
        }
    }

    // The engine can detach between the work finishing and the reply landing;
    // replying into a dead channel must not crash the main looper.
    private fun postSnapshotReply(reply: () -> Unit) {
        mainHandler.post {
            try {
                reply()
            } catch (e: Throwable) {
                Log.w("PostHog", "Replay snapshot reply dropped: $e")
            }
        }
    }

    private fun setup(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val args = call.arguments() as Map<String, Any>? ?: mapOf<String, Any>()
            if (args.isEmpty()) {
                result.error("PosthogFlutterException", "Arguments is null or empty", null)
                return
            }

            builtEvents.clear()
            updateFlagsGeneration(call)
            setupPostHog(args)

            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun setupPostHog(posthogConfig: Map<String, Any>) {
        val projectToken = (posthogConfig["projectToken"] as String?)?.trim()
        if (projectToken.isNullOrEmpty()) {
            Log.e("PostHog", "projectToken must be provided!")
            return
        }

        val host =
            (posthogConfig["host"] as String?)
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: PostHogConfig.DEFAULT_HOST

        val config =
            PostHogAndroidConfig(projectToken, host).apply {
                captureScreenViews = false
                captureDeepLinks = false
                posthogConfig.getIfNotNull<Boolean>("captureApplicationLifecycleEvents") {
                    captureApplicationLifecycleEvents = it
                }
                posthogConfig.getIfNotNull<Boolean>("debug") {
                    debug = it
                }
                posthogConfig.getIfNotNull<Int>("flushAt") {
                    flushAt = it
                }
                posthogConfig.getIfNotNull<Int>("maxQueueSize") {
                    maxQueueSize = it
                }
                posthogConfig.getIfNotNull<Int>("maxBatchSize") {
                    maxBatchSize = it
                }
                posthogConfig.getIfNotNull<Int>("flushInterval") {
                    flushIntervalSeconds = it
                }
                posthogConfig.getIfNotNull<Boolean>("sendFeatureFlagEvents") {
                    sendFeatureFlagEvent = it
                }
                posthogConfig.getIfNotNull<Boolean>("preloadFeatureFlags") {
                    preloadFeatureFlags = it
                }
                posthogConfig.getIfNotNull<List<String>>("evaluationContexts") {
                    evaluationContexts = it
                }
                posthogConfig.getIfNotNull<Int>("featureFlagRequestMaxRetries") {
                    featureFlagRequestMaxRetries = it
                }
                posthogConfig.getIfNotNull<Boolean>("optOut") {
                    optOut = it
                }
                posthogConfig.getIfNotNull<String>("personProfiles") {
                    when (it) {
                        "never" -> personProfiles = PersonProfiles.NEVER
                        "always" -> personProfiles = PersonProfiles.ALWAYS
                        "identifiedOnly" -> personProfiles = PersonProfiles.IDENTIFIED_ONLY
                    }
                }
                posthogConfig.getIfNotNull<String>("compression") {
                    when (it) {
                        "gzip" -> compression = PostHogCompression.GZIP
                        "none" -> compression = PostHogCompression.NONE
                    }
                }
                posthogConfig.getIfNotNull<String>("captureAiCompression") {
                    when (it) {
                        "gzip" -> captureAiCompression = PostHogCompression.GZIP
                        "none" -> captureAiCompression = PostHogCompression.NONE
                    }
                }
                posthogConfig.getIfNotNull<Int>("captureAiMaxQueueSize") {
                    captureAiMaxQueueSize = it
                }
                posthogConfig.getIfNotNull<Int>("captureAiTimeoutSeconds") {
                    captureAiTimeout = it
                }
                posthogConfig.getIfNotNull<Int>("captureAiMaxEventBytes") {
                    captureAiMaxEventBytes = it
                }
                posthogConfig.getIfNotNull<Boolean>("sessionReplay") {
                    sessionReplay = it
                }

                this.sessionReplayConfig.captureLogcat = false

                posthogConfig.getIfNotNull<Map<String, Any>>("sessionReplayConfig") { replayConfig ->
                    this.sessionReplayConfig.captureTouches = replayConfig["captureTouches"] as? Boolean ?: true
                    replayConfig.getIfNotNull<Double>("sampleRate") {
                        this.sessionReplayConfig.sampleRate = it
                    }
                    (replayConfig["throttleDelayMs"] as? Number)?.let {
                        this.sessionReplayConfig.throttleDelayMs = it.toLong()
                    }
                    this.sessionReplayConfig.verifyScreenshotMaskAlignment =
                        replayConfig["verifyScreenshotMaskAlignment"] as? Boolean ?: false
                    (replayConfig["screenshotScale"] as? Number)?.let {
                        this.sessionReplayConfig.screenshotScale = it.toFloat()
                    }
                    (replayConfig["screenshotCompressionQuality"] as? Number)?.let {
                        this.sessionReplayConfig.screenshotCompressionQuality = it.toInt()
                    }
                    this.sessionReplayConfig.screenshotColorMode =
                        when (replayConfig["screenshotColorMode"]) {
                            "rgb565" -> PostHogScreenshotColorMode.RGB_565
                            else -> PostHogScreenshotColorMode.ARGB_8888
                        }
                    // Unconditional: only bridged captures read these, so a
                    // runtime bridge toggle honors them.
                    (replayConfig["maskAllTexts"] as? Boolean)?.let {
                        this.sessionReplayConfig.maskAllTextInputs = it
                    }
                    (replayConfig["maskAllImages"] as? Boolean)?.let {
                        this.sessionReplayConfig.maskAllImages = it
                    }
                    if (sessionReplay) {
                        val captureNativeScreens =
                            replayConfig["captureNativeScreens"] as? Boolean ?: false
                        if (captureNativeScreens) {
                            mainHandler.post { startOcclusionDetector() }
                        } else {
                            mainHandler.post { disableOcclusionDetector() }
                        }
                    } else {
                        mainHandler.post { disableOcclusionDetector() }
                    }
                }

                // Configure surveys
                posthogConfig.getIfNotNull<Boolean>("surveys") {
                    surveys = it
                    if (surveys) {
                        // The native SDK ignores a repeated setup() and keeps the delegate from the
                        // first one. A new instance here would render nothing yet still receive
                        // every Dart survey action, so each action comes back as SurveyInvalidated.
                        val delegate = flutterSurveysDelegate ?: PostHogFlutterSurveysDelegate(channel)
                        // Dart's setup confirms its handler is ready before resuming a detached survey.
                        delegate.attachToEngine(channel)
                        surveysConfig.surveysDelegate = delegate
                        flutterSurveysDelegate = delegate
                    }
                }

                // Configure error tracking autocapture
                posthogConfig.getIfNotNull<Map<String, Any>>("errorTrackingConfig") { errorConfig ->
                    errorConfig.getIfNotNull<Boolean>("captureNativeExceptions") {
                        errorTrackingConfig.autoCapture = it
                    }
                    errorConfig.getIfNotNull<Boolean>("captureNativeCrashes") {
                        errorTrackingConfig.captureNativeCrashes = it
                    }
                    errorConfig.getIfNotNull<List<String>>("inAppIncludes") { includes ->
                        errorTrackingConfig.inAppIncludes.addAll(includes)
                    }
                    errorConfig.getIfNotNull<Map<String, Any>>("exceptionSteps") { stepsConfig ->
                        stepsConfig.getIfNotNull<Boolean>("enabled") {
                            errorTrackingConfig.exceptionSteps.enabled = it
                        }
                        stepsConfig.getIfNotNull<Int>("maxBytes") {
                            errorTrackingConfig.exceptionSteps.maxBytes = it
                        }
                    }
                }

                // Configure logs (beforeSend runs Dart-side). Each field is only
                // present when the user set it; unset fields keep native defaults.
                posthogConfig.getIfNotNull<Map<String, Any>>("logs") { logsConfig ->
                    logsConfig.getIfNotNull<String>("serviceName") {
                        logs.serviceName = it
                    }
                    logsConfig.getIfNotNull<String>("serviceVersion") {
                        logs.serviceVersion = it
                    }
                    logsConfig.getIfNotNull<String>("environment") {
                        logs.environment = it
                    }
                    logsConfig.getIfNotNull<Map<String, Any>>("resourceAttributes") {
                        logs.resourceAttributes = it
                    }
                    logsConfig.getIfNotNull<Int>("flushIntervalSeconds") {
                        logs.flushIntervalSeconds = it
                    }
                    logsConfig.getIfNotNull<Int>("flushAt") {
                        logs.flushAt = it
                    }
                    logsConfig.getIfNotNull<Int>("maxBatchSize") {
                        logs.maxBatchSize = it
                    }
                    logsConfig.getIfNotNull<Int>("maxBufferSize") {
                        logs.maxBufferSize = it
                    }
                    logsConfig.getIfNotNull<Int>("rateCapMaxLogs") {
                        logs.rateCapMaxLogs = it
                    }
                    logsConfig.getIfNotNull<Int>("rateCapWindowSeconds") {
                        logs.rateCapWindowSeconds = it
                    }
                }

                // Bootstrap precedence and flag layering live in the native SDK; forward values only.
                posthogConfig.getIfNotNull<Map<String, Any>>("bootstrap") {
                    this.bootstrap = bootstrapConfigFromMap(it)
                }

                posthogConfig.getIfNotNull<Boolean>("capturePushNotificationSubscriptions") {
                    capturePushNotificationSubscriptions = it
                }
                posthogConfig.getIfNotNull<Boolean>("capturePushNotificationOpened") {
                    capturePushNotificationOpened = it
                }
                posthogConfig.getIfNotNull<Boolean>("pushIdentityProviderEnabled") { enabled ->
                    if (enabled) {
                        // Anchor only if unowned: a live owner is never displaced by a
                        // secondary engine's setup() (e.g. a background isolate). Every
                        // provider-enabled engine is kept as a candidate so detach can
                        // promote a survivor instead of orphaning the route.
                        pushChannelCandidates.add(channel)
                        if (activeChannel == null) {
                            activeChannel = channel
                        }
                        pushIdentityProvider = { distinctId, appId, completion ->
                            runOnMainThread {
                                // Read on the main thread (where detach nulls the field) so
                                // the check and send are atomic w.r.t. teardown; declining
                                // now beats the native 10s mint watchdog timing out.
                                val target = activeChannel
                                if (target == null) {
                                    declinePushIdentity(completion, "no Flutter engine attached")
                                } else {
                                    try {
                                        target.invokeMethod(
                                            "pushIdentityProvider",
                                            mapOf("distinctId" to distinctId, "appId" to appId),
                                            object : MethodChannel.Result {
                                                override fun success(res: Any?) =
                                                    if (res == null || res is String) {
                                                        completion(res as String?)
                                                    } else {
                                                        declinePushIdentity(
                                                            completion,
                                                            "pushIdentityProvider returned a non-String reply",
                                                        )
                                                    }

                                                override fun error(
                                                    errorCode: String,
                                                    errorMessage: String?,
                                                    errorDetails: Any?,
                                                ) = declinePushIdentity(
                                                    completion,
                                                    "pushIdentityProvider threw: $errorCode ${errorMessage.orEmpty()}",
                                                )

                                                override fun notImplemented() =
                                                    declinePushIdentity(
                                                        completion,
                                                        "pushIdentityProvider not implemented on the Dart side",
                                                    )
                                            },
                                        )
                                    } catch (e: Throwable) {
                                        declinePushIdentity(
                                            completion,
                                            "pushIdentityProvider dispatch failed: ${e.message}",
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Flutter apps translate in Dart, so native resources don't say what's shown
                detectAppLanguage = false
                sdkName = "posthog-flutter"
                sdkVersion = postHogVersion

                // Native lifecycle events never pass through Dart, so the version Dart
                // reports at setup is added here, once per app build.
                posthogConfig.getIfNotNull<String>("flutterVersion") { flutterVersion ->
                    if (flutterVersion.isNotEmpty()) {
                        addBeforeSend(
                            PostHogBeforeSend { event ->
                                if (event.event == "Application Installed" || event.event == "Application Updated") {
                                    event.properties?.put("\$flutter_version", flutterVersion)
                                }
                                event
                            },
                        )
                    }
                }
                nativeBeforeSendSnapshot().forEach { this.addBeforeSend(it) }

                posthogConfig.getIfNotNull<Boolean>("disableGeoIp") {
                    disableGeoIp = it
                }
            }

        lastBuiltConfig = config
        PostHogAndroid.setup(applicationContext, config)
        // Native ignores setup while an instance is active, so follow the config it actually holds.
        val activeConfig = PostHog.getConfig<PostHogConfig>() as? PostHogAndroidConfig
        if (activeConfig !== postHogConfig) {
            postHogConfig = activeConfig
            cachedReplayIntegration = null
        }
        capturePushNotificationOpenedFromLaunchIntent()
    }

    /**
     * The last tray tap seen by [newIntentListener], kept so setup can replay it. A tap that lands
     * before `Posthog().setup()` is dropped by `PostHogAndroid` (the SDK isn't set up yet) and does
     * not stay on `Activity.getIntent()` — Android only updates that if someone calls `setIntent`,
     * which is `firebase_messaging`'s doing, not the framework's. Without this the event survives
     * only by that accident, and any other FCM layer loses it.
     */
    @VisibleForTesting
    internal var pendingPushIntent: Intent? = null

    // Indirection so tests can observe the call: the SDK entry point lives on a companion object,
    // which Mockito cannot stand in for.
    @VisibleForTesting
    internal var capturePushNotificationOpened: (Intent?) -> Unit = { PostHogAndroid.capturePushNotificationOpened(it) }

    /**
     * The SDK reads a notification tap from the launch Activity's intent when that Activity is
     * created, which is long before Dart reaches `Posthog().setup()` — by then `onCreate`, `onStart`
     * and `onResume` have all run. The intent is still on the Activity, so hand it over once both the
     * SDK and the Activity exist.
     *
     * Called from both ends because neither alone covers both configurations: `onAttachedToEngine`
     * (which runs `initPlugin`) always precedes `onAttachedToActivity`, so the AUTO_INIT path has no
     * Activity yet, while on the Dart path the Activity is attached long before setup runs. Whichever
     * precondition is satisfied last does the work; `PostHogAndroid` dedupes by message id, so a
     * double call cannot double-count.
     *
     * A tap remembered by [newIntentListener] wins over the Activity's intent: it is the tap the user
     * actually made, while `getIntent()` may still hold the stale launch intent.
     */
    @VisibleForTesting
    internal fun capturePushNotificationOpenedFromLaunchIntent() {
        val intent = pendingPushIntent ?: activity?.intent
        pendingPushIntent = null
        capturePushNotificationOpened(intent)
    }

    /**
     * A tap that arrives while the process is alive is delivered to `Activity.onNewIntent`, which
     * `ActivityLifecycleCallbacks` does not expose — so the native SDK cannot see it and this plugin
     * is the only layer that can. Returning false leaves the intent for other listeners.
     */
    private val newIntentListener =
        PluginRegistry.NewIntentListener { intent ->
            rememberPushIntent(intent)
            capturePushNotificationOpened(intent)
            false
        }

    /**
     * Only a tray tap is worth remembering: anything else kept here would shadow the
     * `activity?.intent` fallback at setup, on top of being a reference held for nothing.
     */
    private fun rememberPushIntent(intent: Intent?) {
        try {
            if (intent?.getStringExtra(GOOGLE_MESSAGE_ID) != null) {
                pendingPushIntent = intent
            }
        } catch (e: Throwable) {
            // Reading an extra unmarshals the whole Bundle, which throws
            // BadParcelableException for a class this app cannot load.
            Log.w("PostHog", "Failed to read push notification intent: $e")
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        application = binding.activity.application
        activityBinding = binding
        binding.addOnNewIntentListener(newIntentListener)
        capturePushNotificationOpenedFromLaunchIntent()
        // Only if the detector is already running; else the setup path registers
        // it. Keeps a default-off feature from installing app-wide callbacks.
        if (occlusionDetectorRunning) {
            registerLifecycleTracking()
        }
    }

    override fun onDetachedFromActivityForConfigChanges() {
        unregisterLifecycleTracking()
        removeNewIntentListener()
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        application = binding.activity.application
        activityBinding = binding
        binding.addOnNewIntentListener(newIntentListener)
        if (occlusionDetectorRunning) {
            registerLifecycleTracking()
        }
    }

    override fun onDetachedFromActivity() {
        unregisterLifecycleTracking()
        removeNewIntentListener()
        activity = null
    }

    private fun removeNewIntentListener() {
        activityBinding?.removeOnNewIntentListener(newIntentListener)
        activityBinding = null
        // The tap belonged to the Activity going away; replaying it into the next one would
        // attribute it to a launch the user never made. A configuration change between the tap and
        // setup() therefore loses the event — a miss beats a wrong attribution.
        pendingPushIntent = null
    }

    // Idempotent: registering the same callbacks twice makes them fire twice.
    private fun registerLifecycleTracking() {
        val app = application ?: return
        if (lifecycleCallbacksRegistered) {
            return
        }
        isHostActivityStopped = false
        otherResumedCount = 0
        app.registerActivityLifecycleCallbacks(activityLifecycleCallbacks)
        lifecycleCallbacksRegistered = true
    }

    private fun unregisterLifecycleTracking() {
        if (!lifecycleCallbacksRegistered) {
            return
        }
        application?.unregisterActivityLifecycleCallbacks(activityLifecycleCallbacks)
        lifecycleCallbacksRegistered = false
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        @Suppress("DEPRECATION")
        val engine = binding.flutterEngine
        engine.removeEngineLifecycleListener(engineLifecycleListener)
        stopOcclusionDetector()
        featureFlagsSubscription?.unsubscribe()
        featureFlagsSubscription = null
        flutterSurveysDelegate?.detachFromEngine()
        channel.setMethodCallHandler(null)
        pushChannelCandidates.remove(channel)
        if (activeChannel === channel) {
            // Promote the most recent surviving provider-enabled engine (null when none).
            activeChannel = pushChannelCandidates.lastOrNull()
        }
        bitmapExportExecutor.shutdown()
        snapshotSendExecutor.shutdown()
    }

    private var cachedReplayIntegration: PostHogReplayIntegration? = null

    @VisibleForTesting
    internal fun replayIntegration(): PostHogReplayIntegration? {
        cachedReplayIntegration?.let { return it }
        return postHogConfig
            ?.integrations
            ?.filterIsInstance<PostHogReplayIntegration>()
            ?.firstOrNull()
            .also { cachedReplayIntegration = it }
    }

    // Occlusion episode protocol: a main-thread ticker — independent of Flutter's
    // frame lifecycle, which can pause under a native cover — pushes occlusion
    // transitions to Dart and drives bridge captures. State below is @Volatile
    // for the capture executor.
    @Volatile
    internal var isOccluded = false

    @Volatile
    internal var bridgeEnabled = false

    // Whether the episode has delivered its first bridged frame.
    private var bridgeEpisodeStarted = false

    // End-transition debounce: ticks reading not-occluded while an episode is active.
    private var notOccludedTicks = 0

    // Whether the episode is being held open across a run of inactive reads.
    private var heldWhileInactive = false

    // Monotonic episode id, stamped into every push so Dart drops stale-episode
    // async work. Volatile: re-read on the capture executor.
    @Volatile
    internal var occlusionEpisode = 0

    // Failed captures before the episode's first delivered frame; at the limit it
    // falls back (bridgeFailed). In-flight captures don't count; after first
    // delivery, failures never demote.
    private var bridgeFailureStrikes = 0

    // Set while a capture is scheduled but its result hasn't posted back — stops
    // stacking captures and mistaking in-flight for a delivery gap.
    private var bridgeCaptureInFlight = false

    private var occlusionDetectorRunning = false

    private var lifecycleCallbacksRegistered = false

    // One guarded tick. The running check no-ops a stale runnable (ticker or nudge)
    // that removeCallbacks missed post-teardown; the catch stops a throw (channel
    // invoke / peekDecorView on a dead window) from crashing the app.
    private fun runTickSafely() {
        if (!occlusionDetectorRunning) {
            return
        }
        try {
            occlusionTick()
        } catch (e: Throwable) {
            Log.w("PostHog", "Occlusion tick failed: $e")
        }
    }

    private val occlusionTicker =
        object : Runnable {
            override fun run() {
                runTickSafely()
                // Reschedule while running, even after a caught throw, so a
                // transient failure never kills the detector.
                if (occlusionDetectorRunning) {
                    mainHandler.postDelayed(this, OCCLUSION_TICK_MS)
                }
            }
        }

    // A named instance (not an anonymous lambda) so stopOcclusionDetector can
    // actually cancel a pending nudge.
    private val nudgeRunnable = Runnable { runTickSafely() }

    private fun startOcclusionDetector() {
        if (occlusionDetectorRunning) {
            return
        }
        occlusionDetectorRunning = true
        // Callbacks feed the detector and only run while it does — registered
        // here, not on attach, so a disabled bridge installs nothing.
        registerLifecycleTracking()
        mainHandler.postDelayed(occlusionTicker, OCCLUSION_TICK_MS)
    }

    // Runs a tick immediately on a lifecycle transition instead of waiting for
    // the next poll, so a native screen appears in replay within a frame or two.
    // Never reschedules the ticker.
    private fun nudgeOcclusionDetector() {
        if (!occlusionDetectorRunning) {
            return
        }
        // Coalesce a burst of lifecycle callbacks into one immediate tick.
        mainHandler.removeCallbacks(nudgeRunnable)
        mainHandler.post(nudgeRunnable)
    }

    private fun stopOcclusionDetector() {
        occlusionDetectorRunning = false
        heldWhileInactive = false
        notOccludedTicks = 0
        mainHandler.removeCallbacks(occlusionTicker)
        mainHandler.removeCallbacks(nudgeRunnable)
        unregisterLifecycleTracking()
    }

    // For a setup() re-run that drops the feature: unlike a bare stop, ends any
    // active episode, otherwise Dart never learns and keeps its capture
    // suppressed.
    private fun disableOcclusionDetector() {
        stopOcclusionDetector()
        if (isOccluded || bridgeEnabled) {
            isOccluded = false
            bridgeEnabled = false
            bridgeEpisodeStarted = false
            bridgeFailureStrikes = 0
            bridgeCaptureInFlight = false
            pushOcclusionEvent(occluded = false)
        }
    }

    private fun pushOcclusionEvent(
        occluded: Boolean,
        bridgeFailed: Boolean = false,
    ) {
        channel.invokeMethod(
            "onNativeOcclusionChanged",
            mapOf(
                "occluded" to occluded,
                "episode" to occlusionEpisode,
                "bridgeFailed" to bridgeFailed,
            ),
        )
    }

    // Null activity (config-change detach) fails open — the captured Flutter tree
    // has no native pixels. Known limitation: a host recreation mid-episode never
    // re-fires onActivityResumed, ending the episode early.
    private fun isFlutterOccluded(): Boolean = activity != null && isHostActivityStopped && otherResumedCount > 0

    @OptIn(PostHogInternalReplayApi::class)
    private fun occlusionTick() {
        if (!isSessionReplayActive()) {
            if (isOccluded || bridgeEnabled) {
                // Replay reads inactive across a session boundary — reset(), or a
                // close()/setup() pair — until its flags reload lands, and that is
                // not the episode ending. Ending here would lift Dart's capture
                // suppression under a live native cover. Unbounded on purpose:
                // nothing is captured while replay is off, so the hold costs no
                // frames, and the cover going away ends the episode either way.
                if (isFlutterOccluded()) {
                    heldWhileInactive = true
                    // A blip seen before the hold is deliberately not carried
                    // across it, so it cannot signal a cover swap later.
                    notOccludedTicks = 0
                    return
                } else if (notOccludedTicks < END_DEBOUNCE_TICKS) {
                    // The same end-debounce the active path applies, because a
                    // native→native handoff's first not-occluded read can land on
                    // either side of the boundary.
                    notOccludedTicks++
                    return
                }
                isOccluded = false
                bridgeEnabled = false
                bridgeEpisodeStarted = false
                bridgeFailureStrikes = 0
                bridgeCaptureInFlight = false
                // Dart must learn the episode ended, otherwise the next
                // occluded=true push looks like unchanged state.
                pushOcclusionEvent(occluded = false)
            }
            heldWhileInactive = false
            return
        }
        val resumedFromHold = heldWhileInactive
        heldWhileInactive = false
        val occludedNow = isFlutterOccluded()
        // Debounce END only: a native→native handoff (A pauses before B resumes)
        // briefly reads not-occluded; ending the episode there would flash a
        // stale Flutter frame into the native flow.
        if (!occludedNow && isOccluded && notOccludedTicks < END_DEBOUNCE_TICKS) {
            notOccludedTicks++
            return
        }
        // Occluded again after a blip = the cover was swapped. The old cover's
        // bridge grant must not carry over; re-handshake under a new episode
        // id. No end event, so Dart's suppression never lapses.
        //
        // A hold that ends with the cover still up and no bridge re-handshakes
        // for the same reason: the enable was refused while replay was off (it
        // requires an active recording), so without this Dart keeps showing a
        // placeholder it emitted for an episode the SDK has since stopped
        // recording, and nothing replaces it until the cover goes away.
        val resumedUnbridged = resumedFromHold && !bridgeEnabled
        val coverSwapped =
            occludedNow && isOccluded && (notOccludedTicks > 0 || resumedUnbridged)
        notOccludedTicks = 0
        if (occludedNow != isOccluded) {
            val previousOccluded = isOccluded
            val previousEpisode = occlusionEpisode
            isOccluded = occludedNow
            if (occludedNow) {
                occlusionEpisode++
            } else {
                bridgeEnabled = false
            }
            bridgeEpisodeStarted = false
            bridgeFailureStrikes = 0
            bridgeCaptureInFlight = false
            try {
                pushOcclusionEvent(occluded = occludedNow)
            } catch (e: Throwable) {
                // The transition never reached Dart. Roll the episode state
                // back so the next tick re-detects and re-pushes it, instead
                // of advancing to an episode Dart never heard begin — whose
                // bridge frames it would then silently drop as stale.
                isOccluded = previousOccluded
                occlusionEpisode = previousEpisode
                throw e
            }
        } else if (coverSwapped) {
            val previousEpisode = occlusionEpisode
            occlusionEpisode++
            bridgeEnabled = false
            bridgeEpisodeStarted = false
            bridgeFailureStrikes = 0
            bridgeCaptureInFlight = false
            try {
                pushOcclusionEvent(occluded = true)
            } catch (e: Throwable) {
                // The re-handshake never reached Dart; the bridge stays
                // disarmed (failing toward not capturing), but roll the episode
                // back so in-flight results still match their episode.
                occlusionEpisode = previousEpisode
                throw e
            }
        }
        if (occludedNow && bridgeEnabled && !bridgeCaptureInFlight) {
            // excludeView and validity are resolved at call time (surviving host
            // recreation); the first capture resets the decor view's snapshot
            // state so a reused activity opens with a full snapshot.
            val isFirst = !bridgeEpisodeStarted
            val episode = occlusionEpisode
            bridgeCaptureInFlight = true

            // Applies a capture outcome on the main thread (the capture callback
            // fires off it), ignoring a result that lands after the episode
            // moved on. Posted so it never runs re-entrantly within this tick.
            fun postResult(delivered: Boolean) {
                mainHandler.post {
                    // Engine detach can land between capture and result; the
                    // channel is dead then and a strike-limit push would throw
                    // uncaught on the main looper.
                    if (!occlusionDetectorRunning || occlusionEpisode != episode) {
                        return@post
                    }
                    bridgeCaptureInFlight = false
                    try {
                        onBridgeCaptureResult(delivered)
                    } catch (e: Throwable) {
                        Log.w("PostHog", "Occlusion bridge result failed: $e")
                    }
                }
            }
            val scheduled =
                try {
                    replayIntegration()?.captureSessionReplaySnapshot(
                        activity?.window?.peekDecorView(),
                        isFirst,
                        { isOccluded && bridgeEnabled && occlusionEpisode == episode },
                    ) { delivered -> postResult(delivered) } ?: false
                } catch (e: Throwable) {
                    // peekDecorView / captureSessionReplaySnapshot can throw on
                    // a torn-down window. Treat as not-scheduled so postResult
                    // below clears the in-flight latch; leaving it set would
                    // block every later capture for the rest of the episode.
                    Log.w("PostHog", "Occlusion bridge capture failed to schedule: $e")
                    false
                }
            // Nothing was queued, so the capture callback will never fire —
            // record the delivery gap.
            if (!scheduled) {
                postResult(false)
            }
        }
    }

    // Demotion is gated on the episode never having delivered: captures fail
    // transiently during interaction (the SDK rejects redraw-racing captures to
    // keep masks aligned), so demoting a working episode would swap real frames
    // for the fallback. After the first delivered frame, failures just hold the
    // last good frame.
    private fun onBridgeCaptureResult(delivered: Boolean) {
        if (!isOccluded || !bridgeEnabled) {
            return
        }
        if (delivered) {
            bridgeEpisodeStarted = true
            bridgeFailureStrikes = 0
        } else if (!bridgeEpisodeStarted) {
            bridgeFailureStrikes++
            if (bridgeFailureStrikes >= BRIDGE_FAILURE_STRIKE_LIMIT) {
                bridgeEnabled = false
                pushOcclusionEvent(occluded = true, bridgeFailed = true)
            }
        }
    }

    private fun handleSendFullSnapshot(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val imageBytes = call.argument<ByteArray>("imageBytes")
            val id = call.argument<Int>("id") ?: 1
            val x = call.argument<Int>("x") ?: 0
            val y = call.argument<Int>("y") ?: 0
            val width = call.argument<Int>("width")
            val height = call.argument<Int>("height")
            if (imageBytes != null) {
                val timestampMs = replayTimeMillis()
                val replayConfig = postHogConfig?.sessionReplayConfig
                val quality = replayConfig?.screenshotCompressionQuality ?: DEFAULT_SCREENSHOT_COMPRESSION_QUALITY
                val masked = isFrameMasked(call.argument<Boolean>("secureAtCapture") == true)
                submitSnapshotWork(result) {
                    snapshotSender.sendFullSnapshot(imageBytes, id, x, y, timestampMs, width, height, quality, masked)
                }
            } else {
                result.error("INVALID_ARGUMENT", "Image bytes are null", null)
            }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun handleCaptureNativeScreenshots(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val currentActivity =
                activity ?: run {
                    result.success(emptyList<ByteArray?>())
                    return
                }

            @Suppress("UNCHECKED_CAST")
            val views = call.argument<List<Map<String, Int>>>("views") ?: emptyList()
            if (views.isEmpty()) {
                result.success(emptyList<ByteArray?>())
                return
            }
            val results = ArrayList<ByteArray?>(views.size)

            fun captureNext(index: Int) {
                if (index >= views.size) {
                    result.success(results)
                    return
                }
                val v = views[index]
                val x = v["x"] ?: 0
                val y = v["y"] ?: 0
                val w = v["width"] ?: 0
                val h = v["height"] ?: 0
                if (w <= 0 || h <= 0) {
                    results.add(null)
                    captureNext(index + 1)
                    return
                }
                captureOneNative(currentActivity, x, y, w, h) { bytes ->
                    results.add(bytes)
                    captureNext(index + 1)
                }
            }
            captureNext(0)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun captureOneNative(
        activity: Activity,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        onResult: (ByteArray?) -> Unit,
    ) {
        val contentView =
            activity.findViewById<View>(android.R.id.content) ?: run {
                onResult(null)
                return
            }

        val contentWidthPx = contentView.width
        val contentHeightPx = contentView.height
        if (contentWidthPx <= 0 || contentHeightPx <= 0) {
            onResult(null)
            return
        }

        val density = activity.resources.displayMetrics.density
        val cropLeft = (x * density).roundToInt().coerceIn(0, contentWidthPx - 1)
        val cropTop = (y * density).roundToInt().coerceIn(0, contentHeightPx - 1)
        val cropRight = ((x + width) * density).roundToInt().coerceIn(cropLeft + 1, contentWidthPx)
        val cropBottom = ((y + height) * density).roundToInt().coerceIn(cropTop + 1, contentHeightPx)

        val logicalWidth = width.coerceAtLeast(1)
        val logicalHeight = height.coerceAtLeast(1)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val locationInWindow = IntArray(2)
            contentView.getLocationInWindow(locationInWindow)

            val bitmap = Bitmap.createBitmap(logicalWidth, logicalHeight, Bitmap.Config.ARGB_8888)

            // Flutter renders on FlutterSurfaceView — a SurfaceView that lives OUTSIDE the
            // window surface in its own hardware-composited layer. Capturing activity.window
            // gives only the (empty) window background. We must capture FlutterSurfaceView
            // directly, then composite any platform-view SurfaceViews (e.g. google_maps_flutter)
            // on top.
            val allSurfaceViews = collectAllSurfaceViews(contentView)

            val flutterSv = allSurfaceViews.firstOrNull { it.javaClass.name.startsWith(FLUTTER_VIEW_CLASS_PREFIX) }
            val platformViewSvs = allSurfaceViews.filter { !it.javaClass.name.startsWith(FLUTTER_VIEW_CLASS_PREFIX) }

            if (flutterSv == null) {
                val srcRect =
                    Rect(
                        locationInWindow[0] + cropLeft,
                        locationInWindow[1] + cropTop,
                        locationInWindow[0] + cropRight,
                        locationInWindow[1] + cropBottom,
                    )
                // PixelCopy throws, instead of reporting a failed copy, when the window or
                // SurfaceView has no valid surface, e.g. once the app has gone to the
                // background mid-capture. Every view after the first is captured from the
                // previous one's callback, where nothing else catches it and the app crashes.
                try {
                    PixelCopy.request(
                        activity.window,
                        srcRect,
                        bitmap,
                        { copyResult ->
                            if (copyResult != PixelCopy.SUCCESS) {
                                bitmap.recycle()
                                captureNativeScreenshotFallback(
                                    contentView,
                                    cropLeft,
                                    cropTop,
                                    cropRight,
                                    cropBottom,
                                    logicalWidth,
                                    logicalHeight,
                                    onResult,
                                )
                                return@request
                            }
                            exportBitmapAsync(bitmap, onResult)
                        },
                        mainHandler,
                    )
                } catch (e: Throwable) {
                    bitmap.recycle()
                    onResult(null)
                }
                return
            }

            if (flutterSv.width <= 0 || flutterSv.height <= 0) {
                bitmap.recycle()
                onResult(null)
                return
            }
            val fsvLocation = IntArray(2)
            flutterSv.getLocationInWindow(fsvLocation)
            val fsvSrcLeft = (locationInWindow[0] + cropLeft - fsvLocation[0]).coerceIn(0, flutterSv.width - 1)
            val fsvSrcTop = (locationInWindow[1] + cropTop - fsvLocation[1]).coerceIn(0, flutterSv.height - 1)
            val fsvSrcRight = (locationInWindow[0] + cropRight - fsvLocation[0]).coerceIn(fsvSrcLeft + 1, flutterSv.width)
            val fsvSrcBottom = (locationInWindow[1] + cropBottom - fsvLocation[1]).coerceIn(fsvSrcTop + 1, flutterSv.height)
            val fsvSrcRect = Rect(fsvSrcLeft, fsvSrcTop, fsvSrcRight, fsvSrcBottom)

            // See the PixelCopy.request above for why this is guarded.
            try {
                PixelCopy.request(
                    flutterSv,
                    fsvSrcRect,
                    bitmap,
                    { copyResult ->
                        if (copyResult != PixelCopy.SUCCESS) {
                            bitmap.recycle()
                            captureNativeScreenshotFallback(
                                contentView,
                                cropLeft,
                                cropTop,
                                cropRight,
                                cropBottom,
                                logicalWidth,
                                logicalHeight,
                                onResult,
                            )
                            return@request
                        }

                        if (platformViewSvs.isEmpty()) {
                            exportBitmapAsync(bitmap, onResult)
                        } else {
                            compositeSurfaceViewsOnto(
                                svList = platformViewSvs,
                                destBitmap = bitmap,
                                contentViewLocation = locationInWindow,
                                cropLeft = cropLeft,
                                cropTop = cropTop,
                                density = density,
                                index = 0,
                            ) {
                                exportBitmapAsync(bitmap, onResult)
                            }
                        }
                    },
                    mainHandler,
                )
            } catch (e: Throwable) {
                bitmap.recycle()
                onResult(null)
            }
            return
        }

        captureNativeScreenshotFallback(
            contentView = contentView,
            cropLeft = cropLeft,
            cropTop = cropTop,
            cropRight = cropRight,
            cropBottom = cropBottom,
            logicalWidth = logicalWidth,
            logicalHeight = logicalHeight,
            onResult = onResult,
        )
    }

    private fun collectAllSurfaceViews(view: View): List<SurfaceView> {
        val result = mutableListOf<SurfaceView>()
        if (view is SurfaceView) {
            result.add(view)
        }
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                result.addAll(collectAllSurfaceViews(view.getChildAt(i)))
            }
        }
        return result
    }

    @Suppress("SameParameterValue")
    @RequiresApi(Build.VERSION_CODES.O)
    private fun compositeSurfaceViewsOnto(
        svList: List<SurfaceView>,
        destBitmap: Bitmap,
        contentViewLocation: IntArray,
        cropLeft: Int,
        cropTop: Int,
        density: Float,
        index: Int,
        onComplete: () -> Unit,
    ) {
        if (index >= svList.size) {
            onComplete()
            return
        }
        val sv = svList[index]
        val advance = {
            compositeSurfaceViewsOnto(svList, destBitmap, contentViewLocation, cropLeft, cropTop, density, index + 1, onComplete)
        }

        if (!sv.isAttachedToWindow || sv.width <= 0 || sv.height <= 0) {
            advance()
            return
        }

        val svLocation = IntArray(2)
        sv.getLocationInWindow(svLocation)

        val destX = ((svLocation[0] - contentViewLocation[0] - cropLeft) / density).roundToInt()
        val destY = ((svLocation[1] - contentViewLocation[1] - cropTop) / density).roundToInt()
        val svLogW = (sv.width / density).roundToInt().coerceAtLeast(1)
        val svLogH = (sv.height / density).roundToInt().coerceAtLeast(1)

        // Skip a SurfaceView extending well beyond the captured region: it's a
        // different platform view (e.g. a masked map) that merely overlaps, so
        // compositing it would leak masked content. Slack absorbs rounding.
        val tolerance = 8
        if (destX < -tolerance ||
            destY < -tolerance ||
            destX + svLogW > destBitmap.width + tolerance ||
            destY + svLogH > destBitmap.height + tolerance
        ) {
            advance()
            return
        }

        val svBitmap = Bitmap.createBitmap(svLogW, svLogH, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(
                sv,
                null,
                svBitmap,
                { svCopyResult ->
                    if (svCopyResult == PixelCopy.SUCCESS) {
                        val canvas = android.graphics.Canvas(destBitmap)
                        val paint =
                            android.graphics.Paint().apply {
                                // SRC replaces the destination, including any background fill in the
                                // "hole" left by the SurfaceView in the window surface.
                                xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC)
                            }
                        canvas.drawBitmap(svBitmap, destX.toFloat(), destY.toFloat(), paint)
                    }
                    svBitmap.recycle()
                    advance()
                },
                mainHandler,
            )
        } catch (e: Throwable) {
            svBitmap.recycle()
            advance()
        }
    }

    private fun captureNativeScreenshotFallback(
        contentView: View,
        cropLeft: Int,
        cropTop: Int,
        cropRight: Int,
        cropBottom: Int,
        logicalWidth: Int,
        logicalHeight: Int,
        onResult: (ByteArray?) -> Unit,
    ) {
        val contentBitmap =
            Bitmap.createBitmap(contentView.width, contentView.height, Bitmap.Config.ARGB_8888)
        // Software Canvas cannot read GPU-composited surfaces like SurfaceView or TextureView,
        // so those platform views may still appear blank when we hit this fallback path.
        contentView.draw(android.graphics.Canvas(contentBitmap))

        val croppedBitmap =
            Bitmap.createBitmap(
                contentBitmap,
                cropLeft,
                cropTop,
                cropRight - cropLeft,
                cropBottom - cropTop,
            )
        contentBitmap.recycle()

        val outputBitmap =
            if (croppedBitmap.width == logicalWidth && croppedBitmap.height == logicalHeight) {
                croppedBitmap
            } else {
                Bitmap.createScaledBitmap(croppedBitmap, logicalWidth, logicalHeight, true).also {
                    croppedBitmap.recycle()
                }
            }

        exportBitmapAsync(outputBitmap, onResult)
    }

    private fun bitmapToRawRgba(bitmap: Bitmap): ByteArray {
        val pixels = IntArray(bitmap.width * bitmap.height)
        bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
        bitmap.recycle()
        val bytes = ByteArray(pixels.size * 4)
        for (i in pixels.indices) {
            val pixel = pixels[i]
            bytes[i * 4] = ((pixel shr 16) and 0xFF).toByte() // R
            bytes[i * 4 + 1] = ((pixel shr 8) and 0xFF).toByte() // G
            bytes[i * 4 + 2] = (pixel and 0xFF).toByte() // B
            bytes[i * 4 + 3] = ((pixel shr 24) and 0xFF).toByte() // A
        }
        return bytes
    }

    private fun exportBitmapAsync(
        bitmap: Bitmap,
        onResult: (ByteArray?) -> Unit,
    ) {
        // A PixelCopy callback can fire after onDetachedFromEngine shut the
        // executor down. Guard the submission so it neither crashes the main
        // thread (RejectedExecutionException) nor leaks the bitmap.
        try {
            bitmapExportExecutor.execute {
                try {
                    val rgbaBytes = bitmapToRawRgba(bitmap)
                    mainHandler.post { onResult(rgbaBytes) }
                } catch (e: Throwable) {
                    if (!bitmap.isRecycled) bitmap.recycle()
                    mainHandler.post { onResult(null) }
                }
            }
        } catch (e: RejectedExecutionException) {
            if (!bitmap.isRecycled) bitmap.recycle()
            mainHandler.post { onResult(null) }
        }
    }

    private fun getFeatureFlag(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val featureFlagKey: String = call.argument("key")!!
            val flag = PostHog.getFeatureFlag(featureFlagKey, sendFeatureFlagEvent = call.argument("sendEvent"))
            result.success(flag)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun getFeatureFlagResult(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val featureFlagKey = call.argument<String>("key")
            if (featureFlagKey.isNullOrEmpty()) {
                result.error("PosthogFlutterException", "Missing argument: key", null)
                return
            }
            val sendEvent: Boolean? = call.argument("sendEvent")
            val flagResult = PostHog.getFeatureFlagResult(featureFlagKey, sendEvent)

            if (flagResult != null) {
                result.success(
                    mapOf(
                        "key" to flagResult.key,
                        "enabled" to flagResult.enabled,
                        "variant" to flagResult.variant,
                        "payload" to flagResult.payload,
                    ),
                )
            } else {
                result.success(null)
            }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun getAllFeatureFlags(result: Result) {
        try {
            val flagResults =
                PostHog.getAllFeatureFlags()?.map {
                    mapOf(
                        "key" to it.key,
                        "enabled" to it.enabled,
                        "variant" to it.variant,
                        "payload" to it.payload,
                    )
                }
            result.success(flagResults)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun identify(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val userId: String = call.argument("userId")!!
            val userProperties: Map<String, Any>? = call.argument("userProperties")
            val userPropertiesSetOnce: Map<String, Any>? = call.argument("userPropertiesSetOnce")
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.identify(userId, userProperties, userPropertiesSetOnce, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun setPersonProperties(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val userPropertiesToSet: Map<String, Any>? = call.argument("userPropertiesToSet")
            val userPropertiesToSetOnce: Map<String, Any>? = call.argument("userPropertiesToSetOnce")
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.setPersonProperties(userPropertiesToSet, userPropertiesToSetOnce, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun capture(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val eventName: String = call.argument("eventName")!!
            val properties: Map<String, Any>? = call.argument("properties")
            val userProperties: Map<String, Any>? = call.argument("userProperties")
            val userPropertiesSetOnce: Map<String, Any>? = call.argument("userPropertiesSetOnce")
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.capture(
                eventName,
                properties = properties,
                userProperties = userProperties,
                userPropertiesSetOnce = userPropertiesSetOnce,
                options = options,
            )
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun captureAi(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val eventName: String = call.argument("eventName")!!
            val properties: Map<String, Any>? = call.argument("properties")
            val userProperties: Map<String, Any>? = call.argument("userProperties")
            val userPropertiesSetOnce: Map<String, Any>? = call.argument("userPropertiesSetOnce")
            val options: Map<String, Any?>? = call.argument("options")
            val uuid =
                PostHog.captureAi(
                    eventName,
                    properties = properties,
                    userProperties = userProperties,
                    userPropertiesSetOnce = userPropertiesSetOnce,
                    options = options,
                )
            result.success(uuid?.toString())
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun screen(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val screenName: String = call.argument("screenName")!!
            val properties: Map<String, Any>? = call.argument("properties")
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.screen(screenName, properties, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    /**
     * Builds the event a capture, screen or captureException call would send, for the
     * Dart beforeSend callbacks, and returns it to Dart. Returns null when the SDK skips it.
     */
    private fun buildEvent(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val timestampMs: Long? = call.argument<Number>("timestamp")?.toLong()
            val built =
                PostHog.buildEventForWrapper(
                    call.argument("eventName")!!,
                    properties = call.argument("properties"),
                    userProperties = call.argument("userProperties"),
                    userPropertiesSetOnce = call.argument("userPropertiesSetOnce"),
                    options = call.argument("options"),
                    ai = call.argument("ai") ?: false,
                    timestamp = timestampMs?.let { Date(it) },
                )
            val uuid = built?.uuid?.toString()
            if (built == null || uuid == null) {
                result.success(null)
                return
            }
            val now = SystemClock.elapsedRealtime()
            builtEvents.values.removeAll { (_, builtAt) -> now - builtAt >= BUILT_EVENT_TIMEOUT_MS }
            builtEvents[uuid] = built to now
            result.success(
                mapOf(
                    "event" to built.event,
                    "uuid" to uuid,
                    "distinctId" to built.distinctId,
                    "timestamp" to built.timestamp.time,
                    "properties" to built.properties?.let(::toChannelValue),
                    "options" to built.options?.let(::toChannelValue),
                ),
            )
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    /**
     * Sends an event from [buildEvent] as the Dart beforeSend callbacks left it.
     * Returns its uuid once queued, or null.
     */
    private fun sendBuiltEvent(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val uuid: String = call.argument("uuid")!!
            val built = builtEvents.remove(uuid)?.first
            if (built == null) {
                result.success(null)
                return
            }
            val properties: Map<String, Any>? = call.argument("properties")
            val options: Map<String, Any?>? = call.argument("options")
            val timestampMs: Long? = call.argument<Number>("timestamp")?.toLong()
            val event =
                built
                    .copy(
                        event = call.argument("event")!!,
                        distinctId = call.argument<String>("distinctId")?.takeIf { it.isNotBlank() } ?: built.distinctId,
                        properties = properties?.toMutableMap() ?: mutableMapOf(),
                        timestamp = timestampMs?.let { Date(it) } ?: built.timestamp,
                    ).also { it.options = options?.toMutableMap() ?: mutableMapOf() }
            val sent = PostHog.sendBuiltEventForWrapper(event, ai = call.argument("ai") ?: false)
            result.success(sent?.toString())
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    /** Drops an event from [buildEvent] that a Dart beforeSend callback dropped. */
    private fun discardBuiltEvent(
        call: MethodCall,
        result: Result,
    ) {
        call.argument<String>("uuid")?.let { builtEvents.remove(it) }
        result.success(null)
    }

    private fun captureLog(
        call: MethodCall,
        result: Result,
    ) {
        val body: String? = call.argument("body")
        if (body == null) {
            result.error("PosthogFlutterException", "Missing argument: body", null)
            return
        }
        try {
            val level: String = call.argument("level") ?: "info"
            val attributes: Map<String, Any>? = call.argument("attributes")
            val traceId: String? = call.argument("traceId")
            val spanId: String? = call.argument("spanId")
            // traceFlags 0 is meaningful (W3C sampled-false); null omits it.
            val traceFlags: Int? = call.argument("traceFlags")
            // Unknown levels fall back to INFO.
            val severity = PostHogLogSeverity.from(level) ?: PostHogLogSeverity.INFO
            PostHog.captureLog(body, severity, attributes, traceId, spanId, traceFlags)
            result.success(null)
        } catch (e: Throwable) {
            // Unlike the other handlers, avoid returning e.localizedMessage: a
            // captureLog failure can carry the log body or attribute values, and
            // the message is forwarded back over the channel.
            result.error("PosthogFlutterException", "Failed to capture log", null)
        }
    }

    private fun alias(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val alias: String = call.argument("alias")!!
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.alias(alias, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun captureFeatureView(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val flag: String = call.argument("flag")!!
            PostHog.captureFeatureView(flag, call.argument("flagVariant"))
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun captureFeatureInteraction(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val flag: String = call.argument("flag")!!
            PostHog.captureFeatureInteraction(flag, call.argument("flagVariant"))
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun distinctId(result: Result) {
        try {
            val distinctId: String = PostHog.distinctId()
            result.success(distinctId)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun reset(result: Result) {
        try {
            PostHog.reset()
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun enable(result: Result) {
        try {
            PostHog.optIn()
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun debug(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val debug: Boolean = call.argument("debug")!!
            PostHog.debug(debug)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun disable(result: Result) {
        try {
            PostHog.optOut()
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun isOptOut(result: Result) {
        try {
            val isOptedOut = PostHog.isOptOut()
            result.success(isOptedOut)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun isFeatureEnabled(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val key: String = call.argument("key")!!
            val isEnabled = PostHog.isFeatureEnabled(key, sendFeatureFlagEvent = call.argument("sendEvent"))
            result.success(isEnabled)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun reloadFeatureFlags(result: Result) {
        try {
            // Resolve the Dart Future only once flags have actually finished
            // loading. The native callback fires on a background thread, so the
            // result must be posted back to the main thread for Flutter.
            PostHog.reloadFeatureFlags { loaded ->
                Handler(Looper.getMainLooper()).post {
                    result.success(loaded.toFlutterMap())
                }
            }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    // reloadFeatureFlags is handled on the Dart side (so the Future resolves only
    // after the awaited reload completes), so we always disable the native reload.
    private fun setPersonPropertiesForFlags(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val userProperties: Map<String, Any> = call.argument("userProperties")!!
            PostHog.setPersonPropertiesForFlags(userProperties, reloadFeatureFlags = false)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun resetPersonPropertiesForFlags(result: Result) {
        try {
            PostHog.resetPersonPropertiesForFlags(reloadFeatureFlags = false)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun setGroupPropertiesForFlags(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val groupType: String = call.argument("groupType")!!
            val groupProperties: Map<String, Any> = call.argument("groupProperties")!!
            PostHog.setGroupPropertiesForFlags(groupType, groupProperties, reloadFeatureFlags = false)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun resetGroupPropertiesForFlags(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val groupType: String? = call.argument("groupType")
            PostHog.resetGroupPropertiesForFlags(groupType, reloadFeatureFlags = false)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun group(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val groupType: String = call.argument("groupType")!!
            val groupKey: String = call.argument("groupKey")!!
            val groupProperties: Map<String, Any>? = call.argument("groupProperties")
            val options: Map<String, Any?>? = call.argument("options")
            PostHog.group(groupType, groupKey, groupProperties, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun register(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val key: String = call.argument("key")!!
            val value: Any = call.argument("value")!!
            PostHog.register(key, value)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun unregister(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val key: String = call.argument("key")!!
            PostHog.unregister(key)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun registerOptions(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val options: Map<String, Any> = call.argument("options")!!
            PostHog.registerOptionsForWrapper(options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun unregisterOptions(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val key: String = call.argument("key")!!
            PostHog.unregisterOptionsForWrapper(key)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun flush(result: Result) {
        try {
            PostHog.flush()
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun registerPushNotificationToken(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val deviceToken = call.argument<String>("deviceToken")
            if (deviceToken.isNullOrBlank()) {
                // A blank token is dropped silently by the native SDK, so surface
                // it here like the missing case instead of reporting false success.
                result.error("PosthogFlutterException", "Missing argument: deviceToken", null)
                return
            }
            val appId =
                call.argument<String>("appId")?.trim()?.takeIf { it.isNotEmpty() }
                    ?: firebaseProjectId()
            if (appId.isNullOrEmpty()) {
                // Reported as an error, not a silent success: iOS derives its own bundle id, so
                // the identical Dart call would succeed there and vanish here. Dart logs it in
                // debug and swallows it, keeping a Firebase-less app from crashing.
                val message =
                    "registerPushNotificationToken: no appId provided and no Firebase project id " +
                        "could be resolved, skipping. Pass appId explicitly if this app does not use Firebase."
                Log.w("PostHog", message)
                result.error("PosthogFlutterException", message, null)
                return
            }
            PostHog.registerPushNotificationToken(deviceToken, appId)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun setAppLanguage(
        call: MethodCall,
        result: Result,
    ) {
        try {
            PostHog.setAppLanguage(call.argument("language"))
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun unregisterPushNotificationToken(result: Result) {
        try {
            PostHog.unregisterPushNotificationToken()
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun capturePushNotificationOpened(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val title = call.argument<String>("title")
            val body = call.argument<String>("body")
            // subtitle is iOS-only; posthog-android's capturePushNotificationOpened
            // has no subtitle parameter, so Dart's value is dropped here.
            val payload = call.argument<Map<String, Any?>>("payload")
            val action = call.argument<String>("action")
            PostHog.capturePushNotificationOpened(title, body, payload, action)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    // Mirrors posthog-android's own PostHogPushSubscriptionIntegration: this plugin
    // has no Firebase dependency, so the project id is looked up reflectively and
    // any failure (class missing, Firebase not initialized, etc.) is swallowed.
    private fun firebaseProjectId(): String? =
        try {
            val firebaseAppClass = Class.forName("com.google.firebase.FirebaseApp")
            val firebaseApp = firebaseAppClass.getMethod("getInstance").invoke(null)
            val options = firebaseAppClass.getMethod("getOptions").invoke(firebaseApp)
            options?.javaClass?.getMethod("getProjectId")?.invoke(options) as? String
        } catch (e: Throwable) {
            null
        }

    private fun captureException(
        call: MethodCall,
        result: Result,
    ) {
        try {
            @Suppress("UNCHECKED_CAST")
            val arguments =
                call.arguments as? Map<String, Any> ?: run {
                    result.error("INVALID_ARGUMENTS", "Invalid arguments for captureException", null)
                    return
                }

            @Suppress("UNCHECKED_CAST")
            val properties = arguments["properties"] as? Map<String, Any>
            val timestampMs = arguments["timestamp"] as? Long

            @Suppress("UNCHECKED_CAST")
            val options = arguments["options"] as? Map<String, Any?>

            // Extract timestamp from Flutter
            val timestamp: Date? =
                timestampMs?.let {
                    // timestampMs already in UTC milliseconds epoch
                    Date(timestampMs)
                }

            PostHog.capture("\$exception", properties = properties, timestamp = timestamp, options = options)
            result.success(null)
        } catch (e: Throwable) {
            result.error("CAPTURE_EXCEPTION_ERROR", "Failed to capture exception: ${e.message}", null)
        }
    }

    private fun addExceptionStep(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val message: String =
                call.argument("message") ?: run {
                    result.error("PosthogFlutterException", "Missing argument: message", null)
                    return
                }
            val properties: Map<String, Any>? = call.argument("properties")
            PostHog.addExceptionStep(message, properties)
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun updateFlagsGeneration(call: MethodCall) {
        call.argument<Int>("flagsGeneration")?.let { flagsGeneration = it }
    }

    private fun close(result: Result) {
        try {
            builtEvents.clear()
            PostHog.close()
            flutterSurveysDelegate?.detachFromEngine()
            flutterSurveysDelegate = null
            result.success(null)
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun getSessionId(result: Result) {
        try {
            val sessionId = PostHog.getSessionId()
            result.success(sessionId?.toString())
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    // Call the `completion` closure if cast to map value with `key` and type `T` is successful.
    @Suppress("UNCHECKED_CAST")
    private fun <T> Map<String, Any>.getIfNotNull(
        key: String,
        callback: (T) -> Unit,
    ) {
        (get(key) as? T)?.let {
            callback(it)
        }
    }

    private fun openUrl(
        call: MethodCall,
        result: Result,
    ) {
        try {
            val raw = (call.arguments as? String)?.trim()
            if (raw.isNullOrEmpty()) {
                result.error("InvalidArguments", "URL is null or empty", null)
                return
            }

            var uri =
                try {
                    Uri.parse(raw)
                } catch (e: Throwable) {
                    result.error("InvalidArguments", "Malformed URL: $raw", null)
                    return
                }

            // If no scheme provided (e.g., "example.com"), default to https://
            if (uri.scheme.isNullOrEmpty()) {
                uri = Uri.parse("https://$raw")
            }

            val intent =
                Intent(Intent.ACTION_VIEW, uri).apply {
                    addCategory(Intent.CATEGORY_BROWSABLE)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }

            try {
                applicationContext.startActivity(intent)
                result.success(null)
            } catch (e: ActivityNotFoundException) {
                result.error("ActivityNotFound", "No application can handle ACTION_VIEW for the given URL", null)
            }
        } catch (e: Throwable) {
            result.error("PosthogFlutterException", e.localizedMessage, null)
        }
    }

    private fun PostHogFeatureFlagsLoaded.toFlutterMap(): Map<String, Any> = mapOf("variants" to variants, "errorsLoading" to errorsLoading)

    private fun invokeFlutterMethod(
        method: String,
        arguments: Any? = null,
    ) {
        runOnMainThread { channel.invokeMethod(method, arguments) }
    }

    // MARK: - Survey Action Handling

    private fun handleSurveyAction(
        call: MethodCall,
        result: Result,
    ) {
        @Suppress("UNCHECKED_CAST")
        val args = call.arguments as? Map<String, Any>
        val type = args?.get("type") as? String

        // Check for invalid arguments
        if (args == null || type == null) {
            result.error("InvalidArguments", "Invalid survey action arguments", null)
            return
        }

        if (flutterSurveysDelegate == null) {
            result.error("InvalidArguments", "Survey delegate not available", null)
            return
        }

        flutterSurveysDelegate?.handleSurveyAction(type, args, result)
    }

    companion object {
        private val nativeBeforeSend = mutableListOf<PostHogBeforeSend>()

        /**
         * Adds a native `beforeSend` hook that runs on every event the PostHog Android
         * SDK sends, including the ones Dart never sees.
         *
         * Dart `PostHogConfig.beforeSend` callbacks run only on events captured from
         * Dart. Events the native SDK captures itself, such as crashes, app lifecycle
         * events, `$feature_flag_called`, `$identify` and session replay, reach only
         * native hooks. Hooks run in the order they're added, after the Dart callbacks.
         * Return the event, changed or not, to send it, or `null` to drop it. No hooks
         * are added by default.
         *
         * Add hooks before the SDK is set up: before `Posthog().setup()` runs in Dart,
         * or in `Application.onCreate` when the SDK is set up from the manifest
         * (`com.posthog.posthog.AUTO_INIT`). Hooks added later apply from the next setup.
         *
         * ```kotlin
         * // MainApplication.onCreate
         * PosthogFlutterPlugin.addBeforeSend { event ->
         *     if (event.event == "Application Backgrounded") null else event
         * }
         * ```
         */
        @JvmStatic
        fun addBeforeSend(beforeSend: PostHogBeforeSend) {
            synchronized(nativeBeforeSend) { nativeBeforeSend.add(beforeSend) }
        }

        private fun nativeBeforeSendSnapshot(): List<PostHogBeforeSend> = synchronized(nativeBeforeSend) { nativeBeforeSend.toList() }

        @VisibleForTesting
        internal fun resetNativeBeforeSendForTesting() {
            synchronized(nativeBeforeSend) { nativeBeforeSend.clear() }
        }

        // Mint route for pushIdentityProvider, anchored to the engine whose setup()
        // installed the provider. A live owner is never displaced; provider-enabled
        // engines stay candidates so detach promotes the most recent survivor instead
        // of orphaning the route, and with none left it declines fast rather than
        // stalling the native 10s mint watchdog.
        //
        // Main-thread confined: Flutter dispatches channel/lifecycle callbacks there,
        // and the check-then-act on these fields relies on it.
        private val pushChannelCandidates = LinkedHashSet<MethodChannel>()

        @Volatile
        private var activeChannel: MethodChannel? = null

        // The route is process-wide; unit tests share the JVM, so each test
        // starts from the unowned state instead of inheriting the previous
        // test's anchor.
        @VisibleForTesting
        internal fun resetPushIdentityRouteForTesting() {
            pushChannelCandidates.clear()
            activeChannel = null
        }

        // On the companion so the closure can't capture a setup-time plugin. A null
        // token sends the request unauthenticated (rejected by identity-verification
        // projects) — log why, so it's distinct from a host deliberately returning null.
        private fun declinePushIdentity(
            completion: (String?) -> Unit,
            reason: String,
        ) {
            Log.w("PostHog", "Push subscription will be sent unauthenticated: $reason")
            completion(null)
        }

        private fun runOnMainThread(action: () -> Unit) {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                action()
            } else {
                Handler(Looper.getMainLooper()).post(action)
            }
        }
    }
}

/**
 * Copies [value] into the types the Flutter channel codec can send. Values the
 * codec can't send, such as a `Date` registered natively, are sent as strings.
 */
internal fun toChannelValue(value: Any?): Any? =
    when (value) {
        null, is String, is Boolean, is Int, is Long, is Double -> value
        is ByteArray, is IntArray, is LongArray, is FloatArray, is DoubleArray -> value
        is Number -> value.toDouble()
        is Map<*, *> -> value.entries.associate { (k, v) -> k.toString() to toChannelValue(v) }
        is Iterable<*> -> value.map(::toChannelValue)
        is Array<*> -> value.map(::toChannelValue)
        else -> value.toString()
    }

@Suppress("UNCHECKED_CAST")
internal fun bootstrapConfigFromMap(bootstrap: Map<String, Any>): PostHogBootstrapConfig =
    PostHogBootstrapConfig(
        distinctId = bootstrap["distinctId"] as? String,
        isIdentifiedId = bootstrap["isIdentifiedId"] as? Boolean ?: false,
        featureFlags = bootstrap["featureFlags"] as? Map<String, Any>,
        featureFlagPayloads = bootstrap["featureFlagPayloads"] as? Map<String, Any?>,
    )
