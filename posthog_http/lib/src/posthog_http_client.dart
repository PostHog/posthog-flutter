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
/// is recorded when the stream completes, errors, or is cancelled. An eligible
/// response that the app does not start to read before
/// [http.Abortable.abortTrigger] completes is recorded without its body, and one
/// that the app neither reads nor closes is not recorded. When [inner] reports a
/// relative final URL, the final host is unknown and the response body is not
/// recorded. `IOClient` does this after a relative redirect when `http` is older
/// than 1.7.0.
///
/// While response body capture is active, [send] returns an eligible response as
/// a new object. [http.BaseResponseWithUrl] and, outside web,
/// `IOStreamedResponse` are preserved. Other [http.StreamedResponse] subclasses
/// that a client returns are not, so do not downcast the response to them.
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
        transferSize: _transferSize(request, null),
        requestHeaders: reqHeaders,
        requestBody: reqBody,
      );
      rethrow;
    }

    int? statusCode;
    try {
      statusCode = response.statusCode;
    } catch (_) {}
    final transferSize = _transferSize(request, response);

    Map<String, List<String>>? resHeaders;
    if (session.shouldCaptureHeaders || session.shouldCaptureBodies) {
      try {
        resHeaders = _snapshotHeaders(response.headers);
      } catch (_) {}
    }
    // The body checks below need each value whole.
    final recordedResHeaders =
        session.shouldCaptureHeaders ? _splitListHeaders(resHeaders) : null;

    if (!session.shouldCaptureBodies) {
      _finishSafely(
        session,
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: reqHeaders,
        responseHeaders: recordedResHeaders,
      );
      return response;
    }

    final BodyEligibility eligibility;
    try {
      final finalUrl = switch (response) {
        http.BaseResponseWithUrl(:final url) => url,
        _ => null,
      };
      final evaluated = session.evaluateResponseBody(
        finalUrl: finalUrl,
        statusCode: response.statusCode,
        responseHeaders: resHeaders,
        declaredContentLength: response.contentLength,
        allowGzipResponse: true,
      );
      // A relative final URL from the inner client doesn't say which host
      // answered after redirects.
      final hostUnknown = finalUrl != null && finalUrl.host.isEmpty;
      eligibility = hostUnknown && evaluated.kind == BodyEligibilityKind.capture
          ? const BodyEligibility.omit()
          : evaluated;
    } catch (_) {
      // An unknown final host could be on the deny list, so omit the body.
      _finishSafely(
        session,
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: reqHeaders,
        responseHeaders: recordedResHeaders,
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
          responseHeaders: recordedResHeaders,
          requestBody: reqBody,
        );
        return response;
      case BodyEligibilityKind.placeholder:
        _finishSafely(
          session,
          statusCode: statusCode,
          transferSize: transferSize,
          requestHeaders: reqHeaders,
          responseHeaders: recordedResHeaders,
          requestBody: reqBody,
          responseBody: CapturedBodyPayload.placeholder(
            eligibility.placeholder!,
          ),
        );
        return response;
      case BodyEligibilityKind.capture:
        // Wrapping reads more getters and validates their values. The response
        // is still unlistened here, so it can be returned as it is.
        try {
          final collector = BoundedByteCollector(
            sniffUndecodedGzip: _hasGzipContentEncoding(resHeaders),
          );
          final capturedSession = session;
          final pending = _PendingBody();
          // Capture scalars only so `request` (and its bodyBytes) can be GC'd
          // while the response stream is open.
          final body = RecordedBodyStream(
            response.stream,
            session: capturedSession,
            collector: collector,
            charset: eligibility.charset,
            transferSize: transferSize,
            expectedBytes:
                unencodedContentLength(resHeaders, response.contentLength),
            record: ({required transferSize, required responseBody}) {
              pending.body = null;
              _finishSafely(
                capturedSession,
                statusCode: statusCode,
                transferSize: transferSize,
                requestHeaders: reqHeaders,
                responseHeaders: recordedResHeaders,
                requestBody: reqBody,
                responseBody: responseBody,
              );
            },
          );
          final wrapped = wrapStreamedResponse(
            response,
            body,
            onDetach: body.finishIncomplete,
          );
          if (request case http.Abortable(:final abortTrigger?)) {
            pending.body = body;
            abortTrigger.then(pending.onAbort, onError: pending.onAbort);
          }
          return wrapped;
        } catch (_) {
          _finishSafely(
            session,
            statusCode: statusCode,
            transferSize: transferSize,
            requestHeaders: reqHeaders,
            responseHeaders: recordedResHeaders,
            requestBody: reqBody,
          );
          return response;
        }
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

  // Lists of plain tokens. In other headers, a comma can be part of the value.
  static const _listHeaders = {
    'accept-ranges',
    'access-control-allow-headers',
    'access-control-allow-methods',
    'access-control-expose-headers',
    'allow',
    'cache-control',
    'content-encoding',
    'content-language',
    'vary',
    'via',
  };

  // package:http joins repeated headers with a bare comma.
  static Map<String, List<String>>? _splitListHeaders(
    Map<String, List<String>>? headers,
  ) =>
      headers?.map(
        (name, values) => MapEntry(
          name,
          _listHeaders.contains(name.toLowerCase()) &&
                  !values.single.contains('"')
              ? [for (final value in values.single.split(',')) value.trim()]
              : values,
        ),
      );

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

  // The getters can be overridden and throw, which must not reach the app.
  static int? _transferSize(
    http.BaseRequest request,
    http.StreamedResponse? response,
  ) {
    int? sent;
    try {
      sent = request.contentLength;
    } catch (_) {}
    int? received;
    try {
      // A HEAD or 304 response can carry the length of a body it doesn't send.
      final noBody =
          request.method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
      received = noBody ? 0 : response?.contentLength;
    } catch (_) {}
    if (sent == null && received == null) return null;
    return (sent ?? 0) + (received ?? 0);
  }
}

/// The body that an abort records if the app has not started to read it.
///
/// An abort trigger can outlive many requests, so its callbacks hold only this
/// object, which drops the body once the request is recorded.
class _PendingBody {
  RecordedBodyStream? body;

  void onAbort(Object? _) => body?.finishIfUnread();
}
