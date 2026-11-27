import 'dart:convert';
import 'dart:io';

/// A status code and decoded JSON body, or a null body when it was not JSON.
typedef InAppHttpResponse = ({int status, Object? body});

const _timeout = Duration(seconds: 10);

Future<InAppHttpResponse> inAppHttpRequest(
  Uri url, {
  Map<String, Object?>? jsonBody,
}) async {
  final client = HttpClient()..connectionTimeout = _timeout;
  try {
    final request =
        jsonBody == null ? await client.getUrl(url) : await client.postUrl(url);
    if (jsonBody != null) {
      request.headers.contentType =
          ContentType('text', 'plain', charset: 'utf-8');
      request.write(jsonEncode(jsonBody));
    }
    final response = await request.close().timeout(_timeout);
    final text =
        await response.transform(utf8.decoder).join().timeout(_timeout);
    return (status: response.statusCode, body: _decode(text));
  } finally {
    client.close(force: true);
  }
}

Object? _decode(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

File _file(String key) => File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}posthog_$key.json',
    );

/// Reads the cache entry for [key]. Kept in the temp directory: losing it only
/// costs a refetch, and the server also remembers what was shown.
Future<String?> inAppReadCache(String key) async {
  try {
    final file = _file(key);
    return await file.exists() ? await file.readAsString() : null;
  } catch (_) {
    return null;
  }
}

Future<void> inAppWriteCache(String key, String value) async {
  try {
    await _file(key).writeAsString(value, flush: true);
  } catch (_) {
    // A lost cache write only means a refetch on the next start.
  }
}

/// Opens [url] in the browser. Returns false where the platform has no
/// browser to hand it to, so the caller falls back to the native SDK.
Future<bool> inAppOpenInBrowser(String url) async => false;
