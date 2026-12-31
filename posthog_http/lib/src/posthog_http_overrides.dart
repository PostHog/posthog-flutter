import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';

/// Records every `dart:io` [HttpClient] request into PostHog session replay.
///
/// Call [install] once at startup. Requests made through `package:http` and
/// Dio with their default clients, `Image.network`, `NetworkAssetBundle`, and
/// other Dart packages that use [HttpClient] are recorded.
/// Each sample holds the URL with its query string and without credentials or
/// fragments, the method, the status code, the start time, the duration until
/// the response headers arrive (or until the response body finishes, closes,
/// cancels, or fails when body capture is active for an eligible response), and
/// the transfer size when the content lengths are known.
/// When [PostHogSessionReplayConfig.captureNetworkHeaders] or
/// [PostHogSessionReplayConfig.captureNetworkBodies] and the project settings
/// named in its docs are enabled, it also holds the request and response headers
/// or the eligible bodies.
///
/// While response body capture is active, an eligible response that the app does
/// not start to read before [HttpClientRequest.abort] is recorded without its
/// body, and one that the app neither reads nor closes is not recorded.
///
/// Requests to the hosts in [PostHogConfig.tracingHeaders] also get PostHog
/// tracing headers.
///
/// Limits:
/// * Does nothing on web.
/// * Does not see requests made by native code, nor clients that do not use
///   [HttpClient], such as `cupertino_http`, `cronet_http`, Dio's native or
///   HTTP/2 adapters, and gRPC.
/// * Records in the main isolate only. Requests made in other isolates are not
///   recorded, even when [install] runs there.
/// * Does not record clients created before [install].
/// * An [HttpOverrides] that the app sets after [install] replaces this one.
/// * [install] sets the global override only. Inside an
///   [HttpOverrides.runZoned] zone created before [install], one that sets its
///   own `createHttpClient`, or an [HttpOverrides.runWithHttpOverrides] zone,
///   requests are not recorded.
/// * Redirects followed by hand with [HttpClientResponse.redirect] record only
///   the first request.
/// * Does not record multipart request bodies, nor ones sent with
///   [HttpClientRequest.addStream] without a `Content-Length`. A stream with a
///   `Content-Length`, such as a text file sent with `File.openRead()`, looks
///   the same as an in-memory body, so its text is recorded, up to the size
///   limit in [PostHogSessionReplayConfig.captureNetworkBodies].
/// * When a connection fails to open, a WebSocket whose URL has a non-empty
///   fragment is recorded as a GET, and a GET made with
///   [HttpClient.openUrl] whose URL ends in an empty `#` is not recorded.
///
/// Use this hook or a client adapter such as `PostHogHttpClient`, not both:
/// with both, a request is recorded twice. The exception is an adapter over a
/// native client, such as `cupertino_http` or `cronet_http`, which this hook
/// cannot see.
abstract final class PostHogHttpOverrides {
  PostHogHttpOverrides._();

  /// Installs the hook.
  ///
  /// Call it in the main isolate, after any global [HttpOverrides] of your own
  /// and before any HTTP client is created. Calling it again does nothing.
  static void install() {
    // HttpOverrides.current prefers a zone override, which must not outlive its
    // zone as the global one.
    final current = Zone.root.run(() => HttpOverrides.current);
    if (current is _PostHogHttpOverrides) return;
    HttpOverrides.global = _PostHogHttpOverrides(current);
  }
}

class _PostHogHttpOverrides extends HttpOverrides {
  _PostHogHttpOverrides(this._previous);

  final HttpOverrides? _previous;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final previous = _previous;
    final inner = previous != null
        ? previous.createHttpClient(context)
        : super.createHttpClient(context);
    if (inner is _RecordingHttpClient) return inner;
    return _RecordingHttpClient(inner);
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    final previous = _previous;
    return previous != null
        ? previous.findProxyFromEnvironment(url, environment)
        : super.findProxyFromEnvironment(url, environment);
  }
}

