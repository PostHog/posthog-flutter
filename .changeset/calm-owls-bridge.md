---
"posthog_flutter": patch
---

Surveys rendered natively on iOS and Android now pass the `skipButtonText` appearance field to Flutter, so a custom or translated Skip label set in PostHog is used. Requires posthog-ios 4.3.0 and posthog-android 4.2.4 or later.
