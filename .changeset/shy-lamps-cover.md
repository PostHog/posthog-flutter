---
"posthog_flutter": patch
---

Session replay now masks images painted through a decoration (`Container`, `DecoratedBox`, `CircleAvatar`, `Ink.image`, `Table` rows, `DecoratedSliver`) when `maskAllImages` is on, except images from the app's default asset bundle.
