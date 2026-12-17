# posthog_dio

A [Dio](https://pub.dev/packages/dio) integration that records HTTP requests into [PostHog](https://posthog.com) session replay, so they show up in the Network tab of a recording.

## Install

```bash
flutter pub add posthog_dio
```

## Usage

```dart
import 'package:dio/dio.dart';
import 'package:posthog_dio/posthog_dio.dart';

final dio = Dio();
dio.addPostHog();
```

`addPostHog()` wraps the current `httpClientAdapter` of the `Dio` instance. Call it last, after you set `httpClientAdapter` or configure it, for example for certificate pinning or a proxy:

```dart
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:posthog_dio/posthog_dio.dart';

final dio = Dio()
  ..httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () =>
        HttpClient()..findProxy = (uri) => 'PROXY localhost:8888',
  )
  ..addPostHog();
```

After `addPostHog()`, casting `dio.httpClientAdapter` to a concrete adapter such as `IOHttpClientAdapter` or `BrowserHttpClientAdapter` throws, and replacing `dio.httpClientAdapter` stops the recording. Calling `addPostHog()` again does nothing.

The order of your interceptors does not matter.

## Notes

- Each attempt that reaches the adapter is recorded. Retries are separate entries. A request that an interceptor answers from a cache, or stops before it is sent, is not recorded.
- URLs are recorded with their query strings. Credentials (`user:password@`) and fragments (`#...`) are removed, nothing else is. Do not put secrets in query strings.
- Headers and bodies are not recorded.
- The recorded duration ends when the response headers arrive. Reading and decoding the body is not part of it. If reading the body fails, the recorded status stays the one that was received.
- Session replay must be enabled in your PostHog setup.
- The "Capture network requests" switch, under "Network capture" in your project's session replay settings, must be on.
- Android and iOS only. On other platforms nothing is recorded, but the adapter is still wrapped.
