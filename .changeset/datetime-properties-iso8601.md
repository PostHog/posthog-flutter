---
"posthog_flutter": patch
---

A `DateTime` property value is now sent as ISO 8601 in UTC, for example `"2026-01-05T06:30:00.000Z"`, on every platform. It was sent as `DateTime.toString()`, such as `"2026-01-05 12:00:00.000"`, which for a local time carries no UTC offset.
