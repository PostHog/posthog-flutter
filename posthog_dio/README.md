# posthog_dio

A [Dio](https://pub.dev/packages/dio) integration that records HTTP requests into [PostHog](https://posthog.com) session replay, so they show up in the Network tab of a recording.

See the [network recording docs](https://posthog.com/docs/session-replay/network-recording?tab=Flutter) for setup and usage.

Each `posthog_dio` version works with exactly one `posthog_flutter` version. Upgrade both together, for example `flutter pub upgrade posthog_flutter posthog_dio`.
