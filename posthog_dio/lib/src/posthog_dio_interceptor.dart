import 'package:dio/dio.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

const _startKey = '_posthog_dio_start';

typedef _Start = ({DateTime time, Stopwatch stopwatch});

/// Records Dio requests into PostHog session replay.
///
/// Add it last, so the request work of other interceptors is not part of the measured time.
/// Interceptors that retry requests go after it, so that each failed attempt is recorded.
class PostHogDioInterceptor extends Interceptor {
  PostHogDioInterceptor();

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    try {
      options.extra[_startKey] =
          (time: DateTime.now(), stopwatch: Stopwatch()..start());
    } catch (_) {}
    handler.next(options);
  }

  @override
  void onResponse(
      Response<Object?> response, ResponseInterceptorHandler handler) {
    handler.next(response);
    _record(response.requestOptions, response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    handler.next(err);
    _record(err.requestOptions, err.response);
  }

  void _record(RequestOptions options, Response<Object?>? response) {
    // Recording must never fail or delay the request.
    try {
      final start = options.extra.remove(_startKey);
      if (start is! _Start) return;
      Posthog().captureNetworkRequest(
        url: options.uri.removeFragment(),
        method: options.method,
        statusCode: response?.statusCode,
        startTime: start.time,
        duration: start.stopwatch.elapsed,
        transferSize: _transferSize(options, response),
      );
    } catch (_) {}
  }

  int? _transferSize(RequestOptions options, Response<Object?>? response) {
    final request = _parse(options.headers[Headers.contentLengthHeader]);
    // A HEAD or 304 response can carry the length of a body it doesn't send.
    final noBody =
        options.method.toUpperCase() == 'HEAD' || response?.statusCode == 304;
    final received = noBody
        ? 0
        : _parse(response?.headers.value(Headers.contentLengthHeader));
    if (request == null && received == null) return null;
    return (request ?? 0) + (received ?? 0);
  }

  int? _parse(Object? value) {
    if (value is int) return value;
    if (value is String) return int.tryParse(value.trim());
    return null;
  }
}