class _RecordingHttpClient implements HttpClient {
  _RecordingHttpClient(this._inner);

  final HttpClient _inner;

  Future<HttpClientRequest> _track(
    String method,
    Uri Function() url,
    Future<HttpClientRequest> Function() open, {
    bool isWebSocketConnect = false,
  }) {
    PostHogNetworkCaptureSession? session;
    try {
      session = PostHogNetworkCaptureSession.start(
        // dart:io drops the fragment before it opens the request.
        url: url().removeFragment(),
        method: method,
      );
    } catch (_) {}
    final sample = _Sample(session);
    // A WebSocket that fails to open never gets the Upgrade header that marks
    // it, so it has to be told apart by its URL.
    void recordFailedOpen() {
      if (!isWebSocketConnect) sample.record(_failedOpen(method, url));
    }

    final Future<HttpClientRequest> opened;
    try {
      opened = open();
    } catch (_) {
      recordFailedOpen();
      rethrow;
    }
    // Runs during the connect, so it adds nothing to the recorded duration.
    // After open() succeeds, url() can't throw.
    final tracingHeaders = Posthog().getTracingHeaders(url());
    return opened.then(
      (request) async => _RecordingHttpClientRequest(
        request,
        sample,
        await tracingHeaders,
      ),
      onError: (Object error, StackTrace stackTrace) {
        recordFailedOpen();
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }

  // dart:io drops the fragment before it opens the request.
  _Fields Function() _failedOpen(String method, Uri Function() url) => () => (
        url: url().removeFragment(),
        method: method,
        statusCode: null,
        transferSize: null,
        requestHeaders: null,
        responseHeaders: null,
        requestBody: null,
        responseBody: null,
      );

  Future<HttpClientRequest> _trackHost(
    String method,
    String host,
    int port,
    String path,
    Future<HttpClientRequest> Function() open,
  ) =>
      _track(method, () => _hostUri(host, port, path), open);

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) =>
      _trackHost(
        method,
        host,
        port,
        path,
        () => _inner.open(method, host, port, path),
      );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => _track(
        method,
        () => url,
        () => _inner.openUrl(method, url),
        // WebSocket.connect always passes a fragment, empty when the ws URL
        // has none. A ws URL with a non-empty fragment is still recorded, and
        // another GET whose URL ends in an empty '#' is not.
        isWebSocketConnect:
            method == 'GET' && url.hasFragment && url.fragment.isEmpty,
      );

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      _trackHost('GET', host, port, path, () => _inner.get(host, port, path));

  @override
  Future<HttpClientRequest> getUrl(Uri url) =>
      _track('GET', () => url, () => _inner.getUrl(url));

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      _trackHost('POST', host, port, path, () => _inner.post(host, port, path));

  @override
  Future<HttpClientRequest> postUrl(Uri url) =>
      _track('POST', () => url, () => _inner.postUrl(url));

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      _trackHost('PUT', host, port, path, () => _inner.put(host, port, path));

  @override
  Future<HttpClientRequest> putUrl(Uri url) =>
      _track('PUT', () => url, () => _inner.putUrl(url));

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      _trackHost(
        'DELETE',
        host,
        port,
        path,
        () => _inner.delete(host, port, path),
      );

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) =>
      _track('DELETE', () => url, () => _inner.deleteUrl(url));

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      _trackHost(
        'PATCH',
        host,
        port,
        path,
        () => _inner.patch(host, port, path),
      );

  @override
  Future<HttpClientRequest> patchUrl(Uri url) =>
      _track('PATCH', () => url, () => _inner.patchUrl(url));

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      _trackHost('HEAD', host, port, path, () => _inner.head(host, port, path));

  @override
  Future<HttpClientRequest> headUrl(Uri url) =>
      _track('HEAD', () => url, () => _inner.headUrl(url));

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) =>
      _inner.authenticate = f;

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) =>
      _inner.addCredentials(url, realm, credentials);

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )? f,
  ) =>
      _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
        f,
  ) =>
      _inner.authenticateProxy = f;

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) =>
      _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) =>
      _inner.badCertificateCallback = callback;

  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

