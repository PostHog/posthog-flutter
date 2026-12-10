---
"posthog_flutter": patch
---

Fix session replay leaving an `Ink` image unmasked when its list item sits just outside the visible part of a list, where the image can paint past the list's edge.
