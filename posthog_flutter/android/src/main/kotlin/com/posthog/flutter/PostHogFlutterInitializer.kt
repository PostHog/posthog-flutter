package com.posthog.flutter

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.util.Log
import androidx.startup.Initializer
import com.posthog.PostHog
import com.posthog.android.PostHogAndroid
import com.posthog.android.internal.getApplicationInfo

/**
 * Sets up the native SDK from the manifest meta-data at process start, so events captured
 * natively before or without a Flutter engine (App Functions, background services) are sent.
 *
 * Runs only in the main process, and only when `com.posthog.posthog.AUTO_INIT` is on and
 * `com.posthog.posthog.PROJECT_TOKEN` is set. Setup runs right after `Application.onCreate` and
 * before any queued component (service, receiver, App Function) is created. The plugin's own setup
 * at engine attach then skips the native call and adopts this config.
 */
internal class PostHogFlutterInitializer : Initializer<Unit> {
    override fun create(context: Context) {
        val appContext = context.applicationContext ?: context
        if (!isMainProcess(appContext)) return
        // ActivityThread installs content providers and calls Application.onCreate in one
        // BIND_APPLICATION message, so the front of the queue is after Application.onCreate but
        // ahead of component messages already queued. Keep it posted, not synchronous: a setup
        // the app makes in Application.onCreate must win, and ProcessLifecycleInitializer must
        // have run first.
        Handler(Looper.getMainLooper()).postAtFrontOfQueue { setupFromManifest(appContext) }
    }

    override fun dependencies(): List<Class<out Initializer<*>>> = emptyList()

    internal companion object {
        fun setupFromManifest(context: Context) {
            try {
                // Already set up (by the app in Application.onCreate): a second PostHogAndroid.setup()
                // still reapplies its Android config, marking the app as backgrounded.
                if (PostHog.distinctId().isNotEmpty()) return
                val token = getApplicationInfo(context).metaData?.getString("com.posthog.posthog.PROJECT_TOKEN")
                if (token.isNullOrBlank()) return
                val args = manifestSetupArgs(context) ?: return
                val config = buildPostHogConfig(args) ?: return
                PostHogAndroid.setup(context, config)
            } catch (e: Throwable) {
                Log.e("PostHog", "Early setup failed: $e")
            }
        }

        fun isMainProcess(context: Context): Boolean {
            val mainProcess = context.applicationInfo?.processName ?: context.packageName
            return currentProcessName(context) == mainProcess
        }

        private fun currentProcessName(context: Context): String? {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                return Application.getProcessName()
            }
            return try {
                val pid = Process.myPid()
                (context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager)
                    ?.runningAppProcesses
                    ?.firstOrNull { it.pid == pid }
                    ?.processName
            } catch (e: Throwable) {
                null
            }
        }
    }
}
