import 'dart:convert';
import 'dart:typed_data';

/// Maximum raw byte length of a single captured request or response body.
const int maxNetworkBodyBytes = 1000000;

/// Replacement marker emitted when an eligible, non-denied body exceeds
/// [maxNetworkBodyBytes].
const String bodyTooLargeMarker =
    '[SessionReplay] Body too large to record (> 1000000 bytes)';

/// Exact lower-case sensitive header names.
const Set<String> _sensitiveHeaderNames = {
  'authorization',
  'x-forwarded-for',
  'cookie',
  'set-cookie',
  'x-api-key',
  'x-real-ip',
  'remote-addr',
  'forwarded',
  'proxy-authorization',
  'x-csrf-token',
  'x-csrftoken',
  'x-xsrf-token',
  'location',
};

/// Case-insensitive sensitive header substrings.
const List<String> _sensitiveHeaderSubstrings = [
  'auth',
  'token',
  'secret',
  'session',
  'api-key',
  'apikey',
  'api_key',
  'credential',
  'password',
  'passwd',
  'cookie',
  'csrf',
  'xsrf',
  'appcheck',
  'jwt',
];

/// Binary, protobuf, ConnectRPC, and gRPC content-type substrings.
const List<String> _excludedBodyContentTypes = [
  'image/',
  'video/',
  'audio/',
  'font/',
  'application/octet-stream',
  'application/pdf',
  'application/zip',
  'application/wasm',
  'application/proto',
  '+proto',
  'application/x-protobuf',
  'application/protobuf',
  'application/x-google-protobuf',
  'application/vnd.google.protobuf',
  'application/grpc',
];

/// Host suffix deny list for body capture.
const List<String> _payloadHostDenyList = [
  '.lr-ingest.io',
  '.ingest.sentry.io',
  '.clarity.ms',
  'google-analytics.com',
  'analytics.google.com',
  'nr-data.net',
  'datadoghq.com',
  'datadoghq.eu',
  'ddog-gov.com',
  'segment.io',
  'rudderstack.com',
  'amplitude.com',
  'mixpanel.com',
  'hotjar.com',
  'hotjar.io',
  'fullstory.com',
];

/// Case-insensitive body scrubber keywords in exact precedence order.
const List<String> _scrubberKeywords = [
  'password',
  'secret',
  'passwd',
  'api_key',
  'apikey',
  'auth',
  'credentials',
  'mysql_pwd',
  'privatekey',
  'private_key',
  'token',
];

/// Default PostHog ingestion paths excluded from replay network capture.
const List<String> _ownIngestionPaths = [
  '/s/',
  '/batch',
  '/e/',
  '/i/',
];

final RegExp _charsetParamRegex = RegExp(
  r'''(?:^|;)\s*charset\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s;]+))''',
  caseSensitive: false,
);

/// Result of Steps 1–3 body eligibility checks.
enum BodyEligibilityKind {
  /// Step 1: omit key without copying or wrapping.
  omit,

  /// Step 2 (host deny list) or Step 3 (declared Content-Length > 1,000,000):
  /// emit [BodyEligibility.placeholder] without copying or wrapping.
  placeholder,

  /// Step 4: eligible for bounded passive copy and strict text decoding.
  capture,
}

/// Decision produced by [evaluateBodyEligibility].
class BodyEligibility {
  const BodyEligibility.omit()
      : kind = BodyEligibilityKind.omit,
        placeholder = null,
        charset = null;

  const BodyEligibility.placeholder(String this.placeholder)
      : kind = BodyEligibilityKind.placeholder,
        charset = null;

  const BodyEligibility.capture({this.charset})
      : kind = BodyEligibilityKind.capture,
        placeholder = null;

  final BodyEligibilityKind kind;
  final String? placeholder;
  final String? charset;
}

/// Captured body payload passed into the off-path macrotask queue.
class CapturedBodyPayload {
  const CapturedBodyPayload.bytes(
    Uint8List this.bytes, {
    this.charset,
  })  : text = null,
        isPlaceholder = false;

  const CapturedBodyPayload.text(
    String this.text, {
    this.isPlaceholder = false,
  })  : bytes = null,
        charset = null;

  const CapturedBodyPayload.placeholder(String this.text)
      : bytes = null,
        charset = null,
        isPlaceholder = true;

  final Uint8List? bytes;
  final String? charset;
  final String? text;
  final bool isPlaceholder;

