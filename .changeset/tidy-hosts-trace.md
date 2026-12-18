---
"posthog_flutter": minor
---

Add `PostHogConfig.tracingHeaders`, which sends `X-POSTHOG-DISTINCT-ID` and `X-POSTHOG-SESSION-ID` headers on requests to the hosts you list. For HTTP clients the adapters don't cover, use `Posthog().getTracingHeaders()`.
