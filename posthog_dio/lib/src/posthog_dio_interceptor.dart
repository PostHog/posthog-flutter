import 'package:dio/dio.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

const _startKey = '_posthog_dio_start';

class _Start {
  _Start()
      : time = DateTime.now(),
        stopwatch = Stopwatch()..start();

  final DateTime time;
  final Stopwatch stopwatch;
}

/// Records Dio requests into PostHog session replay.
class PostHogDioInterceptor extends Interceptor {
  PostHogDioInterceptor();

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra[_startKey] = _Start();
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
    try {
      final start = options.extra[_startKey];
      if (start is! _Start) return;
      start.stopwatch.stop();
      Posthog().captureNetworkRequest(
        url: options.uri,
        method: options.method,
        statusCode: response?.statusCode,
        startTime: start.time,
        duration: start.stopwatch.elapsed,
        transferSize: _transferSize(options, response),
      );
    } catch (_) {}
  }

  int? _transferSize(RequestOptions options, Response<Object?>? response) {
    final request = _parse(_requestContentLength(options));
    final received =
        _parse(response?.headers.value(Headers.contentLengthHeader));
    if (request == null && received == null) return null;
    return (request ?? 0) + (received ?? 0);
  }

  Object? _requestContentLength(RequestOptions options) {
    for (final entry in options.headers.entries) {
      if (entry.key.toLowerCase() == Headers.contentLengthHeader) {
        return entry.value;
      }
    }
    return null;
  }

  int? _parse(Object? value) {
    if (value is int) return value;
    if (value is String) return int.tryParse(value.trim());
    return null;
  }
}
