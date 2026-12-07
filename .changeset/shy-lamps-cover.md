---
"posthog_flutter": patch
---

Session replay now masks images painted through a decoration (`Container`, `DecoratedBox`, `CircleAvatar`, `Ink.image`, `Table` rows, `DecoratedSliver`) when `maskAllImages` is on, except images from the app's default asset bundle. The mask covers the whole decorated widget, so a screen with a background decoration image is masked in full, and a `PostHogUnmaskWidget` inside it does not reveal its region: wrap the decorated widget itself to reveal it.
