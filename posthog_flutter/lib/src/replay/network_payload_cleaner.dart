import 'dart:convert';
import 'dart:typed_data';

/// Maximum raw byte length of a single captured request or response body.
const int maxNetworkBodyBytes = 1000000;

/// Replacement marker emitted when an eligible, non-denied body exceeds
/// [maxNetworkBodyBytes].
const String bodyTooLargeMarker =
    '[SessionReplay] Body too large to record (> 1000000 bytes)';

/// Exact lower-case sensitive header names (13 entries, per mobile spec).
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

/// Case-insensitive sensitive header substrings (15 entries, per mobile spec).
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

/// Binary, protobuf, ConnectRPC, and gRPC content-type substrings (15 entries).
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

/// Host suffix deny list for body capture (16 entries).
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

/// Case-insensitive body scrubber keywords in exact precedence order (11 entries).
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
  '/api/conversations/v1/widget/',
];

final RegExp _cardCandidateRegex = RegExp(
  r'(^|[^0-9A-Za-z_])([0-9][0-9 -]*[0-9])(?=$|[^0-9A-Za-z_])',
);

final RegExp _cardNetworkRegex = RegExp(
  r'^(?:'
  r'4[0-9]{12}(?:[0-9]{3})?'
  r'|(?:5[1-5][0-9]{2}|222[1-9]|22[3-9][0-9]|2[3-6][0-9]{2}|27[01][0-9]|2720)[0-9]{12}'
  r'|6(?:011|5[0-9]{2})[0-9]{12}'
  r'|3[47][0-9]{13}'
  r'|3(?:0[0-5]|[68][0-9])[0-9]{11}'
  r'|(?:2131|1800|35[0-9]{3})[0-9]{11}'
  r')$',
);

final RegExp _ssnRegex = RegExp(
  r'(?!000|666)[0-9]{3}-?(?!00)[0-9]{2}-?(?!0000)[0-9]{4}',
);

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
    if (rawText != null && !isPlaceholder) return rawText.length;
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
  if (url.host.toLowerCase() != hostUri.host.toLowerCase()) return false;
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

/// Normalizes multi-value headers to lower-case keys, joins multi-value
/// entries with `', '`, and replaces sensitive header values with `'redacted'`.
Map<String, String>? cleanMultiValueHeaders(
  Map<String, List<String>>? headers,
) {
  if (headers == null || headers.isEmpty) return null;
  final grouped = <String, List<String>>{};
  for (final entry in headers.entries) {
    final lowerKey = entry.key.toLowerCase();
    final bucket = grouped.putIfAbsent(lowerKey, () => <String>[]);
    for (final value in entry.value) {
      bucket.add(value);
    }
  }
  if (grouped.isEmpty) return null;
  final cleaned = <String, String>{};
  for (final entry in grouped.entries) {
    if (isSensitiveHeaderName(entry.key)) {
      cleaned[entry.key] = 'redacted';
    } else {
      cleaned[entry.key] = entry.value.join(', ');
    }
  }
  return cleaned.isEmpty ? null : cleaned;
}

/// Normalizes single-value headers to lower-case keys, merges duplicate keys
/// of different casing with `', '`, and redacts sensitive headers.
Map<String, String>? cleanSingleValueHeaders(Map<String, String>? headers) {
  if (headers == null || headers.isEmpty) return null;
  final grouped = <String, List<String>>{};
  for (final entry in headers.entries) {
    grouped.putIfAbsent(entry.key.toLowerCase(), () => <String>[]).add(
          entry.value,
        );
  }
  return cleanMultiValueHeaders(grouped);
}