// Mirrors how HttpClient.open builds its URL, so a failed open records the
// URL the request would have used.
Uri _hostUri(String host, int port, String path) {
  var fragmentStart = path.length;
  var queryStart = path.length;
  for (var i = path.length - 1; i >= 0; i--) {
    final char = path[i];
    if (char == '#') {
      fragmentStart = i;
      queryStart = i;
    } else if (char == '?') {
      queryStart = i;
    }
  }
  String? query;
  if (queryStart < fragmentStart) {
    query = path.substring(queryStart + 1, fragmentStart);
    path = path.substring(0, queryStart);
  }
  return Uri(scheme: 'http', host: host, port: port, path: path, query: query);
}

typedef _Fields = ({
  Uri url,
  String method,
  int? statusCode,
  int? transferSize,
  Map<String, List<String>>? requestHeaders,
  Map<String, List<String>>? responseHeaders,
  CapturedBodyPayload? requestBody,
  CapturedBodyPayload? responseBody,
});

typedef _RequestSnapshot = ({
  Uri url,
  String method,
  int contentLength,
  Map<String, List<String>>? headers,
  CapturedBodyPayload? body,
});

Map<String, List<String>>? _snapshotHttpHeaders(HttpHeaders headers) {
  final result = <String, List<String>>{};
  headers.forEach((name, values) {
    result[name] = List<String>.of(values);
  });
  return result.isEmpty ? null : result;
}

class _Sample {
  _Sample(this.session);

  final PostHogNetworkCaptureSession? session;
  bool _recorded = false;

  void record(_Fields Function() fields) {
    if (_recorded) return;
    _recorded = true;
    final currentSession = session;
    if (currentSession == null) return;
    // Recording must never fail the request.
    try {
      final sample = fields();
      currentSession.finish(
        urlOverride: sample.url,
        methodOverride: sample.method,
        statusCode: sample.statusCode,
        transferSize: sample.transferSize,
        requestHeaders: sample.requestHeaders,
        responseHeaders: sample.responseHeaders,
        requestBody: sample.requestBody,
        responseBody: sample.responseBody,
      );
    } catch (_) {}
  }
}

class _RecordingHttpClientRequest implements HttpClientRequest {
  _RecordingHttpClientRequest(this._inner, this._sample, this._tracingHeaders);

  final HttpClientRequest _inner;
  final _Sample _sample;
  Map<String, String>? _tracingHeaders;

  bool _requestBodyStreamed = false;
  bool _sawRequestBodyBytes = false;
  bool _requestBodyPrecheckSkipped = false;
  bool _requestBodyOverflowed = false;
  BoundedByteCollector? _requestBodyCollector;
  _RequestSnapshot? _requestSnapshot;
  _RecordingHttpClientResponse? _recordingResponse;
  bool _closed = false;

  // Applied on first write, so they also replace headers the app set after
  // open().
  void _setTracingHeaders() {
    final headers = _tracingHeaders;
    if (headers == null) return;
    _tracingHeaders = null;
    try {
      headers.forEach(_inner.headers.set);
    } catch (_) {}
  }

  Map<String, List<String>>? _snapshotRequestHeaders() {
    try {
      return _snapshotHttpHeaders(_inner.headers);
    } catch (_) {
      return null;
    }
  }

  bool _shouldAttemptRequestBodyCapture() {
    final session = _sample.session;
    if (session == null ||
        !session.shouldCaptureBodies ||
        _requestBodyStreamed) {
      return false;
    }
    if (!session.isBodyCopyStillAllowed()) {
      _discardRequestBody();
      return false;
    }
    return true;
  }

  void _discardRequestBody() {
    _requestBodyOverflowed = false;
    _requestBodyCollector?.discard();
    // Without a collector yet, a later write would start one with only the tail.
    _requestBodyPrecheckSkipped = true;
  }

