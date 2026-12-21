---
"posthog_flutter": patch
---

Start the native screen detector at setup whenever `captureNativeScreens` is on, including when `sessionReplay` is off. Calling `startSessionRecording()` later in the same launch now records native screens that cover Flutter. Before, they weren't recorded until a launch that started with `sessionReplay` on.
