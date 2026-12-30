/// A network request captured for session replay that can be inspected,
/// modified, or dropped by
/// [PostHogSessionReplayConfig.maskCapturedNetworkRequest].
///
/// Mandatory cleaning (URL credential and fragment removal, own-ingestion
/// filtering, sensitive header redaction, body eligibility, host deny list,
/// and the 1,000,000-byte size limit) has already been applied before this
/// object is passed to the callback and is not reapplied after it returns.
class PostHogCapturedNetworkRequest {
  /// The sanitized request URL (without userinfo or `#fragment`).
  String url;

  /// The HTTP method (for example `GET` or `POST`).
  String method;

  /// The HTTP response status code, or `null` when no response was received.
  int? statusCode;

  /// Redacted request headers with lower-case keys, or `null` when omitted.
  Map<String, String>? requestHeaders;

  /// Redacted response headers with lower-case keys, or `null` when omitted.
  Map<String, String>? responseHeaders;

  /// Captured request body text or placeholder marker, or `null` when omitted.
  String? requestBody;

  /// Captured response body text or placeholder marker, or `null` when omitted.
  String? responseBody;

  /// When the request started.
  DateTime startTime;

  /// Elapsed duration of the request.
  Duration duration;

  /// Transfer size in bytes, or `null` when unknown or omitted.
  int? transferSize;

  /// Creates a captured network request record.
  PostHogCapturedNetworkRequest({
    required this.url,
    required this.method,
    this.statusCode,
    this.requestHeaders,
    this.responseHeaders,
    this.requestBody,
    this.responseBody,
    required this.startTime,
    required this.duration,
    this.transferSize,
  });

  @override
  String toString() =>
      'PostHogCapturedNetworkRequest(url: $url, method: $method, '
      'statusCode: $statusCode, startTime: $startTime, '
      'duration: $duration, transferSize: $transferSize)';
}
