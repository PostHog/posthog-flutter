# posthog_http

An [http](https://pub.dev/packages/http) client that records HTTP requests into [PostHog](https://posthog.com) session replay, so they show up in the Network tab of a recording.

See the [network recording docs](https://posthog.com/docs/session-replay/network-recording) for setup and usage.

Each `posthog_http` version works with exactly one `posthog_flutter` version. Upgrade both together, for example `flutter pub upgrade posthog_flutter posthog_http`. If your lockfile has `http` older than 1.5.0, add `http` to that command. With `http` older than 1.7.0, `PostHogHttpClient` does not record the response body after a redirect to a relative URL.
