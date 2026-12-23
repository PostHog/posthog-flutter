---
"posthog_flutter": patch
---

fix: on Windows and Linux, events no longer include properties PostHog does not store (`$active_feature_flags` and `$feature_flag_bootstrapped_payload`). `beforeSend` callbacks and realtime destinations no longer receive them either, so destinations such as RudderStack lose `context.active_feature_flags`. Read flag values from the `$feature/<key>` properties instead.
