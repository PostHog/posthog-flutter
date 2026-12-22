---
"posthog_flutter": patch
---

fix: on Windows and Linux, events no longer include properties PostHog does not store (`$active_feature_flags` and `$feature_flag_bootstrapped_payload`)