  int get estimatedBytes {
    final rawBytes = bytes;
    if (rawBytes != null) return rawBytes.length;
    final rawText = text;
    if (rawText != null && !isPlaceholder) return utf8ByteLength(rawText);
    return 0;
  }
}

/// Returns whether [url] uses an `http` or `https` scheme.
bool isHttpOrHttpsUrl(Uri url) {
  final scheme = url.scheme.toLowerCase();
  return scheme == 'http' || scheme == 'https';
}

/// Removes `user:password@`, `user@`, and `#fragment` from [url].
Uri stripUrlCredentialsAndFragment(Uri url) {
  final withoutCredentials =
      url.userInfo.isEmpty ? url : url.replace(userInfo: '');
  return withoutCredentials.hasFragment
      ? withoutCredentials.removeFragment()
      : withoutCredentials;
}

/// Returns whether [headers] represent a WebSocket upgrade request.
bool isWebSocketUpgradeHeaders(Map<String, List<String>>? headers) {
  if (headers == null || headers.isEmpty) return false;
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == 'upgrade') {
      for (final value in entry.value) {
        if (value.trim().toLowerCase() == 'websocket') {
          return true;
        }
      }
    }
  }
  return false;
}

/// Returns whether [url] targets a PostHog ingestion endpoint on
/// [configuredHost].
bool isOwnIngestionUrl(
  Uri url,
  String? configuredHost, {
  String snapshotEndpoint = '/s/',
}) {
  if (configuredHost == null || configuredHost.trim().isEmpty) return false;
  final Uri? hostUri = Uri.tryParse(configuredHost.trim());
  if (hostUri == null || hostUri.host.isEmpty) return false;

  if (url.scheme.toLowerCase() != hostUri.scheme.toLowerCase()) return false;
  final host = _normalizeHost(url.host);
  if (host.isEmpty || host != _normalizeHost(hostUri.host)) return false;
  if (_effectivePort(url) != _effectivePort(hostUri)) return false;

  final hostPrefix = _trimTrailingSlash(hostUri.path);
  var requestPath = url.path;
  if (hostPrefix.isNotEmpty) {
    if (requestPath == hostPrefix) {
      requestPath = '';
    } else if (requestPath.startsWith('$hostPrefix/')) {
      requestPath = requestPath.substring(hostPrefix.length);
    } else {
      return false;
    }
  }

  final normalizedSnapshot = snapshotEndpoint.trim();
  if (normalizedSnapshot.isNotEmpty &&
      _pathMatchesIngestion(requestPath, normalizedSnapshot)) {
    return true;
  }
  for (final path in _ownIngestionPaths) {
    if (_pathMatchesIngestion(requestPath, path)) {
      return true;
    }
  }
  return false;
}

/// A fully qualified `host.example.` names the same host as `host.example`.
String _normalizeHost(String host) {
  var result = host.trim().toLowerCase();
  while (result.endsWith('.')) {
    result = result.substring(0, result.length - 1);
  }
  return result;
}

int _effectivePort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return switch (uri.scheme.toLowerCase()) {
    'http' => 80,
    'https' => 443,
    _ => uri.port,
  };
}

String _trimTrailingSlash(String path) {
  var result = path;
  while (result.endsWith('/')) {
    result = result.substring(0, result.length - 1);
  }
  return result;
}

bool _pathMatchesIngestion(String requestPath, String targetPath) {
  final normalizedTarget = _trimTrailingSlash(
    targetPath.startsWith('/') ? targetPath : '/$targetPath',
  );
  if (normalizedTarget.isEmpty) return false;
  return requestPath == normalizedTarget ||
      requestPath.startsWith('$normalizedTarget/');
}

/// Returns whether [headerName] must be redacted to `'redacted'`.
bool isSensitiveHeaderName(String headerName) {
  final lower = headerName.toLowerCase();
  if (_sensitiveHeaderNames.contains(lower)) return true;
  for (final sub in _sensitiveHeaderSubstrings) {
    if (lower.contains(sub)) return true;
  }
  return false;
}

Map<String, String>? cleanMultiValueHeaders(
  Map<String, List<String>>? headers,
) {
  if (headers == null || headers.isEmpty) return null;
  final cleaned = <String, String>{};
  for (final entry in headers.entries) {
    final lowerKey = entry.key.toLowerCase();
    if (isSensitiveHeaderName(lowerKey)) {
      cleaned[lowerKey] = 'redacted';
      continue;
    }
    final joined = entry.value.join(', ');
    final existing = cleaned[lowerKey];
    cleaned[lowerKey] = existing == null ? joined : '$existing, $joined';
  }
  return cleaned;
}

