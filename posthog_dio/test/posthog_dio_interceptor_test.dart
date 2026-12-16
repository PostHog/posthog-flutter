import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_dio/posthog_dio.dart';

typedef _Call = ({
  Uri url,
  String method,
  int? statusCode,
  DateTime startTime,
  Duration duration,
  int? transferSize,
});

class _FakePlatform extends PosthogFlutterPlatformInterface {
  final List<_Call> calls = [];
  bool throwOnCapture = false;

  @override
  void captureNetworkRequest({
    required Uri url,
    required String method,
    int? statusCode,
    required DateTime startTime,
    required Duration duration,
    int? transferSize,
  }) {
    if (throwOnCapture) throw StateError('recorder failure');
    calls.add((
      url: url,
      method: method,
      statusCode: statusCode,
      startTime: startTime,
      duration: duration,
      transferSize: transferSize,
    ));
  }
}

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter({
    this.status = 200,
    this.statuses,
    this.headers = const {},
    this.error,
    this.delay,
  });

  final int status;
  final List<int>? statuses;
  int _fetches = 0;
  final Map<String, List<String>> headers;
  final DioException Function(RequestOptions)? error;
  final Duration? delay;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final wait = delay;
    if (wait != null) await Future<void>.delayed(wait);
    final failure = error;
    if (failure != null) throw failure(options);
    return ResponseBody.fromString(
      'ok',
      statuses?[_fetches++] ?? status,
      headers: headers,
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Marker extends Interceptor {
  int responses = 0;
  int errors = 0;

  @override
  void onResponse(Response<Object?> response, ResponseInterceptorHandler h) {
    responses++;
    h.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler h) {
    errors++;
    h.next(err);
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  late _FakePlatform platform;
  late PosthogFlutterPlatformInterface previous;

  setUp(() {
    previous = PosthogFlutterPlatformInterface.instance;
    platform = _FakePlatform();
    PosthogFlutterPlatformInterface.instance = platform;
  });

  tearDown(() {
    PosthogFlutterPlatformInterface.instance = previous;
  });

  Dio newDio(_FakeAdapter adapter, [List<Interceptor> after = const []]) {
    final dio = Dio();
    dio.httpClientAdapter = adapter;
    dio.interceptors.add(PostHogDioInterceptor());
    dio.interceptors.addAll(after);
    return dio;
  }

  test('records a 200 response', () async {
    final before = DateTime.now();
    await newDio(_FakeAdapter(delay: const Duration(milliseconds: 20)))
        .get<Object?>('https://example.com/a?b=1');
    await _settle();

    expect(platform.calls, hasLength(1));
    final call = platform.calls.single;
    expect(call.url, Uri.parse('https://example.com/a?b=1'));
    expect(call.method, 'GET');
    expect(call.statusCode, 200);
    expect(call.startTime.isBefore(before), isFalse);
    expect(call.duration >= const Duration(milliseconds: 20), isTrue);
  });

  test('records the query but not the fragment', () async {
    final response = await newDio(_FakeAdapter())
        .get<Object?>('https://example.com/a?b=1#section');
    await _settle();

    expect(platform.calls.single.url, Uri.parse('https://example.com/a?b=1'));
    expect(
      response.requestOptions.uri,
      Uri.parse('https://example.com/a?b=1#section'),
    );
  });

  test('records a 404 through onError', () async {
    final dio = newDio(_FakeAdapter(status: 404));

    await expectLater(
      dio.get<Object?>('https://example.com/missing'),
      throwsA(
        isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 404),
      ),
    );
    await _settle();

    expect(platform.calls.single.statusCode, 404);
  });

  test('records a connection error with a null status', () async {
    final dio = newDio(
      _FakeAdapter(
        error: (o) => DioException.connectionError(
          requestOptions: o,
          reason: 'unreachable',
        ),
      ),
    );

    await expectLater(
      dio.get<Object?>('https://example.com/a'),
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.connectionError,
        ),
      ),
    );
    await _settle();

    expect(platform.calls.single.statusCode, isNull);
  });

  test('interceptors added after it still run', () async {
    final marker = _Marker();

    await newDio(_FakeAdapter(), [marker]).get<Object?>('https://example.com');
    await expectLater(
      newDio(_FakeAdapter(status: 500), [marker]).get<Object?>(
        'https://example.com',
      ),
      throwsA(isA<DioException>()),
    );

    expect(marker.responses, 1);
    expect(marker.errors, 1);
  });

  test('a throwing recorder does not break the request', () async {
    platform.throwOnCapture = true;

    final response = await newDio(_FakeAdapter()).get<Object?>(
      'https://example.com',
    );
    await _settle();

    expect(response.statusCode, 200);
    expect(platform.calls, isEmpty);
  });

  test('records nothing when the start is missing', () async {
    final dio = Dio()..httpClientAdapter = _FakeAdapter();
    final interceptor = PostHogDioInterceptor();
    dio.interceptors.add(
      InterceptorsWrapper(
        onResponse: (response, handler) {
          interceptor.onResponse(response, handler);
        },
      ),
    );

    await dio.get<Object?>('https://example.com');
    await _settle();

    expect(platform.calls, isEmpty);
  });

  test('records nothing when the start is missing on the error path', () async {
    final dio = Dio()..httpClientAdapter = _FakeAdapter(status: 500);
    final interceptor = PostHogDioInterceptor();
    dio.interceptors.add(
      InterceptorsWrapper(
        onError: (err, handler) {
          interceptor.onError(err, handler);
        },
      ),
    );

    await expectLater(
      dio.get<Object?>('https://example.com'),
      throwsA(isA<DioException>()),
    );
    await _settle();

    expect(platform.calls, isEmpty);
  });

  test('a throwing recorder does not break the error path', () async {
    platform.throwOnCapture = true;
    final marker = _Marker();

    await expectLater(
      newDio(_FakeAdapter(status: 404), [marker]).get<Object?>(
        'https://example.com',
      ),
      throwsA(
        isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 404),
      ),
    );
    await _settle();

    expect(marker.errors, 1);
    expect(platform.calls, isEmpty);
  });

  test('records a cancelled request with a null status', () async {
    final token = CancelToken();
    final dio = newDio(
      _FakeAdapter(delay: const Duration(milliseconds: 50)),
    );

    final future = dio.get<Object?>('https://example.com', cancelToken: token);
    final expectation = expectLater(
      future,
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    token.cancel();
    await expectation;
    await _settle();

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.statusCode, isNull);
  });

  test('records each attempt when added before a retrying interceptor',
      () async {
    final adapter = _FakeAdapter(statuses: [401, 200]);
    late final Dio dio;
    dio = newDio(adapter, [
      InterceptorsWrapper(
        onError: (err, handler) async =>
            handler.resolve(await dio.fetch<Object?>(err.requestOptions)),
      ),
    ]);

    final response = await dio.get<Object?>('https://example.com');
    await _settle();

    expect(response.statusCode, 200);
    expect(platform.calls.map((call) => call.statusCode), [401, 200]);
  });

  test('does not fail a request with const extra', () async {
    final response = await newDio(_FakeAdapter()).fetch<Object?>(
      RequestOptions(
        path: 'https://example.com',
        extra: const {'k': 1},
      ),
    );

    expect(response.statusCode, 200);
  });

  test('records once when a later interceptor throws in onResponse', () async {
    final dio = newDio(_FakeAdapter(), [
      InterceptorsWrapper(
        onResponse: (response, handler) => throw StateError('x'),
      ),
    ]);

    await expectLater(
      dio.get<Object?>('https://example.com'),
      throwsA(isA<DioException>()),
    );
    await _settle();

    expect(platform.calls, hasLength(1));
  });

  group('transferSize', () {
    test('sums request and response content-length', () async {
      final dio = newDio(
        _FakeAdapter(
          headers: {
            'content-length': ['30'],
          },
        ),
      );

      await dio.post<Object?>(
        'https://example.com',
        options: Options(headers: {'Content-Length': 12}),
      );
      await _settle();

      expect(platform.calls.single.transferSize, 42);
    });

    test('accepts a string request content-length', () async {
      await newDio(_FakeAdapter()).post<Object?>(
        'https://example.com',
        options: Options(headers: {'content-length': '7'}),
      );
      await _settle();

      expect(platform.calls.single.transferSize, 7);
    });

    for (final (method, status) in [('HEAD', 200), ('GET', 304)]) {
      test('ignores the response content-length of a $method $status',
          () async {
        final dio = newDio(
          _FakeAdapter(
            status: status,
            headers: {
              'content-length': ['30'],
            },
          ),
        );

        await dio.request<Object?>(
          'https://example.com',
          options: Options(
            method: method,
            headers: {'Content-Length': 12},
            validateStatus: (_) => true,
          ),
        );
        await _settle();

        expect(platform.calls.single.transferSize, 12);
      });
    }

    test('is null when no content-length is known', () async {
      await newDio(_FakeAdapter()).get<Object?>('https://example.com');
      await _settle();

      expect(platform.calls.single.transferSize, isNull);
    });
  });
}
