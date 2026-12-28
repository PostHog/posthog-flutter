---
"posthog_flutter": minor
---

**Breaking:** Add the optional `requestHeaders`, `responseHeaders`, `requestBody`, and `responseBody` parameters to `captureNetworkRequest` on `Posthog` and `PosthogFlutterPlatformInterface`. A class that overrides it, such as a test fake, must add them. Calls to it do not change.