/// Converts a dynamic-valued header map (such as Dio's `RequestOptions.headers`)
/// into a normalized `Map<String, List<String>>`.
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
  final host = url.host.trim().toLowerCase();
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
/// 2. Host deny list -> [BodyEligibility.placeholder].
/// 3. Valid uncompressed `Content-Length > 1,000,000` -> [BodyEligibility.placeholder].
/// 4. Otherwise -> [BodyEligibility.capture].
BodyEligibility evaluateBodyEligibility({
  required Uri url,
  required String method,
  required bool isResponse,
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
  final denyMarker = hostDenyListMarker(url);
  if (denyMarker != null) {
    return BodyEligibility.placeholder(denyMarker);
  }

  // Step 3: declared uncompressed Content-Length > 1,000,000.
  if (!transparentlyDecompressed &&
      declaredContentLength != null &&
      declaredContentLength > maxNetworkBodyBytes) {
    return const BodyEligibility.placeholder(bodyTooLargeMarker);
  }

  // Step 4: eligible for bounded copy & strict decoding.
  return BodyEligibility.capture(charset: extractCharset(contentType));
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
({String? value, bool isPlaceholder}) cleanDirectTextBody({
  required String? body,
  required Uri url,
  required String method,
  required bool isResponse,
  int? statusCode,
  String? contentType,
  String? contentEncoding,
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
    contentEncoding: contentEncoding,
  );
  switch (eligibility.kind) {
    case BodyEligibilityKind.omit:
      return (value: null, isPlaceholder: false);
    case BodyEligibilityKind.placeholder:
      return (value: eligibility.placeholder, isPlaceholder: true);
    case BodyEligibilityKind.capture:
      // Fast pre-check: UTF-8 length is always >= UTF-16 code unit length when
      // every char is >= 1 byte; strictly verify with utf8ByteLength.
      if (body.length > maxNetworkBodyBytes ||
          utf8ByteLength(body) > maxNetworkBodyBytes) {
        return (value: bodyTooLargeMarker, isPlaceholder: true);
      }
      if (containsDisallowedControlChars(body)) {
        return (value: null, isPlaceholder: false);
      }
      return (value: body, isPlaceholder: false);
  }
}

/// Computes the exact UTF-8 byte length of [text] without allocating a full
/// byte buffer.
int utf8ByteLength(String text) {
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
  }
  return bytes;
}

/// Applies the default body-content scrubber (payment cards, US SSNs, and 11
/// case-insensitive keywords in exact list order).
///
/// Only runs when `maskCapturedNetworkRequest` is NOT supplied. Callers MUST
/// skip placeholder markers (Step 2 host-deny and Step 3 size-limit markers).
String scrubBodyContent(String body, {required bool isRequest}) {
  final direction = isRequest ? 'Request' : 'Response';

  if (_containsPaymentCard(body) || _containsUsSsn(body)) {
    return '[SessionRecording] $direction body redacted';
  }

  final lower = body.toLowerCase();
  for (final keyword in _scrubberKeywords) {
    if (lower.contains(keyword)) {
      return '[SessionRecording] $direction body redacted as might contain: $keyword';
    }
  }

  return body;
}

bool _containsPaymentCard(String text) {
  for (final match in _cardCandidateRegex.allMatches(text)) {
    final candidate = match.group(2);
    if (candidate == null) continue;
    final digitsOnly = _stripSpacesAndHyphens(candidate);
    final len = digitsOnly.length;
    if (len < 13) continue;
    for (var start = 0; start <= len - 13; start++) {
      final maxSubLen = (len - start) < 16 ? (len - start) : 16;
      for (var subLen = 13; subLen <= maxSubLen; subLen++) {
        final sub = digitsOnly.substring(start, start + subLen);
        if (_cardNetworkRegex.hasMatch(sub) && _passesLuhn(sub)) {
          return true;
        }
      }
    }
  }
  return false;
}

String _stripSpacesAndHyphens(String input) {
  final buf = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final c = input.codeUnitAt(i);
    if (c != 0x20 && c != 0x2D) {
      buf.writeCharCode(c);
    }
  }
  return buf.toString();
}

bool _passesLuhn(String digits) {
  var sum = 0;
  var doubleDigit = false;
  for (var i = digits.length - 1; i >= 0; i--) {
    var d = digits.codeUnitAt(i) - 0x30;
    if (d < 0 || d > 9) return false;
    if (doubleDigit) {
      d *= 2;
      if (d > 9) d -= 9;
    }
    sum += d;
    doubleDigit = !doubleDigit;
  }
  return sum % 10 == 0;
}

bool _containsUsSsn(String text) {
  final len = text.length;
  for (final match in _ssnRegex.allMatches(text)) {
    final prev = match.start > 0 ? text.codeUnitAt(match.start - 1) : null;
    final next = match.end < len ? text.codeUnitAt(match.end) : null;
    if (_isAsciiDigit(prev) || _isAsciiDigit(next)) {
      continue;
    }
    if (_isAsciiIdentifier(prev) && _isAsciiIdentifier(next)) {
      continue;
    }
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
