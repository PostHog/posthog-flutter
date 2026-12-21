---
"posthog_flutter": patch
---

Fix session replay leaving the overlay of an `OverlayPortal` unmasked when the portal itself sits off screen, such as in a list item just outside the visible part of a list or inside an `Offstage`.
