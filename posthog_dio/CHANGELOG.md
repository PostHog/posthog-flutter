## Next

## 0.1.7

### Patch Changes

- cc065fb: Add opt-in network request and response header and body capture with `captureNetworkHeaders`, `captureNetworkBodies`, and `maskCapturedNetworkRequest` for mobile session replay. While body capture is on, a response that the app does not read, close or abort is not recorded. Android now waits for remote config before recording network timing, matching iOS. Network recording now skips WebSocket handshakes (see the limits in the `PostHogHttpOverrides` docs), URLs that are not `http` or `https`, and PostHog's own ingestion requests, and it drops requests that started before a replay stop, `reset()`, `optOut()` or `close()`. Calling `setup()` again also drops adapter requests in flight and any record that still waits to be processed or sent, and it can drop requests that start before it completes. On iOS, a network request alone no longer ends an expired session: after 30 idle minutes or 24 hours, requests stay in the previous session until the next touch, event or frame. `posthog_flutter` now requires posthog-ios 4.8.0 and posthog-android 4.7.1 or later, and `posthog_http` now requires `http >=1.5.0`. An app with an older locked `http` has to name it in the upgrade: `flutter pub upgrade posthog_flutter posthog_http http`. That can move `http` to 1.6.0 or later, which no longer adds `; charset=utf-8` to `application/json` bodies. With `http` older than 1.7.0, `PostHogHttpClient` leaves out the response body after a redirect to a relative URL.
- Updated dependencies [cc065fb]
- Updated dependencies [cc065fb]
  - posthog_flutter@6.8.0

## 0.1.6

### Patch Changes

- Updated dependencies [c00dfe0]
  - posthog_flutter@6.7.1

## 0.1.5

### Patch Changes

- Updated dependencies [2990c13]
  - posthog_flutter@6.7.0

## 0.1.4

### Patch Changes

- Updated dependencies [411b011]
  - posthog_flutter@6.6.2

## 0.1.3

### Patch Changes

- Updated dependencies [5defd4c]
- Updated dependencies [43eeb9f]
  - posthog_flutter@6.6.1

## 0.1.2

### Patch Changes

- e0f8d5e: Fix tracing header injection mutating `RequestOptions.headers`, preventing stale PostHog headers from leaking into retried requests or staying on `Response.requestOptions` and `DioException.requestOptions`.

## 0.1.1

### Patch Changes

- 1239ed1: `posthog_dio` now depends on one exact `posthog_flutter` version. Upgrade both together, for example `flutter pub upgrade posthog_flutter posthog_dio`.
- Updated dependencies [1c9d879]
- Updated dependencies [1c9d879]
- Updated dependencies [20af0de]
  - posthog_flutter@6.6.0

## 0.1.0

### Minor Changes

- 6593310: Add `dio.addPostHog()` to record Dio requests into session replay.

## 0.0.0

- Unpublished placeholder version. The 0.0.1 on pub.dev only reserves the name; the first real release is 0.1.0.
