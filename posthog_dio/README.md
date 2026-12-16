# posthog_dio

A [Dio](https://pub.dev/packages/dio) interceptor that records HTTP requests into [PostHog](https://posthog.com) session replay, so they show up in the Network tab of a recording.

## Install

```bash
flutter pub add posthog_dio
```

## Usage

```dart
import 'package:dio/dio.dart';
import 'package:posthog_dio/posthog_dio.dart';

final dio = Dio();
dio.interceptors.add(PostHogDioInterceptor());
```

Add the interceptor last. Interceptors added after it run their request work inside the measured time.

The exception is an interceptor that retries requests, for example after a token refresh. Add that one after `PostHogDioInterceptor`. Otherwise the failed attempts it handles are not recorded.

## Notes

- URLs are recorded with their query strings. Credentials (`user:password@`) and fragments (`#...`) are removed, nothing else is. Do not put secrets in query strings.
- Headers and bodies are not recorded.
- The recorded duration ends when Dio has read and decoded the response body and the interceptors added before this one have processed the response.
- For `ResponseType.stream` and `Dio.download()` the duration doesn't include reading the body, and errors while reading it are not recorded.
- When several requests share a `CancelToken`, cancelling it records at most one of them.
- Session replay must be enabled in your PostHog setup.
- The "Capture network requests" switch, under "Network capture" in your project's session replay settings, must be on.
- Android and iOS only. On other platforms the call does nothing.