  void _markRequestBodyOverflowed() {
    _requestBodyCollector?.discard();
    _requestBodyOverflowed = true;
  }

  bool _ensureRequestBodyCollector(PostHogNetworkCaptureSession session) {
    final existing = _requestBodyCollector;
    if (existing != null) {
      return !existing.discarded &&
          !existing.overflowed &&
          !existing.failed &&
          !_requestBodyOverflowed;
    }
    if (_requestBodyPrecheckSkipped || _requestBodyOverflowed) return false;
    final headers = _snapshotRequestHeaders();
    if (isWebSocketUpgradeHeaders(headers)) {
      session.markSkipped();
      _discardRequestBody();
      return false;
    }
    final declaredLength =
        _inner.contentLength >= 0 ? _inner.contentLength : null;
    final eligibility = session.evaluateRequestBody(
      urlOverride: _inner.uri,
      hasBody: true,
      isStreamedRequest: false,
      requestHeaders: headers,
      declaredContentLength: declaredLength,
    );
    if (eligibility.kind != BodyEligibilityKind.capture) {
      _requestBodyPrecheckSkipped = true;
      return false;
    }
    _requestBodyCollector = BoundedByteCollector();
    return true;
  }

  bool _shouldCaptureNextRequestString() {
    try {
      if (!_shouldAttemptRequestBodyCapture() || _requestBodyOverflowed) {
        return false;
      }
      if (_requestBodyPrecheckSkipped && _sawRequestBodyBytes) {
        return false;
      }
      final collector = _requestBodyCollector;
      return collector == null ||
          !(collector.discarded || collector.overflowed || collector.failed);
    } catch (_) {
      _discardRequestBody();
      return false;
    }
  }

  void _teeWrite(
    Object? object,
    void Function(Object?) write, [
    String suffix = '',
  ]) {
    if (!_shouldCaptureNextRequestString()) {
      write(object);
      return;
    }
    // Forwarded as a string, so toString() runs once.
    final text = '$object';
    write(text);
    _captureRequestString('$text$suffix');
  }

  void _captureRequestString(String text) {
    try {
      if (!_shouldCaptureNextRequestString()) return;
      if (text.isEmpty) return;
      final enc = _inner.encoding;
      _captureEncodedPiece(text, enc);
    } catch (_) {
      _discardRequestBody();
    }
  }

  void _captureEncodedPiece(String text, Encoding enc) {
    if (text.isEmpty) return;
    final session = _sample.session;
    if (session == null) return;
    _sawRequestBodyBytes = true;
    if (!_ensureRequestBodyCollector(session)) return;
    final collector = _requestBodyCollector!;
    if (collector.discarded || collector.overflowed || collector.failed) return;
    if ((enc == utf8 || enc == latin1 || enc == ascii) &&
        text.length > maxNetworkBodyBytes) {
      _markRequestBodyOverflowed();
      return;
    }
    collector.add(enc.encode(text));
  }

  _RequestSnapshot _snapshotFinalRequest() {
    final existing = _requestSnapshot;
    if (existing != null) return existing;

    final session = _sample.session;
    final reqHeaders = _snapshotRequestHeaders();
    if (isWebSocketUpgradeHeaders(reqHeaders)) {
      session?.markSkipped();
      _discardRequestBody();
    }

    Uri reqUri = session?.url ?? Uri();
    try {
      reqUri = _inner.uri;
    } catch (_) {}

    String reqMethod = session?.method ?? '';
    try {
      reqMethod = _inner.method;
    } catch (_) {}

    var reqContentLength = -1;
    try {
      reqContentLength = _inner.contentLength;
    } catch (_) {}

    CapturedBodyPayload? reqBody;
    if (session != null && session.shouldCaptureBodies) {
      try {
        final declaredLength = reqContentLength >= 0 ? reqContentLength : null;
        final eligibility = session.evaluateRequestBody(
          urlOverride: reqUri,
          hasBody: _sawRequestBodyBytes,
          isStreamedRequest: _requestBodyStreamed,
          requestHeaders: reqHeaders,
          declaredContentLength: declaredLength,
        );
        switch (eligibility.kind) {
          case BodyEligibilityKind.omit:
            reqBody = null;
          case BodyEligibilityKind.placeholder:
            reqBody = CapturedBodyPayload.placeholder(eligibility.placeholder!);
          case BodyEligibilityKind.capture:
            if (_requestBodyOverflowed) {
              reqBody =
                  const CapturedBodyPayload.placeholder(bodyTooLargeMarker);
            } else {
              reqBody = _requestBodyCollector?.toPayload(
                charset: eligibility.charset,
              );
            }
        }
      } catch (_) {}
    }
    _discardRequestBody();
    _requestBodyCollector = null;

    return _requestSnapshot = (
      url: reqUri,
      method: reqMethod,
      contentLength: reqContentLength,
      headers: reqHeaders,
      body: reqBody,
    );
  }

