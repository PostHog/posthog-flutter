package com.posthog.flutter

import android.content.Context
import android.os.Bundle
import android.util.Log
import com.posthog.PersonProfiles
import com.posthog.PostHogBeforeSend
import com.posthog.PostHogCompression
import com.posthog.PostHogConfig
import com.posthog.android.PostHogAndroidConfig
import com.posthog.android.internal.getApplicationInfo
import com.posthog.android.replay.PostHogScreenshotColorMode

// Call the `completion` closure if cast to map value with `key` and type `T` is successful.
@Suppress("UNCHECKED_CAST")
internal fun <T> Map<String, Any>.getIfNotNull(
    key: String,
    callback: (T) -> Unit,
) {
    (get(key) as? T)?.let {
        callback(it)
    }
}

internal fun manifestSetupArgs(
    context: Context,
    logMissingToken: Boolean = true,
): Map<String, Any>? {
    val bundle = getApplicationInfo(context).metaData ?: Bundle()
    val autoInit = bundle.getBoolean("com.posthog.posthog.AUTO_INIT", true)

    if (!autoInit) {
        Log.i("PostHog", "com.posthog.posthog.AUTO_INIT is disabled!")
        return null
    }

    val projectToken = bundle.getString("com.posthog.posthog.PROJECT_TOKEN")?.trim()

    if (projectToken.isNullOrEmpty()) {
        if (logMissingToken) Log.e("PostHog", "com.posthog.posthog.PROJECT_TOKEN must be provided!")
        return null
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

    return mapOf(
        "projectToken" to projectToken,
        "host" to host,
        "captureApplicationLifecycleEvents" to captureApplicationLifecycleEvents,
        "debug" to debug,
        "capturePushNotificationSubscriptions" to capturePushNotificationSubscriptions,
        "capturePushNotificationOpened" to capturePushNotificationOpened,
    )
}

// Excludes the engine-bound parts (surveys delegate, push identity provider, occlusion detector).
internal fun buildPostHogConfig(posthogConfig: Map<String, Any>): PostHogAndroidConfig? {
    val projectToken = (posthogConfig["projectToken"] as String?)?.trim()
    if (projectToken.isNullOrEmpty()) {
        Log.e("PostHog", "projectToken must be provided!")
        return null
    }

    val host =
        (posthogConfig["host"] as String?)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: PostHogConfig.DEFAULT_HOST

    return PostHogAndroidConfig(projectToken, host).apply {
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
        }

        // Configure surveys
        posthogConfig.getIfNotNull<Boolean>("surveys") {
            surveys = it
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
        addBeforeSend(PostHogBeforeSend { event -> PosthogFlutterPlugin.runNativeBeforeSend(event) })

        posthogConfig.getIfNotNull<Boolean>("disableGeoIp") {
            disableGeoIp = it
        }
    }
}
