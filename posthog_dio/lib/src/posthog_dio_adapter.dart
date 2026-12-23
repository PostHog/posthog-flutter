import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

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
  /// The recorded duration ends when the response headers arrive. URLs are
  /// recorded with their query strings, without credentials and fragments.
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
    final pending = _PendingRecord(options);
    _recordOnCancel(cancelFuture, pending);
    final ResponseBody response;
    try {
      response =
          await _inner.fetch(requestOptions, requestStream, cancelFuture);
    } catch (error, stackTrace) {
      pending.record(null);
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
    pending.record(response);
    return response;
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
  // only the pending record, which drops the request once recorded.
  static void _recordOnCancel(
    Future<void>? cancelFuture,
    _PendingRecord pending,
  ) {
    cancelFuture?.then(
      (_) => pending.record(null),
      onError: (Object _) {},
    );
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

class _PendingRecord {
  _PendingRecord(RequestOptions options) : _options = options;

  RequestOptions? _options;
  final DateTime _startTime = DateTime.now();
  final Stopwatch _stopwatch = Stopwatch()..start();

  void record(ResponseBody? response) {
    final options = _options;
    if (options == null) return;
    _options = null;
    final duration = _stopwatch.elapsed;
    // Recording must never fail or delay the request.
    try {
      Posthog().captureNetworkRequest(
        url: options.uri.removeFragment(),
        method: options.method,
        statusCode: response?.statusCode,
        startTime: _startTime,
        duration: duration,
        transferSize: _transferSize(options, response),
      );
    } catch (_) {}
  }
}

int? _transferSize(RequestOptions options, ResponseBody? response) {
  final sent = _length(options.headers[Headers.contentLengthHeader]);
  final received = response == null ? null : _receivedLength(options, response);
  if (sent == null && received == null) return null;
  return (sent ?? 0) + (received ?? 0);
}

int? _receivedLength(RequestOptions options, ResponseBody response) {
  // A HEAD or 304 response can carry the length of a body it doesn't send.
  if (options.method.toUpperCase() == 'HEAD' || response.statusCode == 304) {
    return 0;
  }
  final values = [
    for (final entry in response.headers.entries)
      if (entry.key.toLowerCase() == Headers.contentLengthHeader)
        ...entry.value,
  ];
  if (values.isEmpty) return null;
  final length = _length(values.first);
  if (values.any((value) => _length(value) != length)) return null;
  return length;
}

int? _length(Object? value) {
  final length = switch (value) {
    int number => number,
    String text => int.tryParse(text.trim()),
    _ => null,
  };
  return length != null && length >= 0 ? length : null;
}