Map<String, String>? cleanSingleValueHeaders(Map<String, String>? headers) {
  if (headers == null || headers.isEmpty) return null;
  final cleaned = <String, String>{};
  for (final entry in headers.entries) {
    final lowerKey = entry.key.toLowerCase();
    if (isSensitiveHeaderName(lowerKey)) {
      cleaned[lowerKey] = 'redacted';
      continue;
    }
    final existing = cleaned[lowerKey];
    cleaned[lowerKey] =
        existing == null ? entry.value : '$existing, ${entry.value}';
  }
  return cleaned;
}

/// Finds the first value for [lowerCaseName] in a single-value header map.
String? firstSingleHeaderValue(
  Map<String, String>? headers,
  String lowerCaseName,
) {
  if (headers == null || headers.isEmpty) return null;
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == lowerCaseName) {
      return entry.value;
    }
  }
  return null;
}

/// Normalizes a `Map<String, Object?>` header map into `Map<String, List<String>>`.
Map<String, List<String>> normalizeObjectHeaders(Map<String, Object?> headers) {
  final result = <String, List<String>>{};
  for (final entry in headers.entries) {
    final value = entry.value;
    if (value == null) continue;
    final bucket = result.putIfAbsent(entry.key, () => <String>[]);
    if (value is Iterable<Object?>) {
      for (final item in value) {
        if (item != null) {
          bucket.add(item.toString());
        }
      }
    } else {
      bucket.add(value.toString());
    }
  }
  return result;
}

/// Finds all values for [lowerCaseName] in [headers], case-insensitively.
List<String> headerValues(
  Map<String, List<String>>? headers,
  String lowerCaseName,
) {
  if (headers == null || headers.isEmpty) return const [];
  final values = <String>[];
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == lowerCaseName) {
      values.addAll(entry.value);
    }
  }
  return values;
}

/// Finds the first value for [lowerCaseName] in [headers], case-insensitively.
String? firstHeaderValue(
  Map<String, List<String>>? headers,
  String lowerCaseName,
) {
  final values = headerValues(headers, lowerCaseName);
  return values.isEmpty ? null : values.first;
}

/// The [length] of a body as the app reads it, or null behind a content
/// encoding, where the length counts compressed bytes.
int? unencodedContentLength(Map<String, List<String>>? headers, int? length) =>
    headerValues(headers, 'content-encoding').any(isUndecodedContentEncoding)
        ? null
        : length;

/// Follows redirect [locations], which can be relative, from [url].
Uri resolveRedirects(Uri url, Iterable<Uri> locations) =>
    locations.fold(url, (current, location) => current.resolveUri(location));

/// Defensively parses a `Content-Length` header value list.
///
/// Returns `null` when empty, negative, non-numeric, or containing conflicting
/// values.
int? parseContentLengthValues(List<String> values) {
  if (values.isEmpty) return null;
  int? parsed;
  for (final raw in values) {
    final value = int.tryParse(raw.trim());
    if (value == null || value < 0) return null;
    if (parsed == null) {
      parsed = value;
    } else if (parsed != value) {
      return null;
    }
  }
  return parsed;
}

/// Returns whether a response with [method] and [statusCode] is bodyless.
bool isBodylessResponse(String method, int statusCode) {
  if (method.toUpperCase() == 'HEAD') return true;
  if (statusCode >= 100 && statusCode < 200) return true;
  return statusCode == 204 || statusCode == 304;
}

/// Returns whether [contentType] is excluded from body capture in Step 1.
bool isExcludedContentType(String? contentType, {required bool isResponse}) {
  if (contentType == null || contentType.isEmpty) return false;
  final lower = contentType.toLowerCase();
  if (isResponse && lower.contains('text/event-stream')) {
    return true;
  }
  for (final excluded in _excludedBodyContentTypes) {
    if (lower.contains(excluded)) {
      return true;
    }
  }
  return false;
}

