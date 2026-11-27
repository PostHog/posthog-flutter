---
'posthog_flutter': minor
---

Show in-app messages sent by workflows. The SDK fetches them when the project has an in-app step, shows the newest one as a modal, banner, bottom sheet or full screen popup, and records shown, clicked, dismissed and read events. Add `PosthogInAppInbox` for an inbox and `PosthogInAppSlot` for inline messages, or use `Posthog().inAppMessages` to show messages yourself. Turn it off with `config.inAppMessages = false`.
