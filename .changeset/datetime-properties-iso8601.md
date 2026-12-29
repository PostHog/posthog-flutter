---
"posthog_flutter": patch
---

A `DateTime` in event properties is now sent as ISO 8601 in UTC, for example `"2026-01-05T06:30:00.000Z"`. It was sent as `DateTime.toString()`, such as `"2026-01-05 12:00:00.000"`, which for a local time carries no UTC offset. A UTC `DateTime` changes too: the space between date and time is now a `T`.

On every platform except web, `beforeSend` callbacks get the same ISO 8601 string.

Not changed: `register` on iOS, macOS, and Android, and on web `identify`, `setPersonProperties`, `register`, `group`, `screen` properties, and the person and group properties for flags. These still don't convert a `DateTime`.
