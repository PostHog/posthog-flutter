# posthog_http

An [http](https://pub.dev/packages/http) client that records HTTP requests into [PostHog](https://posthog.com) session replay, so they show up in the Network tab of a recording.

## Install

```bash
flutter pub add posthog_http
```

## Usage

```dart
import 'package:posthog_http/posthog_http.dart';

final client = PostHogHttpClient();
final response = await client.get(Uri.parse('https://example.com'));
```

Use `PostHogHttpClient` for the requests you want recorded. Requests sent through other clients are not recorded, unless you install [`PostHogHttpOverrides`](#record-all-dartio-requests). To wrap a client you already have, pass it as `inner`:

```dart
final client = PostHogHttpClient(inner: myClient);
```

`close()` closes the inner client.

The measured time covers everything `inner` does, such as retries or token refreshes in a wrapping client. Pass the plain network client as `inner` to time each attempt on its own.

## Record all dart:io requests

`PostHogHttpOverrides` records every `dart:io` `HttpClient` request in the main isolate with one call, so you do not wrap each client.

```dart
import 'package:flutter/material.dart';
import 'package:posthog_http/posthog_http.dart';

void main() {
  PostHogHttpOverrides.install();
  runApp(const MyApp());
}
```

Call `install()` in `main`, before your app or its dependencies create any HTTP client. A client created earlier, such as an `http.Client()` singleton, is not recorded. It works before or after `Posthog().setup`. If your app sets its own `HttpOverrides`, call `install()` after it. Calling it again does nothing. On web it exists and does nothing.

It records:

- `package:http` and Dio with their default clients.
- Network images (`Image.network`) and `NetworkAssetBundle` requests. Local assets do not use HTTP and are not recorded.
- Requests from third-party Dart packages.

Use the hook or an adapter (`PostHogHttpClient`, `dio.addPostHog()`), not both. Both record the same request, so it shows up twice. The exception is an adapter the hook cannot see: one over a native client such as `cupertino_http` or `cronet_http`, or a Dio HTTP/2 adapter.

The hook records every URL with its query string, including URLs your own code does not build. A presigned `Image.network` URL or a third-party package can carry a token in the query string, and the recording keeps it. The hook has no URL filter yet. The per-client adapters keep query strings too, so they only limit recording to the clients you wrap. If your app fetches URLs that carry tokens, skip `PostHogHttpOverrides` and wrap only the clients that don't: `PostHogHttpClient` for `package:http`, and `dio.addPostHog()` from `posthog_dio` for Dio.

Limits:

- No web.
- Requests made by native code are not recorded.
- `cupertino_http`, `cronet_http`, the Dio native adapter, the Dio HTTP/2 adapter, and gRPC are not recorded.
- Only the main isolate is recorded. Requests made in other isolates are not, even if you call `install()` there.
- An `HttpOverrides` your app sets after `install()` replaces this one.
- `install()` sets the global override only. Inside an `HttpOverrides.runZoned` zone created before `install()`, one that sets its own `createHttpClient`, or an `HttpOverrides.runWithHttpOverrides` zone, requests are not recorded.
- Redirects followed by hand with `HttpClientResponse.redirect()` record only the first request.
- Redirects that `dart:io` follows inside one request count as one request.

## Notes

- Each `PostHogHttpClient` records the requests it sends. Wrap a client only once: if you install `PostHogHttpClient` with `runWithClient`, a `PostHogHttpClient()` created inside that zone wraps it again and records each request twice.
- URLs are recorded with their query strings. Credentials (`user:password@`) and the fragment (`#...`) are removed, nothing else is. Do not put secrets in query strings. With [`PostHogHttpOverrides`](#record-all-dartio-requests), this includes URLs from `Image.network` and third-party packages.
- Headers and bodies are not recorded.
- The recorded duration ends when the response headers arrive.
- Session replay must be enabled in your PostHog setup.
- The "Capture network requests" switch, under "Network capture" in your project's session replay settings, must be on.
- Android and iOS only. On other platforms the call does nothing.