/// Returns whether [contentEncoding] represents an undecoded compression
/// encoding that must be omitted in Step 1.
///
/// When [transparentlyDecompressed] is `true` (for example
/// `HttpClientResponseCompressionState.decompressed`), the bytes observed at
/// the hook are already decoded and are NOT excluded. When [allowGzip] is
/// `true` (used by higher-level adapters wrapping `dart:io` `HttpClient`, which
/// transparently decompresses `gzip` while retaining `Content-Encoding: gzip`),
/// `gzip` proceeds to Step 4 where raw undecoded gzip bytes are still rejected
/// by strict UTF-8 / control-character decoding.
bool isUndecodedContentEncoding(
  String? contentEncoding, {
  bool transparentlyDecompressed = false,
  bool allowGzip = false,
}) {
  if (transparentlyDecompressed) return false;
  if (contentEncoding == null || contentEncoding.trim().isEmpty) return false;
  final encodings = contentEncoding
      .split(',')
      .map((part) => part.trim().toLowerCase())
      .where((part) => part.isNotEmpty);
  for (final encoding in encodings) {
    if (encoding == 'identity') continue;
    if (allowGzip && encoding == 'gzip') continue;
    return true;
  }
  return false;
}

/// Returns `'<lowercaseHostname> is in deny list'` if [url]'s host matches the
/// 16-entry host deny list, or `null` otherwise.
String? hostDenyListMarker(Uri url) {
  final host = _normalizeHost(url.host);
  if (host.isEmpty) return null;
  for (final suffix in _payloadHostDenyList) {
    if (host.endsWith(suffix)) {
      return '$host is in deny list';
    }
  }
  return null;
}

/// Extracts the `charset` parameter from a `Content-Type` header, if present.
String? extractCharset(String? contentType) {
  if (contentType == null || contentType.isEmpty) return null;
  final match = _charsetParamRegex.firstMatch(contentType);
  if (match == null) return null;
  final charset = (match.group(1) ?? match.group(2) ?? match.group(3))?.trim();
  return (charset == null || charset.isEmpty) ? null : charset.toLowerCase();
}

/// Evaluates Steps 1–3 of body capture eligibility in exact spec precedence:
/// 1. Absent, bodyless, binary/protobuf/gRPC, SSE (response), streamed request,
///    or undecoded `Content-Encoding` -> [BodyEligibility.omit].
/// 2. Host deny list, on `finalUrl` (after redirects) then `url` ->
///    [BodyEligibility.placeholder].
/// 3. Valid uncompressed `Content-Length > 1,000,000` -> [BodyEligibility.placeholder].
/// 4. Otherwise -> [BodyEligibility.capture].
BodyEligibility evaluateBodyEligibility({
  required Uri url,
  required String method,
  required bool isResponse,
  Uri? finalUrl,
  int? statusCode,
  bool hasBody = true,
  bool isStreamedRequest = false,
  String? contentType,
  String? contentEncoding,
  bool transparentlyDecompressed = false,
  bool compressedNotDecompressed = false,
  bool allowGzipResponse = false,
  int? declaredContentLength,
}) {
  // Step 1: absent, bodyless, or excluded.
  if (!hasBody) return const BodyEligibility.omit();
  if (!isResponse && isStreamedRequest) return const BodyEligibility.omit();
  if (isResponse &&
      statusCode != null &&
      isBodylessResponse(method, statusCode)) {
    return const BodyEligibility.omit();
  }
  if (!transparentlyDecompressed && declaredContentLength == 0) {
    return const BodyEligibility.omit();
  }
  if (isExcludedContentType(contentType, isResponse: isResponse)) {
    return const BodyEligibility.omit();
  }
  if (compressedNotDecompressed) {
    return const BodyEligibility.omit();
  }
  if (isUndecodedContentEncoding(
    contentEncoding,
    transparentlyDecompressed: transparentlyDecompressed,
    allowGzip: isResponse && allowGzipResponse,
  )) {
    return const BodyEligibility.omit();
  }

  // Step 2: host deny list.
  final denyMarker = (finalUrl == null ? null : hostDenyListMarker(finalUrl)) ??
      hostDenyListMarker(url);
  if (denyMarker != null) {
    return BodyEligibility.placeholder(denyMarker);
  }

  // Step 3: declared uncompressed Content-Length > 1,000,000.
  // When allowGzipResponse is true and Content-Encoding is gzip, defer to
  // Step 4 so chunk-1 magic-byte sniffing can omit undecoded gzip payloads
  // rather than emitting a size marker for raw compressed bytes.
  final deferGzipToSniff = isResponse &&
      allowGzipResponse &&
      !transparentlyDecompressed &&
      _hasGzipEncoding(contentEncoding);
  if (!deferGzipToSniff &&
      declaredContentLength != null &&
      declaredContentLength > maxNetworkBodyBytes) {
    return const BodyEligibility.placeholder(bodyTooLargeMarker);
  }

  // Step 4: eligible for bounded copy & strict decoding.
  return BodyEligibility.capture(charset: extractCharset(contentType));
}

