import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';

/// Records this [Dio]'s requests into PostHog session replay.
extension PostHogDio on Dio {
  /// Records each request this [Dio] sends into PostHog session replay, so it
  /// shows up in the Network tab of a recording.
  ///
  /// Wraps the current [Dio.httpClientAdapter]. Call it last, after you set
  /// [Dio.httpClientAdapter] or configure it, for example for certificate
  /// pinning or a proxy. After this call, casting [Dio.httpClientAdapter] to
  /// a concrete adapter such as `IOHttpClientAdapter` or
  /// `BrowserHttpClientAdapter` throws, and replacing it stops the recording.
  /// Calling it again does nothing.
  ///
  /// The recorded duration ends when the response headers arrive, or when the
  /// response body finishes, closes, cancels, or fails if response body capture
  /// is active for an eligible response. A response is recorded without its
  /// body when Dio rejects it without reading it, for example with
  /// [BaseOptions.receiveDataWhenStatusError] off, or when the request is
  /// cancelled before anything reads the body. While response body capture is
  /// active, an eligible response that the app neither reads nor closes is not
  /// recorded. URLs are recorded with their query strings, without credentials
  /// and fragments.
  ///
  /// Android and iOS only. On other platforms nothing is recorded, but the
  /// adapter is still wrapped. Session replay and the "Capture network requests"
  /// setting of your project must be enabled.
  ///
  /// On every platform, requests to the hosts in
  /// [PostHogConfig.tracingHeaders] also get PostHog tracing headers.
  void addPostHog() {
    final adapter = httpClientAdapter;
    if (adapter is _PostHogAdapter) return;
    httpClientAdapter = _PostHogAdapter(adapter);
  }
}

class _PostHogAdapter implements HttpClientAdapter {
  _PostHogAdapter(this._inner);

