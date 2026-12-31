---
"posthog_http": patch
---

`PostHogHttpOverrides` now records the request bodies of default `package:http` and Dio clients when `captureNetworkBodies` is on. Multipart bodies and streams without a `Content-Length` are still not recorded.
