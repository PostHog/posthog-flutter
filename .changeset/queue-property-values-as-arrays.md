---
"posthog_flutter": patch
---

A `Queue` property value is now sent as a JSON array of its elements, on every platform, instead of the queue's `toString()` such as `"{a, b}"`. The Windows and Linux event serializer also converts a `Set` and a `Queue` to an array now, so a value that reaches it without going through the property normalizer keeps its elements too.