bool _hasGzipEncoding(String? contentEncoding) {
  if (contentEncoding == null || contentEncoding.isEmpty) return false;
  for (final part in contentEncoding.split(',')) {
    if (part.trim().toLowerCase() == 'gzip') return true;
  }
  return false;
}

/// Strictly decodes [bytes] using [charset] (default UTF-8) with
/// `allowMalformed: false`, and rejects ASCII control characters other than
/// `\t`, `\n`, and `\r`.
///
/// Returns `null` when empty, invalid for the encoding, or containing
/// disallowed control characters.
String? decodeBodyBytesStrictly(Uint8List bytes, {String? charset}) {
  if (bytes.isEmpty) return null;
  final String decoded;
  try {
    decoded = _decodeWithCharset(bytes, charset);
  } on FormatException {
    return null;
  } catch (_) {
    return null;
  }
  if (decoded.isEmpty || containsDisallowedControlChars(decoded)) {
    return null;
  }
  return decoded;
}

String _decodeWithCharset(Uint8List bytes, String? charset) {
  final normalized = charset?.trim().toLowerCase();
  if (normalized == null ||
      normalized.isEmpty ||
      normalized == 'utf-8' ||
      normalized == 'utf8') {
    return utf8.decode(bytes, allowMalformed: false);
  }
  if (normalized == 'us-ascii' || normalized == 'ascii') {
    return ascii.decode(bytes, allowInvalid: false);
  }
  if (normalized == 'iso-8859-1' ||
      normalized == 'latin1' ||
      normalized == 'latin-1') {
    return latin1.decode(bytes, allowInvalid: false);
  }
  final encoding = Encoding.getByName(normalized);
  if (encoding != null) {
    return encoding.decode(bytes);
  }
  return utf8.decode(bytes, allowMalformed: false);
}

/// Returns `true` if [text] contains any ASCII control character other than
/// `\t` (`0x09`), `\n` (`0x0A`), and `\r` (`0x0D`): specifically
/// `U+0000`–`U+0008`, `U+000B`–`U+000C`, `U+000E`–`U+001F`, or `U+007F`.
bool containsDisallowedControlChars(String text) {
  final len = text.length;
  for (var i = 0; i < len; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x20) {
      if (unit != 0x09 && unit != 0x0A && unit != 0x0D) {
        return true;
      }
    } else if (unit == 0x7F) {
      return true;
    }
  }
  return false;
}

/// Validates and size-caps a direct text body string (used for direct
/// `Posthog.captureNetworkRequest` calls or pre-encoded request bodies).
///
/// Takes no `Content-Encoding`: a string is already decoded, even when the
/// headers still name the encoding it had on the wire.
({String? value, bool isPlaceholder}) cleanDirectTextBody({
  required String? body,
  required Uri url,
  required String method,
  required bool isResponse,
  int? statusCode,
  String? contentType,
}) {
  if (body == null || body.isEmpty) {
    return (value: null, isPlaceholder: false);
  }
  final eligibility = evaluateBodyEligibility(
    url: url,
    method: method,
    isResponse: isResponse,
    statusCode: statusCode,
    hasBody: true,
    contentType: contentType,
  );
  switch (eligibility.kind) {
    case BodyEligibilityKind.omit:
      return (value: null, isPlaceholder: false);
    case BodyEligibilityKind.placeholder:
      return (value: eligibility.placeholder, isPlaceholder: true);
    case BodyEligibilityKind.capture:
      if (exceedsUtf8ByteLimit(body, maxNetworkBodyBytes)) {
        return (value: bodyTooLargeMarker, isPlaceholder: true);
      }
      if (containsDisallowedControlChars(body)) {
        return (value: null, isPlaceholder: false);
      }
      return (value: body, isPlaceholder: false);
  }
}

/// Returns whether [text]'s UTF-8 encoding exceeds [maxBytes], exiting early.
bool exceedsUtf8ByteLimit(String text, int maxBytes) {
  final len = text.length;
  if (len > maxBytes) return true;
  if (len <= maxBytes ~/ 3) return false;
  return utf8ByteLength(text, limit: maxBytes) > maxBytes;
}

