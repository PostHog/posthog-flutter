---
"posthog_flutter": patch
---

Session replay now masks images painted through a decoration when `maskAllImages` is on: `Container` and `DecoratedBox` decoration images, `CircleAvatar` background and foreground images, `Ink.image`, `Table` row decorations and `DecoratedSliver`. The mask covers the full bounds of the decorated widget, children included. A decoration image loaded from the app's default asset bundle (`AssetImage`, `ExactAssetImage`) is not masked. Wrap other known-safe content in `PostHogUnmaskWidget` to reveal it.