  Future<HttpClientResponse>? _source;
  Future<HttpClientResponse>? _observed;

  // Rethrows, so an error the app leaves unhandled stays unhandled. The cache
  // keeps close() and done identical, as dart:io returns one future for both.
  Future<HttpClientResponse> _observe(Future<HttpClientResponse> future) {
    final observed = _observed;
    if (observed != null && identical(future, _source)) return observed;
    _source = future;
    return _observed = future.then(
      (response) => _handleResponse(response),
      onError: (Object error, StackTrace stackTrace) {
        _recordFailureSample();
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }

  HttpClientResponse _handleResponse(HttpClientResponse response) {
    // close() and done can be different futures of one response. A second
    // wrapper would stay unread, and abort() would record it while the app still
    // reads the first.
    final existing = _recordingResponse;
    if (existing != null && identical(existing._inner, response)) {
      return existing;
    }
    final reqSnapshot = _snapshotFinalRequest();
    final session = _sample.session;
    if (session == null || !session.shouldRecord) {
      return response;
    }

    Map<String, List<String>>? resHeaders;
    if (session.shouldCaptureHeaders || session.shouldCaptureBodies) {
      try {
        resHeaders = _snapshotHttpHeaders(response.headers);
      } catch (_) {}
    }

    if (!session.shouldCaptureBodies) {
      _record(
        reqSnapshot,
        response: response,
        responseHeaders: resHeaders,
      );
      return response;
    }

    final BodyEligibility eligibility;
    int? expectedBytes;
    try {
      HttpClientResponseCompressionState? compressionState;
      try {
        compressionState = response.compressionState;
      } catch (_) {}
      final transparentlyDecompressed =
          compressionState == HttpClientResponseCompressionState.decompressed;
      final compressedNotDecompressed =
          compressionState == HttpClientResponseCompressionState.compressed;
      final declaredContentLength =
          response.contentLength >= 0 ? response.contentLength : null;
      // Otherwise the length counts compressed bytes.
      if (compressionState ==
          HttpClientResponseCompressionState.notCompressed) {
        expectedBytes = declaredContentLength;
      }
      eligibility = session.evaluateResponseBody(
        urlOverride: reqSnapshot.url,
        finalUrl: resolveRedirects(
          reqSnapshot.url,
          response.redirects.map((redirect) => redirect.location),
        ),
        statusCode: response.statusCode,
        responseHeaders: resHeaders,
        declaredContentLength: declaredContentLength,
        transparentlyDecompressed: transparentlyDecompressed,
        compressedNotDecompressed: compressedNotDecompressed,
        allowGzipResponse: false,
      );
    } catch (_) {
      // An unknown final host could be on the deny list, so omit the body.
      _record(
        reqSnapshot,
        response: response,
        responseHeaders: resHeaders,
      );
      return response;
    }

    switch (eligibility.kind) {
      case BodyEligibilityKind.omit:
        _record(
          reqSnapshot,
          response: response,
          responseHeaders: resHeaders,
        );
        return response;
      case BodyEligibilityKind.placeholder:
        _record(
          reqSnapshot,
          response: response,
          responseHeaders: resHeaders,
          responseBody: CapturedBodyPayload.placeholder(
            eligibility.placeholder!,
          ),
        );
        return response;
      case BodyEligibilityKind.capture:
        final collector = BoundedByteCollector();
        final sample = _sample;
        final statusCode = _statusCodeOf(response);
        final transferSize = _transferSize(
          reqSnapshot.contentLength,
          reqSnapshot.method,
          response,
        );
        return _recordingResponse = _RecordingHttpClientResponse(
          response,
          RecordedBodyStream(
            response,
            session: session,
            collector: collector,
            charset: eligibility.charset,
            transferSize: transferSize,
            expectedBytes: expectedBytes,
            record: ({required transferSize, required responseBody}) =>
                _recordSample(
              sample,
              reqSnapshot,
              statusCode: statusCode,
              transferSize: transferSize,
              responseHeaders: resHeaders,
              responseBody: responseBody,
            ),
          ),
        );
    }
  }

  // Clients skip close() when the upload fails, so close() can't record it.
  Future<Object?> _recordFailure(Future<Object?> upload) => upload.then(
        (value) => value,
        onError: (Object error, StackTrace stackTrace) {
          _discardRequestBody();
          _recordFailureSample(uploadUnfinished: true);
          Error.throwWithStackTrace(error, stackTrace);
        },
      );

  // An unfinished upload has a partial body and an unknown sent byte count.
  void _recordFailureSample({
    bool uploadUnfinished = false,
    bool bodyComplete = false,
  }) {
    final reqSnapshot = _snapshotFinalRequest();
    _sample.record(
      () => (
        url: reqSnapshot.url,
        method: reqSnapshot.method,
        statusCode: null,
        transferSize: uploadUnfinished
            ? null
            : _transferSize(
                reqSnapshot.contentLength, reqSnapshot.method, null),
        requestHeaders: reqSnapshot.headers,
        responseHeaders: null,
        requestBody:
            uploadUnfinished && !bodyComplete ? null : reqSnapshot.body,
        responseBody: null,
      ),
    );
  }

  void _record(
    _RequestSnapshot reqSnapshot, {
    HttpClientResponse? response,
    bool includeTransferSize = true,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? responseBody,
  }) {
    _recordSample(
      _sample,
      reqSnapshot,
      statusCode: _statusCodeOf(response),
      transferSize: includeTransferSize
          ? _transferSize(
              reqSnapshot.contentLength,
              reqSnapshot.method,
              response,
            )
          : null,
      responseHeaders: responseHeaders,
      responseBody: responseBody,
    );
  }

  static void _recordSample(
    _Sample sample,
    _RequestSnapshot reqSnapshot, {
    required int? statusCode,
    required int? transferSize,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? responseBody,
  }) {
    sample.record(
      () => (
        url: reqSnapshot.url,
        method: reqSnapshot.method,
        statusCode: statusCode,
        transferSize: transferSize,
        requestHeaders: reqSnapshot.headers,
        responseHeaders: responseHeaders,
        requestBody: reqSnapshot.body,
        responseBody: responseBody,
      ),
    );
  }

  static int? _statusCodeOf(HttpClientResponse? response) {
    try {
      return response?.statusCode;
    } catch (_) {
      return null;
    }
  }

  int? _transferSize(
    int sentContentLength,
    String method,
    HttpClientResponse? response,
  ) {
    final sent = sentContentLength;
    var received = -1;
    try {
      // A HEAD or 304 response can carry the length of a body it doesn't send.
      final noBody =
          method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
      received = noBody ? 0 : response?.contentLength ?? -1;
    } catch (_) {}
    if (sent < 0 && received < 0) return null;
    return (sent < 0 ? 0 : sent) + (received < 0 ? 0 : received);
  }

  @override
  Future<HttpClientResponse> close() {
    _setTracingHeaders();
    _snapshotFinalRequest();
    final response = _inner.close();
    _closed = true;
    return _observe(response);
  }

  @override
  Future<HttpClientResponse> get done => _observe(_inner.done);

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    final response = _recordingResponse;
    if (response == null) {
      _discardRequestBody();
    }
    try {
      _inner.abort(exception, stackTrace);
    } finally {
      if (response == null) {
        // After close() the body is complete, but it may not all be sent.
        _recordFailureSample(uploadUnfinished: true, bodyComplete: _closed);
      } else {
        // A response being read can still complete after abort().
        response._body.finishIfUnread();
      }
    }
  }

  @override
  bool get persistentConnection => _inner.persistentConnection;

  @override
  set persistentConnection(bool value) => _inner.persistentConnection = value;

  @override
  bool get followRedirects => _inner.followRedirects;

  @override
  set followRedirects(bool value) => _inner.followRedirects = value;

  @override
  int get maxRedirects => _inner.maxRedirects;

  @override
  set maxRedirects(int value) => _inner.maxRedirects = value;

  @override
  String get method => _inner.method;

  @override
  Uri get uri => _inner.uri;

  @override
  int get contentLength => _inner.contentLength;

  @override
  set contentLength(int value) => _inner.contentLength = value;

  @override
  bool get bufferOutput => _inner.bufferOutput;

  @override
  set bufferOutput(bool value) => _inner.bufferOutput = value;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  List<Cookie> get cookies => _inner.cookies;

  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;

  @override
  Encoding get encoding => _inner.encoding;

  @override
  set encoding(Encoding value) => _inner.encoding = value;

  @override
  void add(List<int> data) {
    _setTracingHeaders();
    _inner.add(data);
    try {
      if (data.isEmpty) return;
      if (!_shouldAttemptRequestBodyCapture()) return;
      final session = _sample.session!;
      _sawRequestBodyBytes = true;
      if (!_ensureRequestBodyCollector(session)) return;
      _requestBodyCollector!.add(data);
    } catch (_) {
      _discardRequestBody();
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<Object?> addStream(Stream<List<int>> stream) {
    _setTracingHeaders();
    return _recordFailure(_inner.addStream(_teeRequestStream(stream)));
  }

  // Default package:http and Dio clients send in-memory bodies through
  // addStream() with a Content-Length. Without one, the body is a real stream.
  Stream<List<int>> _teeRequestStream(Stream<List<int>> stream) {
    try {
      if (!_shouldAttemptRequestBodyCapture()) return stream;
      final headers = _snapshotRequestHeaders();
      final declaredLength = _inner.contentLength >= 0
          ? _inner.contentLength
          : parseContentLengthValues(headerValues(headers, 'content-length'));
      final contentType = firstHeaderValue(headers, 'content-type');
      if (declaredLength == null ||
          (contentType?.toLowerCase().contains('multipart/') ?? false)) {
        _requestBodyStreamed = true;
        _discardRequestBody();
        return stream;
      }
      if (declaredLength == 0) return stream;
      final session = _sample.session!;
      _sawRequestBodyBytes = true;
      if (!_ensureRequestBodyCollector(session)) return stream;
      return teeNetworkByteStream(
        stream,
        collector: _requestBodyCollector!,
        isCopyAllowed: session.isBodyCopyStillAllowed,
        onDone: (_) {},
      );
    } catch (_) {
      _discardRequestBody();
      return stream;
    }
  }

  @override
  Future<Object?> flush() {
    _setTracingHeaders();
    return _recordFailure(_inner.flush());
  }

  @override
  void write(Object? object) {
    _setTracingHeaders();
    _teeWrite(object, _inner.write);
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    _setTracingHeaders();
    Encoding? enc;
    var trackNonEmptyOnly = false;
    try {
      if (_shouldAttemptRequestBodyCapture()) {
        if (_ensureRequestBodyCollector(_sample.session!)) {
          enc = _inner.encoding;
        } else if (_requestBodyPrecheckSkipped &&
            !_requestBodyStreamed &&
            !_sawRequestBodyBytes) {
          trackNonEmptyOnly = true;
        }
      }
    } catch (_) {
      _discardRequestBody();
    }
    if (enc != null) {
      final sep = separator.isEmpty ? null : separator;
      _inner.writeAll(_teeWriteAll(objects, enc, sep), separator);
      return;
    }
    if (trackNonEmptyOnly) {
      _inner.writeAll(
        _trackNonEmptyWriteAll(objects, separator.isNotEmpty),
        separator,
      );
      return;
    }
    _inner.writeAll(objects, separator);
  }

  Iterable<Object?> _trackNonEmptyWriteAll(
    Iterable<Object?> objects,
    bool hasSeparator,
  ) sync* {
    var first = true;
    for (final item in objects) {
      if (_sawRequestBodyBytes) {
        yield item;
      } else {
        final text = '$item';
        yield text;
        if ((!first && hasSeparator) || text.isNotEmpty) {
          _sawRequestBodyBytes = true;
        }
      }
      first = false;
    }
  }

  Iterable<Object?> _teeWriteAll(
    Iterable<Object?> objects,
    Encoding enc,
    String? sep,
  ) sync* {
    var capturing = true;
    var first = true;
    for (final item in objects) {
      if (!capturing) {
        yield item;
        continue;
      }
      final text = '$item';
      yield text;
      try {
        if (!_shouldAttemptRequestBodyCapture() ||
            _requestBodyPrecheckSkipped ||
            _requestBodyOverflowed) {
          capturing = false;
          continue;
        }
        final collector = _requestBodyCollector;
        if (collector == null ||
            collector.discarded ||
            collector.overflowed ||
            collector.failed) {
          capturing = false;
          continue;
        }
        if (!first && sep != null) {
          _captureEncodedPiece(sep, enc);
        }
        if (!_requestBodyOverflowed &&
            !collector.discarded &&
            !collector.overflowed &&
            !collector.failed) {
          _captureEncodedPiece(text, enc);
        }
        if (_requestBodyOverflowed ||
            collector.discarded ||
            collector.overflowed ||
            collector.failed) {
          capturing = false;
        }
      } catch (_) {
        capturing = false;
        _discardRequestBody();
      }
      first = false;
    }
  }

  @override
  void writeln([Object? object = '']) {
    _setTracingHeaders();
    _teeWrite(object, _inner.writeln, '\n');
  }

  @override
  void writeCharCode(int charCode) {
    _setTracingHeaders();
    _inner.writeCharCode(charCode);
    try {
      if (!_shouldCaptureNextRequestString()) return;
      _captureEncodedPiece(String.fromCharCode(charCode), _inner.encoding);
    } catch (_) {
      _discardRequestBody();
    }
  }
}

class _RecordingHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _RecordingHttpClientResponse(this._inner, this._body);

  final HttpClientResponse _inner;
  final RecordedBodyStream _body;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _body.listen(
        onData,
        // dart:io drops a body error when the app passes no handler.
        onError: onError ?? (Object _, StackTrace __) {},
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  bool get isBroadcast => _body.isBroadcast;

  @override
  int get statusCode => _inner.statusCode;

  @override
  String get reasonPhrase => _inner.reasonPhrase;

  @override
  int get contentLength => _inner.contentLength;

  @override
  HttpClientResponseCompressionState get compressionState =>
      _inner.compressionState;

  @override
  bool get persistentConnection => _inner.persistentConnection;

  @override
  bool get isRedirect => _inner.isRedirect;

  @override
  List<RedirectInfo> get redirects => _inner.redirects;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  List<Cookie> get cookies => _inner.cookies;

  @override
  X509Certificate? get certificate => _inner.certificate;

  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;

  @override
  Future<Socket> detachSocket() {
    _body.finishIncomplete();
    return _inner.detachSocket();
  }

  @override
  Future<HttpClientResponse> redirect([
    String? method,
    Uri? url,
    bool? followLoops,
  ]) {
    _body.finishIncomplete();
    return _inner.redirect(method, url, followLoops);
  }
}
