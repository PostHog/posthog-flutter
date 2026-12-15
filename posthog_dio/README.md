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

## Notes

- URLs are recorded with their query strings. Credentials (`user:password@`) are removed, nothing else is. Do not put secrets in query strings.
- Headers and bodies are not recorded.
- The recorded duration ends when Dio has read and decoded the response body.
- Session replay must be enabled in your PostHog setup.
- The "Capture network performance" setting must be on in your PostHog project settings.
- Android and iOS only. On other platforms the call does nothing.
