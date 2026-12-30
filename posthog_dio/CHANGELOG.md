## Next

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
