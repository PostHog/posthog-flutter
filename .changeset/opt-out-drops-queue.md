---
"posthog_flutter": patch
---

On Windows and Linux, `optOut()` now drops events queued before it instead of sending them at the next flush.
