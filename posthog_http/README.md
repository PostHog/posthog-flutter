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

Use `PostHogHttpClient` for the requests you want recorded. Requests sent through other clients are not recorded. To wrap a client you already have, pass it as `inner`:

```dart
final client = PostHogHttpClient(inner: myClient);
```

`close()` closes the inner client.

The measured time covers everything `inner` does, such as retries or token refreshes in a wrapping client. Pass the plain network client as `inner` to time each attempt on its own.

## Notes

- Each `PostHogHttpClient` records the requests it sends. Wrap a client only once: if you install `PostHogHttpClient` with `runWithClient`, a `PostHogHttpClient()` created inside that zone wraps it again and records each request twice.
- URLs are recorded with their query strings. Credentials (`user:password@`) and the fragment (`#...`) are removed, nothing else is. Do not put secrets in query strings.
- Headers and bodies are not recorded.
- The recorded duration ends when the response headers arrive.
- Session replay must be enabled in your PostHog setup.
- The "Capture network requests" switch, under "Network capture" in your project's session replay settings, must be on.
- Android and iOS only. On other platforms the call does nothing.
