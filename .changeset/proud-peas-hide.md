---
"posthog_dio": patch
---

Fix tracing header injection mutating `RequestOptions.headers`, preventing stale PostHog headers from leaking into retried requests or staying on `Response.requestOptions` and `DioException.requestOptions`.
