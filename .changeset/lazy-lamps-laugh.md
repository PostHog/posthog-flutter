---
"posthog_flutter": minor
"posthog_dio": minor
"posthog_http": minor
---

Add opt-in network request and response header and body capture with `captureNetworkHeaders`, `captureNetworkBodies`, and `maskCapturedNetworkRequest` for mobile session replay. Android now waits for remote config before recording network timing, matching iOS. `posthog_http` now requires `http >=1.2.0`.
