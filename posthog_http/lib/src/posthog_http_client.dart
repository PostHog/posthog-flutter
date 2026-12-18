import 'package:http/http.dart' as http;
import 'package:posthog_flutter/posthog_flutter.dart';

/// An [http.Client] that records each request into PostHog session replay.
///
/// Wraps [inner], or a new [http.Client] when [inner] is null. The recorded
/// duration ends when the response headers arrive.
///
/// Requests to the hosts in [PostHogConfig.tracingHeaders] also get PostHog
/// tracing headers.
class PostHogHttpClient extends http.BaseClient {
  PostHogHttpClient({http.Client? inner}) : _inner = inner ?? http.Client();

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // The header map ignores case, so this replaces stale tracing headers.
    // A request with read-only headers is sent without them.
    try {
      request.headers.addAll(await Posthog().getTracingHeaders(request.url));
    } catch (_) {}
    final startTime = DateTime.now();
    final stopwatch = Stopwatch()..start();
    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (_) {
      _record(request, null, startTime, stopwatch.elapsed);
      rethrow;
    }
    _record(request, response, startTime, stopwatch.elapsed);
    return response;
  }

  @override
  void close() => _inner.close();

  void _record(
    http.BaseRequest request,
    http.StreamedResponse? response,
    DateTime startTime,
    Duration duration,
  ) {
    // Recording must never fail the request.
    try {
      Posthog().captureNetworkRequest(
        // The fragment is never sent.
        url: request.url.removeFragment(),
        method: request.method,
        statusCode: response?.statusCode,
        startTime: startTime,
        duration: duration,
        transferSize: _transferSize(request, response),
      );
    } catch (_) {}
  }

  int? _transferSize(
      http.BaseRequest request, http.StreamedResponse? response) {
    final sent = request.contentLength;
    // A HEAD or 304 response can carry the length of a body it doesn't send.
    final noBody =
        request.method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
    final received = noBody ? 0 : response?.contentLength;
    if (sent == null && received == null) return null;
    return (sent ?? 0) + (received ?? 0);
  }
}
