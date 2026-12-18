---
"posthog_flutter": minor
---

Set up the native SDK from the Android manifest when the app process starts, and let iOS apps call `PosthogFlutterPlugin.initPlugin()` from `didFinishLaunchingWithOptions`, so App Functions and App Intents that run without a Flutter engine are captured. Android apps with manifest auto-init now set up the SDK on every main-process start, including background starts, which can send `Application Installed` or `Application Updated`, start a session, load remote config and feature flags, and register a push token; remove `com.posthog.flutter.PostHogFlutterInitializer` from the manifest with `tools:node="remove"` to opt out. Requires posthog-ios 4.6.0 and posthog-android 4.4.0 or later.
