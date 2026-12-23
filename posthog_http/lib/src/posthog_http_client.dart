import 'package:http/http.dart' as http;
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';

import 'wrapped_streamed_response_stub.dart'
    if (dart.library.io) 'wrapped_streamed_response_io.dart';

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
        statusCode: null,
        transferSize:
            _transferSize(request.method, request.contentLength, null),
        requestHeaders: reqHeaders,
        requestBody: reqBody,
      );
      rethrow;
    }

    final statusCode = response.statusCode;
    final transferSize = _transferSize(
      request.method,
      request.contentLength,
      response,
    );

    Map<String, List<String>>? resHeaders;
    if (session.shouldCaptureHeaders || session.shouldCaptureBodies) {
      try {
        resHeaders = _snapshotHeaders(response.headers);
      } catch (_) {}
    }

    if (!session.shouldCaptureBodies) {
      _finishSafely(
        session,
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: reqHeaders,
        responseHeaders: resHeaders,
      );
      return response;
    }

    final BodyEligibility eligibility;
    try {
      eligibility = session.evaluateResponseBody(
        statusCode: statusCode,
        responseHeaders: resHeaders,
        declaredContentLength: response.contentLength,
        allowGzipResponse: true,
      );
    } catch (_) {
      _finishSafely(
        session,
        statusCode: statusCode,
        transferSize: transferSize,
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
          statusCode: statusCode,
          transferSize: transferSize,
          requestHeaders: reqHeaders,
          responseHeaders: resHeaders,
          requestBody: reqBody,
        );
        return response;
      case BodyEligibilityKind.placeholder:
        _finishSafely(
          session,
          statusCode: statusCode,
          transferSize: transferSize,
          requestHeaders: reqHeaders,
          responseHeaders: resHeaders,
          requestBody: reqBody,
          responseBody: CapturedBodyPayload.placeholder(
            eligibility.placeholder!,
          ),
        );
        return response;
      case BodyEligibilityKind.capture:
        final collector = BoundedByteCollector(
          sniffUndecodedGzip: _hasGzipContentEncoding(resHeaders),
        );
        final capturedSession = session;
        final charset = eligibility.charset;
        var finished = false;
        void finishOnce(bool completed) {
          if (finished) return;
          finished = true;
          if (!completed) {
            collector.discard();
          }
          _finishSafely(
            capturedSession,
            statusCode: statusCode,
            transferSize: completed ? transferSize : null,
            requestHeaders: reqHeaders,
            responseHeaders: resHeaders,
            requestBody: reqBody,
            responseBody:
                completed ? collector.toPayload(charset: charset) : null,
          );
        }

        // Capture scalars only so `request` (and its bodyBytes) can be GC'd
        // while the response stream is open.
        final teeStream = teeNetworkByteStream(
          response.stream,
          collector: collector,
          isCopyAllowed: capturedSession.isBodyCopyStillAllowed,
          onDone: finishOnce,
        );
        return wrapStreamedResponse(
          response,
          teeStream,
          onDetach: () => finishOnce(false),
        );
    }
  }

  @override
  void close() => _inner.close();

  static Map<String, List<String>>? _snapshotHeaders(
    Map<String, String> headers,
  ) {
    if (headers.isEmpty) return null;
    return <String, List<String>>{
      for (final entry in headers.entries) entry.key: <String>[entry.value],
    };
  }

  static bool _hasGzipContentEncoding(Map<String, List<String>>? headers) {
    for (final value in headerValues(headers, 'content-encoding')) {
      for (final part in value.split(',')) {
        if (part.trim().toLowerCase() == 'gzip') return true;
      }
    }
    return false;
  }

  static void _finishSafely(
    PostHogNetworkCaptureSession session, {
    required int? statusCode,
    required int? transferSize,
    Map<String, List<String>>? requestHeaders,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? requestBody,
    CapturedBodyPayload? responseBody,
  }) {
    // Recording must never fail the request.
    try {
      session.finish(
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
        requestBody: requestBody,
        responseBody: responseBody,
      );
    } catch (_) {}
  }

  static int? _transferSize(
    String method,
    int? sent,
    http.StreamedResponse? response,
  ) {
    // A HEAD or 304 response can carry the length of a body it doesn't send.
    final noBody =
        method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
    final received = noBody ? 0 : response?.contentLength;
    if (sent == null && received == null) return null;
    return (sent ?? 0) + (received ?? 0);
  }
}