  final HttpClientAdapter _inner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final requestOptions = _withTracingHeaders(
      options,
      await Posthog().getTracingHeaders(options.uri),
    );
    final reqHeaders = _safeNormalizeHeaders(requestOptions.headers);
    final sentLength = parseContentLengthValues(
      headerValues(reqHeaders, Headers.contentLengthHeader),
    );
    final session = PostHogNetworkCaptureSession.start(
      url: options.uri,
      method: options.method,
      requestHeaders: reqHeaders,
    );
    final pending = _PendingRecord(
      sentLength: sentLength,
      method: options.method,
      requestHeaders: reqHeaders,
      requestBody: null,
      session: session,
    );
    final effectiveRequestStream = session.shouldCaptureBodies
        ? _prepareRequestBodyCapture(
            session: session,
            pending: pending,
            options: options,
            requestHeaders: reqHeaders,
            declaredContentLength: sentLength,
            requestStream: requestStream,
          )
        : requestStream;
    _recordOnCancel(cancelFuture, pending);
    final ResponseBody response;
    try {
      response = await _inner.fetch(
        requestOptions,
        effectiveRequestStream,
        cancelFuture,
      );
    } catch (error, stackTrace) {
      pending.recordError();
      final restored = _restoreRequestOptions(error, requestOptions, options);
      if (!identical(restored, error)) {
        Error.throwWithStackTrace(restored, stackTrace);
      }
      rethrow;
    }
    if (!identical(requestOptions, options)) {
      // On Dio <5.4.1 (and third-party adapters that fail the body stream),
      // stream errors carry the options passed to fetch.
      response.stream = response.stream.transform(
        StreamTransformer<Uint8List, Uint8List>.fromHandlers(
          handleError: (error, stackTrace, sink) => sink.addError(
            _restoreRequestOptions(error, requestOptions, options),
            stackTrace,
          ),
        ),
      );
    }
    pending.recordResponse(response);
    _observeStatusValidation(options, pending);
    return response;
  }

  static Map<String, List<String>> _safeNormalizeHeaders(
    Map<String, Object?> headers,
  ) {
    try {
      return normalizeObjectHeaders(headers);
    } catch (_) {
      return const {};
    }
  }

  static Stream<Uint8List>? _prepareRequestBodyCapture({
    required PostHogNetworkCaptureSession session,
    required _PendingRecord pending,
    required RequestOptions options,
    required Map<String, List<String>> requestHeaders,
    required int? declaredContentLength,
    required Stream<Uint8List>? requestStream,
  }) {
    try {
      final data = options.data;
      // Streamed requests and FormData (which Dio sends as multipart/form-data)
      // are excluded in Step 1 without wrapping or touching the stream.
      if (data is Stream<Object?> || data is FormData) {
        return requestStream;
      }
      if (requestStream != null) {
        final effectiveHeaders =
            _headersWithOptionContentType(requestHeaders, options.contentType);
        final eligibility = session.evaluateRequestBody(
          hasBody: true,
          requestHeaders: effectiveHeaders,
          declaredContentLength: declaredContentLength,
        );
        switch (eligibility.kind) {
          case BodyEligibilityKind.omit:
            return requestStream;
          case BodyEligibilityKind.placeholder:
            pending.setRequestBody(
              CapturedBodyPayload.placeholder(eligibility.placeholder!),
            );
            return requestStream;
          case BodyEligibilityKind.capture:
            return _RecordedRequestStream(
              requestStream,
              session: session,
              charset: eligibility.charset,
              setBody: pending.setRequestBody,
            );
        }
      }
      if (data != null && options.requestEncoder == null) {
        pending.setRequestBody(
          _captureInMemoryRequestBody(
            session,
            options,
            requestHeaders,
            declaredContentLength,
          ),
        );
      }
      return requestStream;
    } catch (_) {
      return requestStream;
    }
  }

  static CapturedBodyPayload? _captureInMemoryRequestBody(
    PostHogNetworkCaptureSession session,
    RequestOptions options,
    Map<String, List<String>> requestHeaders,
    int? declaredContentLength,
  ) {
    try {
      final data = options.data;
      if (data == null) return null;
      final effectiveHeaders =
          _headersWithOptionContentType(requestHeaders, options.contentType);
      if (data is Map<String, Object?> &&
          _isFormUrlEncoded(requestHeaders, options.contentType)) {
        // Avoid URL-encoding unless Steps 1-3 actually allow capturing.
        final eligibility = session.evaluateRequestBody(
          hasBody: true,
          requestHeaders: effectiveHeaders,
          declaredContentLength: declaredContentLength,
        );
        return switch (eligibility.kind) {
          BodyEligibilityKind.omit => null,
          BodyEligibilityKind.placeholder =>
            CapturedBodyPayload.placeholder(eligibility.placeholder!),
          BodyEligibilityKind.capture => session.captureInMemoryRequestBody(
              data: Transformer.urlEncodeMap(data, options.listFormat),
              requestHeaders: effectiveHeaders,
              declaredContentLength: declaredContentLength,
            ),
        };
      }
      return session.captureInMemoryRequestBody(
        data: data,
        requestHeaders: effectiveHeaders,
        declaredContentLength: declaredContentLength,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _isFormUrlEncoded(
    Map<String, List<String>> requestHeaders,
    String? optionContentType,
  ) {
    final headerContentType =
        firstHeaderValue(requestHeaders, Headers.contentTypeHeader);
    final effective =
        (headerContentType != null && headerContentType.isNotEmpty)
            ? headerContentType
            : optionContentType;
    return effective != null &&
        effective.toLowerCase().contains(Headers.formUrlEncodedContentType);
  }

  static Map<String, List<String>> _headersWithOptionContentType(
    Map<String, List<String>> requestHeaders,
    String? optionContentType,
  ) {
    final headerContentType =
        firstHeaderValue(requestHeaders, Headers.contentTypeHeader);
    if ((headerContentType != null && headerContentType.isNotEmpty) ||
        optionContentType == null ||
        optionContentType.isEmpty) {
      return requestHeaders;
    }
    return {
      ...requestHeaders,
      Headers.contentTypeHeader: <String>[optionContentType],
    };
  }

  // Inner adapters attach the options they received to DioExceptions; swap back
  // so retries don't inherit injected headers.
  static Object _restoreRequestOptions(
    Object error,
    RequestOptions requestOptions,
    RequestOptions options,
  ) {
    if (error is DioException &&
        !identical(requestOptions, options) &&
        identical(error.requestOptions, requestOptions)) {
      return error.copyWith(requestOptions: options);
    }
    return error;
  }

  static RequestOptions _withTracingHeaders(
    RequestOptions options,
    Map<String, String> tracingHeaders,
  ) {
    if (tracingHeaders.isEmpty) return options;
    try {
      // copyWith wraps headers in a new case-insensitive map, so addAll
      // replaces stale tracing headers regardless of casing without mutating
      // options.headers.
      final copy = options.copyWith(
        headers: Map<String, Object?>.of(options.headers),
        extra: options.extra,
        queryParameters: options.queryParameters,
      );
      copy.headers.addAll(tracingHeaders);
      return copy;
    } catch (_) {
      return options;
    }
  }

  // On Dio 5.2.0 the inner fetch can stay pending after a cancel. The listener
  // stays on the CancelToken, which can outlive many requests, so it holds
  // only the pending record, which drops request references once recorded.
  static void _recordOnCancel(
    Future<void>? cancelFuture,
    _PendingRecord pending,
  ) {
    cancelFuture?.then(
      (_) => pending.recordCancel(),
      onError: (Object _) {},
    );
  }

  // Dio never reads the body of a response it rejects when
  // receiveDataWhenStatusError is off, or when validateStatus throws, so the
  // stream can't finish the record. Observing Dio's own validateStatus call
  // avoids running user code a second time.
  static void _observeStatusValidation(
    RequestOptions options,
    _PendingRecord pending,
  ) {
    if (!pending.isAwaitingStream) return;
    final validateStatus = options.validateStatus;
    late final ValidateStatus observer;
    observer = (status) {
      if (identical(options.validateStatus, observer)) {
        options.validateStatus = validateStatus;
      }
      var readsBody = false;
      try {
        final isValid = validateStatus(status);
        readsBody = isValid || options.receiveDataWhenStatusError;
        return isValid;
      } finally {
        if (!readsBody) pending.recordUnreadResponse();
      }
    };
    options.validateStatus = observer;
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

/// A request body that is copied while the inner adapter reads it.
///
/// An adapter can send the same stream again, for example on a retry, so each
/// listener gets its own copy and the one that completes last is recorded.
class _RecordedRequestStream extends Stream<Uint8List> {
  _RecordedRequestStream(
    this._source, {
    required PostHogNetworkCaptureSession session,
    required String? charset,
    required void Function(CapturedBodyPayload? body) setBody,
  })  : _session = session,
        _charset = charset,
        _setBody = setBody;

  final Stream<Uint8List> _source;
  final PostHogNetworkCaptureSession _session;
  final String? _charset;
  final void Function(CapturedBodyPayload? body) _setBody;

  @override
  bool get isBroadcast => _source.isBroadcast;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final collector = BoundedByteCollector();
    return teeNetworkUint8ListStream(
      _source,
      collector: collector,
      isCopyAllowed: _session.isBodyCopyStillAllowed,
      onDone: (completed) {
        if (completed) {
          _setBody(
            _session.isBodyCopyStillAllowed()
                ? collector.toPayload(charset: _charset)
                : null,
          );
        }
      },
    ).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class _PendingRecord {
  _PendingRecord({
    required int? sentLength,
    required String method,
    required Map<String, List<String>> requestHeaders,
    required CapturedBodyPayload? requestBody,
    required PostHogNetworkCaptureSession session,
  })  : _sentLength = sentLength,
        _method = method,
        _requestHeaders = requestHeaders,
        _requestBody = requestBody,
        _session = session;

  final int? _sentLength;
  final String _method;
  Map<String, List<String>>? _requestHeaders;
  CapturedBodyPayload? _requestBody;
  final PostHogNetworkCaptureSession _session;
  bool _done = false;
  RecordedBodyStream? _responseBody;

  bool get isAwaitingStream => _responseBody != null;

  void setRequestBody(CapturedBodyPayload? body) {
    if (_done) return;
    _requestBody = body;
  }

  void recordCancel() {
    if (_done) return;
    if (isAwaitingStream) {
      // A body being read is recorded when its stream ends.
      recordUnreadResponse();
      return;
    }
    _done = true;
    _finish(
      statusCode: null,
      transferSize: _sentLength,
    );
  }

  void recordError() {
    if (_done) return;
    _done = true;
    _finish(
      statusCode: null,
      transferSize: _sentLength,
    );
  }

  void recordUnreadResponse() => _responseBody?.finishIfUnread();

  void recordResponse(ResponseBody response) {
    if (_done) return;
    // Recording must never fail or delay the request.
    try {
      final responseHeaders = _session.shouldCaptureHeaders
          ? _copyHeaders(response.headers)
          : response.headers;
      final receivedLength = _receivedLength(_method, response);
      final transferSize = _combineLengths(_sentLength, receivedLength);

      if (_session.shouldCaptureBodies) {
        final eligibility =
            _evaluateResponseBody(response, responseHeaders, receivedLength);
        switch (eligibility.kind) {
          case BodyEligibilityKind.omit:
            _done = true;
            _finish(
              statusCode: response.statusCode,
              transferSize: transferSize,
              responseHeaders: responseHeaders,
            );
          case BodyEligibilityKind.placeholder:
            _done = true;
            _finish(
              statusCode: response.statusCode,
              transferSize: transferSize,
              responseHeaders: responseHeaders,
              responseBody:
                  CapturedBodyPayload.placeholder(eligibility.placeholder!),
            );
          case BodyEligibilityKind.capture:
            final collector = BoundedByteCollector(
              sniffUndecodedGzip: _hasGzipContentEncoding(responseHeaders),
            );
            final statusCode = response.statusCode;
            final body = _responseBody = RecordedBodyStream(
              response.stream,
              session: _session,
              collector: collector,
              charset: eligibility.charset,
              transferSize: transferSize,
              expectedBytes:
                  unencodedContentLength(responseHeaders, receivedLength),
              record: ({required transferSize, required responseBody}) {
                _done = true;
                _finish(
                  statusCode: statusCode,
                  transferSize: transferSize,
                  responseHeaders: responseHeaders,
                  responseBody: responseBody,
                );
              },
            );
            // Chunks pass through unchanged, so each one is still a Uint8List.
            response.stream = body.cast<Uint8List>();
        }
        return;
      }

      _done = true;
      _finish(
        statusCode: response.statusCode,
        transferSize: transferSize,
        responseHeaders: responseHeaders,
      );
    } catch (_) {
      _responseBody?.finishIncomplete();
      _done = true;
      _requestHeaders = null;
      _requestBody = null;
    }
  }

  BodyEligibility _evaluateResponseBody(
    ResponseBody response,
    Map<String, List<String>> responseHeaders,
    int? receivedLength,
  ) {
    try {
      final redirects = response.redirects ?? const <RedirectRecord>[];
      return _session.evaluateResponseBody(
        finalUrl:
            resolveRedirects(_session.url, redirects.map((r) => r.location)),
        statusCode: response.statusCode,
        responseHeaders: responseHeaders,
        declaredContentLength: receivedLength,
        allowGzipResponse: true,
      );
    } catch (_) {
      // An unknown final host could be on the deny list, so omit the body.
      return const BodyEligibility.omit();
    }
  }

  void _finish({
    required int? statusCode,
    required int? transferSize,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? responseBody,
  }) {
    final requestHeaders = _requestHeaders;
    final requestBody = _requestBody;
    _requestHeaders = null;
    _requestBody = null;
    _responseBody = null;
    try {
      _session.finish(
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
        requestBody: requestBody,
        responseBody: responseBody,
      );
    } catch (_) {}
  }
}

Map<String, List<String>> _copyHeaders(Map<String, List<String>> headers) => {
      for (final entry in headers.entries)
        entry.key: List<String>.of(entry.value),
    };

bool _hasGzipContentEncoding(Map<String, List<String>>? headers) {
  for (final value in headerValues(headers, 'content-encoding')) {
    for (final part in value.split(',')) {
      if (part.trim().toLowerCase() == 'gzip') return true;
    }
  }
  return false;
}

int? _combineLengths(int? sent, int? received) {
  if (sent == null && received == null) return null;
  return (sent ?? 0) + (received ?? 0);
}

int? _receivedLength(String method, ResponseBody response) {
  // A HEAD or 304 response can carry the length of a body it doesn't send.
  if (method.toUpperCase() == 'HEAD' || response.statusCode == 304) {
    return 0;
  }
  return parseContentLengthValues(
    headerValues(response.headers, Headers.contentLengthHeader),
  );
}
