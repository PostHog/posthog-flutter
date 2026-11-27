import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

typedef InAppHttpResponse = ({int status, Object? body});

Future<InAppHttpResponse> inAppHttpRequest(
  Uri url, {
  Map<String, Object?>? jsonBody,
}) async {
  final init = jsonBody == null
      ? web.RequestInit(method: 'GET')
      : web.RequestInit(
          method: 'POST',
          // text/plain keeps the request simple, so the browser sends no
          // CORS preflight.
          headers: {'Content-Type': 'text/plain'}.jsify()! as web.HeadersInit,
          body: jsonEncode(jsonBody).toJS,
        );
  final response = await web.window
      .fetch(url.toString().toJS, init)
      .toDart
      .timeout(const Duration(seconds: 10));
  final text = (await response.text().toDart).toDart;
  Object? body;
  try {
    body = jsonDecode(text);
  } on FormatException {
    body = null;
  }
  return (status: response.status, body: body);
}

Future<String?> inAppReadCache(String key) async {
  try {
    return web.window.localStorage.getItem('posthog_$key');
  } catch (_) {
    return null;
  }
}

Future<void> inAppWriteCache(String key, String value) async {
  try {
    web.window.localStorage.setItem('posthog_$key', value);
  } catch (_) {
    // Storage can be blocked or full; the next start refetches.
  }
}

Future<bool> inAppOpenInBrowser(String url) async {
  web.window.open(url, '_blank', 'noopener');
  return true;
}
