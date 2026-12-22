---
"posthog_flutter": patch
---

Flag reads on web now follow `PostHogConfig.sendFeatureFlagEvent`. `getFeatureFlag`, `getFeatureFlagResult` and `isFeatureEnabled` previously left the per-call option unset on web, so posthog-js applied its own default and `$feature_flag_called` was captured even when the config turned it off. A per-call `sendFeatureFlagEvent` still wins over the config value.