/// Computes the UTF-8 byte length of [text], stopping early past [limit].
int utf8ByteLength(String text, {int? limit}) {
  var bytes = 0;
  final len = text.length;
  for (var i = 0; i < len; i++) {
    final unit = text.codeUnitAt(i);
    if (unit <= 0x7F) {
      bytes += 1;
    } else if (unit <= 0x7FF) {
      bytes += 2;
    } else if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < len) {
      final next = text.codeUnitAt(i + 1);
      if (next >= 0xDC00 && next <= 0xDFFF) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
    if (limit != null && bytes > limit) {
      return bytes;
    }
  }
  return bytes;
}

/// Default body scrubber. Callers must skip when `maskCapturedNetworkRequest`
/// is supplied or the body is a Step 2/3 placeholder marker.
String scrubBodyContent(String body, {required bool isRequest}) {
  final direction = isRequest ? 'Request' : 'Response';

  if (_containsCardOrSsnAtAnyEncoding(body)) {
    return '[SessionRecording] $direction body redacted';
  }

  final matchedKeyword = _findFirstScrubberKeyword(body);
  if (matchedKeyword != null) {
    return '[SessionRecording] $direction body redacted as might contain: $matchedKeyword';
  }

  return body;
}

/// Nested forms, redirect URLs and JSON strings are encoded more than once. The
/// cap bounds the work on inputs like `%252525...`.
const int _maxDecodePasses = 3;

