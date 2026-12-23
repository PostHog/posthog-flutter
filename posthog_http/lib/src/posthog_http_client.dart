import 'package:http/http.dart' as http;
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';

/// An [http.Client] that records each request into PostHog session replay.
///
/// Wraps [inner], or a new [http.Client] when [inner] is null.
///
/// When response body capture is disabled or ineligible, the recorded duration
/// ends when the response headers arrive. When response body capture is active
/// and the response is eligible, the stream is teed passively and the request
/// is recorded when the stream completes, errors, or is cancelled.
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

    PostHogNetworkCaptureSession? session;
    Map<String, List<String>>? reqHeaders;
    CapturedBodyPayload? reqBody;
    try {
      reqHeaders = _snapshotHeaders(request.headers);
      session = PostHogNetworkCaptureSession.start(
        // The fragment is never sent.
        url: request.url.removeFragment(),
        method: request.method,
        requestHeaders: reqHeaders,
      );
      if (session.shouldCaptureBodies) {
        if (request is http.Request) {
          reqBody = session.captureInMemoryRequestBody(
            data: request.bodyBytes,
            requestHeaders: reqHeaders,
            declaredContentLength: request.contentLength,
          );
        } else {
          // StreamedRequest, MultipartRequest, and other BaseRequest subtypes
          // are omitted in Step 1 without calling finalize().
          reqBody = session.captureInMemoryRequestBody(
            data: null,
            requestHeaders: reqHeaders,
            declaredContentLength: request.contentLength,
            isStreamed: true,
          );
        }
      }
    } catch (_) {}

    if (session == null) {
      return _inner.send(request);
    }

    final http.StreamedResponse response;
    try {
      response = await _inner.send(request);
    } catch (_) {
      _finishSafely(
        session,
        request: request,
        response: null,
        statusCode: null,
        includeTransferSize: true,
        requestHeaders: reqHeaders,
        requestBody: reqBody,
      );
      rethrow;
    }

    Map<String, List<String>>? resHeaders;
    try {
      resHeaders = _snapshotHeaders(response.headers);
    } catch (_) {}

    if (!session.shouldCaptureBodies) {
      _finishSafely(
        session,
        request: request,
        response: response,
        statusCode: response.statusCode,
        includeTransferSize: true,
        requestHeaders: reqHeaders,
        responseHeaders: resHeaders,
      );
      return response;
    }

    final BodyEligibility eligibility;
    try {
      eligibility = session.evaluateResponseBody(
        statusCode: response.statusCode,
        responseHeaders: resHeaders,
        declaredContentLength: response.contentLength,
        allowGzipResponse: true,
      );
    } catch (_) {
      _finishSafely(
        session,
        request: request,
        response: response,
        statusCode: response.statusCode,
        includeTransferSize: true,
        requestHeaders: reqHeaders,
        responseHeaders: resHeaders,
        requestBody: reqBody,
      );
      return response;
    }

    switch (eligibility.kind) {
      case BodyEligibilityKind.omit:
        _finishSafely(
          session,
          request: request,
          response: response,
          statusCode: response.statusCode,
          includeTransferSize: true,
          requestHeaders: reqHeaders,
          responseHeaders: resHeaders,
          requestBody: reqBody,
        );
        return response;
      case BodyEligibilityKind.placeholder:
        _finishSafely(
          session,
          request: request,
          response: response,
          statusCode: response.statusCode,
          includeTransferSize: true,
          requestHeaders: reqHeaders,
          responseHeaders: resHeaders,
          requestBody: reqBody,
          responseBody: CapturedBodyPayload.placeholder(
            eligibility.placeholder!,
          ),
        );
        return response;
      case BodyEligibilityKind.capture:
        final collector = BoundedByteCollector();
        final capturedSession = session;
        final teeStream = teeNetworkByteStream(
          response.stream,
          collector: collector,
          isCopyAllowed: capturedSession.isBodyCopyStillAllowed,
          onDone: (completed) {
            if (completed) {
              _finishSafely(
                capturedSession,
                request: request,
                response: response,
                statusCode: response.statusCode,
                includeTransferSize: true,
                requestHeaders: reqHeaders,
                responseHeaders: resHeaders,
                requestBody: reqBody,
                responseBody: collector.toPayload(charset: eligibility.charset),
              );
            } else {
              _finishSafely(
                capturedSession,
                request: request,
                response: response,
                statusCode: response.statusCode,
                includeTransferSize: false,
                requestHeaders: reqHeaders,
                responseHeaders: resHeaders,
                requestBody: reqBody,
              );
            }
          },
        );
        return http.StreamedResponse(
          http.ByteStream(teeStream),
          response.statusCode,
          contentLength: response.contentLength,
          request: response.request,
          headers: response.headers,
          isRedirect: response.isRedirect,
          persistentConnection: response.persistentConnection,
          reasonPhrase: response.reasonPhrase,
        );
    }
  }

  @override
  void close() => _inner.close();

  Map<String, List<String>>? _snapshotHeaders(Map<String, String> headers) {
    if (headers.isEmpty) return null;
    return <String, List<String>>{
      for (final entry in headers.entries) entry.key: <String>[entry.value],
    };
  }

  void _finishSafely(
    PostHogNetworkCaptureSession session, {
    required http.BaseRequest request,
    required http.StreamedResponse? response,
    required int? statusCode,
    required bool includeTransferSize,
    Map<String, List<String>>? requestHeaders,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? requestBody,
    CapturedBodyPayload? responseBody,
  }) {
    // Recording must never fail the request.
    try {
      session.finish(
        statusCode: statusCode,
        transferSize:
            includeTransferSize ? _transferSize(request, response) : null,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
        requestBody: requestBody,
        responseBody: responseBody,
      );
    } catch (_) {}
  }

  int? _transferSize(
    http.BaseRequest request,
    http.StreamedResponse? response,
  ) {
    final sent = request.contentLength;
    // A HEAD or 304 response can carry the length of a body it doesn't send.
    final noBody =
        request.method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
    final received = noBody ? 0 : response?.contentLength;
    if (sent == null && received == null) return null;
    return (sent ?? 0) + (received ?? 0);
  }
}
