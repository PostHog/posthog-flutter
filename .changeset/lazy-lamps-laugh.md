---
"posthog_flutter": minor
"posthog_dio": minor
"posthog_http": minor
---

Add opt-in network request and response header and body capture with `captureNetworkHeaders`, `captureNetworkBodies`, and `maskCapturedNetworkRequest` for mobile session replay. While body capture is on, a response that the app neither reads nor closes is not recorded. Android now waits for remote config before recording network timing, matching iOS. Network recording now skips WebSocket handshakes (see the limits in the `PostHogHttpOverrides` docs), URLs that are not `http` or `https`, and PostHog's own ingestion requests, and it drops requests that started before a replay stop, `reset()`, `optOut()` or `close()`. The adapters also drop the ones in flight when `setup()` is called again. On iOS, a network request alone no longer ends an expired session: after 30 idle minutes or 24 hours, requests stay in the previous session until the next touch, event or frame. `posthog_flutter` now requires posthog-ios 4.8.0 and posthog-android 4.7.0 or later, and `posthog_http` now requires `http >=1.2.0`.