/// Form, percent and JSON escapes hide separators, so scan each decoded text
/// too. Form escapes are also decoded on their own, because a decoded JSON
/// escape can put a letter against a number that was delimited before.
bool _containsCardOrSsnAtAnyEncoding(String body) {
  if (_containsCardOrSsn(body)) return true;
  // Without a backslash at any level, the JSON passes repeat the form passes.
  var sawBackslash = body.contains(r'\');
  final foundInForm = _containsCardOrSsnWhenDecoded(body, (text) {
    final decoded = _decodeFormEscapes(text);
    sawBackslash = sawBackslash || decoded.contains(r'\');
    return decoded;
  });
  return foundInForm ||
      sawBackslash &&
          _containsCardOrSsnWhenDecoded(body, _decodeJsonAndFormEscapes);
}

bool _containsCardOrSsnWhenDecoded(
  String body,
  String Function(String) decode,
) {
  var text = body;
  for (var pass = 0; pass < _maxDecodePasses; pass++) {
    if (!(text.contains('+') || text.contains('%') || text.contains(r'\'))) {
      return false;
    }
    final decoded = decode(text);
    if (decoded == text) return false;
    if (_containsCardOrSsn(decoded)) return true;
    text = decoded;
  }
  return false;
}

bool _containsCardOrSsn(String text) =>
    _containsPaymentCard(text) || _containsUsSsn(text);

final RegExp _percentEscape = RegExp('%([0-9A-Fa-f]{2})');

// Unlike Uri.decodeQueryComponent, never throws: a malformed escape is kept as
// written. Non-ASCII bytes need no UTF-8 decoding, as they only act as
// boundaries for the scans.
String _decodeFormEscapes(String text) =>
    text.replaceAll('+', ' ').replaceAllMapped(
          _percentEscape,
          (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
        );

// Matching `\\` as a pair keeps the `n` of `\\n` from reading as a newline.
final RegExp _jsonEscape = RegExp(r'\\(?:u([0-9A-Fa-f]{4})|([nrtbf/"\\]))');

const Map<String, String> _jsonControlEscapes = {
  'n': '\n',
  'r': '\r',
  't': '\t',
  'b': '\b',
  'f': '\f',
};

String _decodeJsonAndFormEscapes(String text) =>
    _decodeFormEscapes(text.replaceAllMapped(_jsonEscape, (match) {
      final hex = match[1];
      if (hex != null) return String.fromCharCode(int.parse(hex, radix: 16));
      final escaped = match[2]!;
      return _jsonControlEscapes[escaped] ?? escaped;
    }));

/// Zero-allocation linear ASCII case-insensitive keyword scan preserving the
/// exact precedence order of [_scrubberKeywords].
String? _findFirstScrubberKeyword(String text) {
  final len = text.length;
  var bestIndex = _scrubberKeywords.length;
  for (var i = 0; i < len; i++) {
    final c = _asciiLower(text.codeUnitAt(i));
    // Fast-path filter on the 6 possible starting letters of _scrubberKeywords.
    switch (c) {
      case 0x70: // 'p': password(0), passwd(2), privatekey(8), private_key(9)
        if (_matchesKeywordAt(text, i, 'password')) return 'password';
        if (bestIndex > 2 && _matchesKeywordAt(text, i, 'passwd')) {
          bestIndex = 2;
        } else if (bestIndex > 8 && _matchesKeywordAt(text, i, 'privatekey')) {
          bestIndex = 8;
        } else if (bestIndex > 9 && _matchesKeywordAt(text, i, 'private_key')) {
          bestIndex = 9;
        }
      case 0x73: // 's': secret(1)
        if (bestIndex > 1 && _matchesKeywordAt(text, i, 'secret')) {
          bestIndex = 1;
        }
      case 0x61: // 'a': api_key(3), apikey(4), auth(5)
        if (bestIndex > 3 && _matchesKeywordAt(text, i, 'api_key')) {
          bestIndex = 3;
        } else if (bestIndex > 4 && _matchesKeywordAt(text, i, 'apikey')) {
          bestIndex = 4;
        } else if (bestIndex > 5 && _matchesKeywordAt(text, i, 'auth')) {
          bestIndex = 5;
        }
      case 0x63: // 'c': credentials(6)
        if (bestIndex > 6 && _matchesKeywordAt(text, i, 'credentials')) {
          bestIndex = 6;
        }
      case 0x6D: // 'm': mysql_pwd(7)
        if (bestIndex > 7 && _matchesKeywordAt(text, i, 'mysql_pwd')) {
          bestIndex = 7;
        }
      case 0x74: // 't': token(10)
        if (bestIndex > 10 && _matchesKeywordAt(text, i, 'token')) {
          bestIndex = 10;
        }
    }
  }
  return bestIndex < _scrubberKeywords.length
      ? _scrubberKeywords[bestIndex]
      : null;
}

int _asciiLower(int unit) => (unit >= 0x41 && unit <= 0x5A) ? unit + 32 : unit;

bool _matchesKeywordAt(String text, int start, String keyword) {
  final kLen = keyword.length;
  if (start + kLen > text.length) return false;
  for (var j = 1; j < kLen; j++) {
    if (_asciiLower(text.codeUnitAt(start + j)) != keyword.codeUnitAt(j)) {
      return false;
    }
  }
  return true;
}

/// Linear scan for payment cards matching
/// `(^|[^0-9A-Za-z_])([0-9][0-9 -]*[0-9])(?=$|[^0-9A-Za-z_])` (including
/// backtracking when a trailing digit belongs to an identifier like `3rd`).
bool _containsPaymentCard(String text) {
  final len = text.length;
  final digits = <int>[];
  var i = 0;
  while (i < len) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x30 || unit > 0x39) {
      i++;
      continue;
    }
    if (i > 0 && _isAsciiIdentifier(text.codeUnitAt(i - 1))) {
      // Skip to the end of this identifier token.
      i++;
      while (i < len && _isAsciiIdentifier(text.codeUnitAt(i))) {
        i++;
      }
      continue;
    }

    digits.clear();
    var lastValidDigitCount = 0;
    var j = i;
    while (j < len) {
      final c = text.codeUnitAt(j);
      if (c >= 0x30 && c <= 0x39) {
        digits.add(c - 0x30);
        final next = (j + 1 < len) ? text.codeUnitAt(j + 1) : null;
        if (!_isAsciiIdentifier(next)) {
          lastValidDigitCount = digits.length;
        }
        j++;
      } else if (c == 0x20 || c == 0x2D) {
        j++;
      } else {
        break;
      }
    }

    if (lastValidDigitCount >= 13 &&
        _hasValidCardWindow(digits, lastValidDigitCount)) {
      return true;
    }
    i = j;
  }
  return false;
}

const List<int> _cardCandidateLengths = <int>[13, 14, 15, 16, 19];

bool _hasValidCardWindow(List<int> digits, int count) {
  for (var start = 0; start <= count - 13; start++) {
    final remaining = count - start;
    for (final subLen in _cardCandidateLengths) {
      if (subLen > remaining) break;
      if (_matchesCardNetwork(digits, start, subLen) &&
          _passesLuhn(digits, start, subLen)) {
        return true;
      }
    }
  }
  return false;
}

bool _matchesCardNetwork(List<int> d, int start, int len) {
  final d0 = d[start];
  final d1 = d[start + 1];
  final p2 = d0 * 10 + d1;

  if (d0 == 4) {
    // Visa: 4[0-9]{12}(?:[0-9]{3}){0,2}
    return len == 13 || len == 16 || len == 19;
  }
  if (len == 16) {
    // Mastercard: 51-55 or 2221-2720
    if (p2 >= 51 && p2 <= 55) return true;
    final p4 = p2 * 100 + d[start + 2] * 10 + d[start + 3];
    if (p4 >= 2221 && p4 <= 2720) return true;
    // Discover: 6011 or 65xx
    if (p4 == 6011 || p2 == 65) return true;
    // JCB 16-digit: 35xxx
    if (p2 == 35) return true;
    return false;
  }
  if (len == 15) {
    // Amex: 34 or 37
    if (p2 == 34 || p2 == 37) return true;
    // JCB 15-digit: 2131 or 1800
    final p4 = p2 * 100 + d[start + 2] * 10 + d[start + 3];
    return p4 == 2131 || p4 == 1800;
  }
  if (len == 14) {
    // Diners Club: 300-305, 36, 38 (matches sdk-specs and posthog-js)
    if (p2 == 36 || p2 == 38) return true;
    final p3 = p2 * 10 + d[start + 2];
    return p3 >= 300 && p3 <= 305;
  }
  return false;
}

bool _passesLuhn(List<int> digits, int start, int length) {
  var sum = 0;
  var doubleDigit = false;
  for (var i = start + length - 1; i >= start; i--) {
    var d = digits[i];
    if (doubleDigit) {
      d *= 2;
      if (d > 9) d -= 9;
    }
    sum += d;
    doubleDigit = !doubleDigit;
  }
  return sum % 10 == 0;
}

/// Linear scan for US SSNs matching
/// `(?!000|666)[0-9]{3}-?(?!00)[0-9]{2}-?(?!0000)[0-9]{4}` with digit and
/// identifier boundary guards.
bool _containsUsSsn(String text) {
  final len = text.length;
  for (var i = 0; i <= len - 9; i++) {
    final c0 = text.codeUnitAt(i);
    if (c0 < 0x30 || c0 > 0x39) continue;
    final prev = i > 0 ? text.codeUnitAt(i - 1) : null;
    if (_isAsciiDigit(prev)) continue;

    final c1 = text.codeUnitAt(i + 1);
    final c2 = text.codeUnitAt(i + 2);
    if (c1 < 0x30 || c1 > 0x39 || c2 < 0x30 || c2 > 0x39) continue;
    final area = (c0 - 0x30) * 100 + (c1 - 0x30) * 10 + (c2 - 0x30);
    if (area == 0 || area == 666) continue;

    var p = i + 3;
    if (p < len && text.codeUnitAt(p) == 0x2D) p++;
    if (p + 6 > len) continue;
    final g0 = text.codeUnitAt(p);
    final g1 = text.codeUnitAt(p + 1);
    if (g0 < 0x30 || g0 > 0x39 || g1 < 0x30 || g1 > 0x39) continue;
    if (g0 == 0x30 && g1 == 0x30) continue;
    p += 2;

    if (p < len && text.codeUnitAt(p) == 0x2D) p++;
    if (p + 4 > len) continue;
    final s0 = text.codeUnitAt(p);
    final s1 = text.codeUnitAt(p + 1);
    final s2 = text.codeUnitAt(p + 2);
    final s3 = text.codeUnitAt(p + 3);
    if (s0 < 0x30 ||
        s0 > 0x39 ||
        s1 < 0x30 ||
        s1 > 0x39 ||
        s2 < 0x30 ||
        s2 > 0x39 ||
        s3 < 0x30 ||
        s3 > 0x39) {
      continue;
    }
    if (s0 == 0x30 && s1 == 0x30 && s2 == 0x30 && s3 == 0x30) continue;
    p += 4;

    final next = p < len ? text.codeUnitAt(p) : null;
    if (_isAsciiDigit(next)) continue;
    if (_isAsciiIdentifier(prev) && _isAsciiIdentifier(next)) continue;
    return true;
  }
  return false;
}

bool _isAsciiDigit(int? unit) => unit != null && unit >= 0x30 && unit <= 0x39;

bool _isAsciiIdentifier(int? unit) {
  if (unit == null) return false;
  return (unit >= 0x30 && unit <= 0x39) ||
      (unit >= 0x41 && unit <= 0x5A) ||
      (unit >= 0x61 && unit <= 0x7A) ||
      unit == 0x5F;
}
