---
"posthog_flutter": minor
---

Set up the native SDK from the Android manifest when the app process starts, and let iOS apps call `PosthogFlutterPlugin.initPlugin()` from `didFinishLaunchingWithOptions`, so App Functions and App Intents that run without a Flutter engine are captured.
