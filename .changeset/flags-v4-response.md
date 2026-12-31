---
'posthog_flutter': minor
---

On Windows and Linux, request `/flags/?v=4` and read its typed flag records. Feature flag getters and events are unchanged. A flag record with a wrongly typed field now reads as `false` instead of missing.
