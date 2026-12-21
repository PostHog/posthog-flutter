import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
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
  String distinctId = 'user-123';
  String? sessionId = 'session-123';

  @override
  Future<void> setup(PostHogConfig config) async {}

  @override
  Future<void> close() async {}

  @override
  Future<String> getDistinctId() async => distinctId;

  @override
  Future<String?> getSessionId() async => sessionId;

  @override
  Future<bool> isOptOut() async => false;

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
    this.body,
    this.bodyBuilder,
    this.neverComplete = false,
  });

  final int status;
  final List<int>? statuses;
  final Map<String, List<String>> headers;
  final Object? Function(RequestOptions)? error;
  final Duration? delay;
  final ResponseBody? body;
  final ResponseBody? Function(RequestOptions)? bodyBuilder;
  final bool neverComplete;
  int fetches = 0;
  final List<Map<String, Object?>> headersSeen = [];
  final List<RequestOptions> optionsSeen = [];
  bool? closedWithForce;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final index = fetches++;
    headersSeen.add(_lowerKeys(options.headers));
    optionsSeen.add(options);
    if (neverComplete) return Completer<ResponseBody>().future;
    final wait = delay;
    if (wait != null) await Future<void>.delayed(wait);
    final failure = error?.call(options);
    if (failure != null) throw failure;
    return bodyBuilder?.call(options) ??
        body ??
        ResponseBody.fromString(
          'ok',
          statuses?[index] ?? status,
          headers: headers,
        );
  }

  @override
  void close({bool force = false}) => closedWithForce = force;
}

// Fails on a header sent twice under different casings.
Map<String, Object?> _lowerKeys(Map<String, Object?> headers) {
  final lower = {
    for (final e in headers.entries) e.key.toLowerCase(): e.value,
  };
  expect(lower, hasLength(headers.length), reason: 'duplicate header');
  return lower;
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

Future<void> _untilFetched(_FakeAdapter adapter, int fetches) async {
  while (adapter.fetches < fetches) {
    await _settle();
  }
}

DioException _connectionError(RequestOptions options) =>
    DioException.connectionError(requestOptions: options, reason: 'down');

class _ThrowingCopyRequestOptions extends RequestOptions {
  _ThrowingCopyRequestOptions({required super.path});

  @override
  RequestOptions copyWith({
    String? method,
    Duration? sendTimeout,
    Duration? receiveTimeout,
    Duration? transformTimeout,
    Duration? connectTimeout,
    Object? data,
    String? path,
    Map<String, Object?>? queryParameters,
    String? baseUrl,
    ProgressCallback? onReceiveProgress,
    ProgressCallback? onSendProgress,
    CancelToken? cancelToken,
    Map<String, Object?>? extra,
    Map<String, Object?>? headers,
    bool? preserveHeaderCase,
    ResponseType? responseType,
    String? contentType,
    ValidateStatus? validateStatus,
    bool? receiveDataWhenStatusError,
    bool? followRedirects,
    int? maxRedirects,
    bool? persistentConnection,
    RequestEncoder? requestEncoder,
    ResponseDecoder? responseDecoder,
    ListFormat? listFormat,
    bool? setRequestContentTypeWhenNoPayload,
  }) =>
      throw StateError('copyWith failed');
}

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

  Dio newDio(_FakeAdapter adapter,
      [List<Interceptor> interceptors = const []]) {
    final dio = Dio()..httpClientAdapter = adapter;
    dio.interceptors.addAll(interceptors);
    return dio..addPostHog();
  }

  test('records a 200 response', () async {
    final before = DateTime.now();
    await newDio(_FakeAdapter(delay: const Duration(milliseconds: 20)))
        .get<Object?>('https://example.com/a?b=1');

    expect(platform.calls, hasLength(1));
    final call = platform.calls.single;
    expect(call.url, Uri.parse('https://example.com/a?b=1'));
    expect(call.method, 'GET');
    expect(call.statusCode, 200);
    expect(call.startTime.isBefore(before), isFalse);
    expect(
      call.startTime
          .add(call.duration)
          .isAfter(DateTime.now().add(const Duration(milliseconds: 5))),
      isFalse,
    );
    expect(call.duration >= const Duration(milliseconds: 20), isTrue);
  });

  test('records the query but not the fragment', () async {
    final response = await newDio(_FakeAdapter())
        .get<Object?>('https://example.com/a?b=1#section');

    expect(platform.calls.single.url, Uri.parse('https://example.com/a?b=1'));
    expect(
      response.requestOptions.uri,
      Uri.parse('https://example.com/a?b=1#section'),
    );
  });

  test('records a 404', () async {
    final dio = newDio(_FakeAdapter(status: 404));

    await expectLater(
      dio.get<Object?>('https://example.com/missing'),
      throwsA(
        isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 404),
      ),
    );

    expect(platform.calls.single.statusCode, 404);
  });

  test('records a connection error with a null status', () async {
    final dio = newDio(_FakeAdapter(error: _connectionError));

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

    expect(platform.calls.single.statusCode, isNull);
  });

  test('rethrows the error of the inner adapter unchanged', () async {
    final failure = StateError('inner');
    final dio = newDio(_FakeAdapter(error: (_) => failure));

    await expectLater(
      dio.httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com'), null, null),
      throwsA(same(failure)),
    );

    expect(platform.calls.single.statusCode, isNull);
  });

  group('cancel', () {
    Future<void> expectCancelled(Future<Object?> request) => expectLater(
          request,
          throwsA(
            isA<DioException>().having(
              (e) => e.type,
              'type',
              DioExceptionType.cancel,
            ),
          ),
        );

    test('records a cancelled request once with a null status', () async {
      final token = CancelToken();
      final dio = newDio(_FakeAdapter(delay: const Duration(milliseconds: 50)));

      final expectation = expectCancelled(
        dio.get<Object?>('https://example.com', cancelToken: token),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      token.cancel();
      await expectation;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, isNull);
    });

    test('records when the inner fetch never completes', () async {
      final token = CancelToken();
      final adapter = _FakeAdapter(neverComplete: true);
      final dio = newDio(adapter);

      final expectation = expectCancelled(
        dio.get<Object?>('https://example.com', cancelToken: token),
      );
      await _untilFetched(adapter, 1);
      token.cancel();
      await expectation;
      await _settle();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, isNull);
    });

    test('records each request that shares a token', () async {
      final token = CancelToken();
      final adapter = _FakeAdapter(neverComplete: true);
      final dio = newDio(adapter);

      final expectations = [
        for (final path in ['a', 'b'])
          expectCancelled(
            dio.get<Object?>('https://example.com/$path', cancelToken: token),
          ),
      ];
      await _untilFetched(adapter, 2);
      token.cancel();
      await Future.wait(expectations);
      await _settle();

      expect(
        platform.calls.map((call) => call.url.path),
        unorderedEquals(['/a', '/b']),
      );
      expect(platform.calls.map((call) => call.statusCode), [null, null]);
    });

    test('a cancel after the request finished records nothing more', () async {
      final token = CancelToken();

      await newDio(_FakeAdapter())
          .get<Object?>('https://example.com', cancelToken: token);
      token.cancel();
      await _settle();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
    });
  });

  test('a throwing recorder does not break the request', () async {
    platform.throwOnCapture = true;

    final response =
        await newDio(_FakeAdapter()).get<Object?>('https://example.com');

    expect(response.statusCode, 200);
    expect(platform.calls, isEmpty);
  });

  test('a throwing recorder does not break the error path', () async {
    platform.throwOnCapture = true;

    await expectLater(
      newDio(_FakeAdapter(status: 404)).get<Object?>('https://example.com'),
      throwsA(
        isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 404),
      ),
    );

    expect(platform.calls, isEmpty);
  });

  for (final installFirst in [true, false]) {
    test(
        'records each attempt of a retrying interceptor added '
        '${installFirst ? 'after' : 'before'} addPostHog', () async {
      final adapter = _FakeAdapter(statuses: [401, 200]);
      final dio = Dio()..httpClientAdapter = adapter;
      final retry = InterceptorsWrapper(
        onError: (err, handler) async =>
            handler.resolve(await dio.fetch<Object?>(err.requestOptions)),
      );
      if (installFirst) dio.addPostHog();
      dio.interceptors.add(retry);
      if (!installFirst) dio.addPostHog();

      final response = await dio.get<Object?>('https://example.com');

      expect(response.statusCode, 200);
      expect(platform.calls.map((call) => call.statusCode), [401, 200]);
    });
  }

  test('records nothing when a later onRequest throws', () async {
    final adapter = _FakeAdapter();
    final dio = newDio(adapter, [
      InterceptorsWrapper(
          onRequest: (options, handler) => throw StateError('x')),
    ]);

    await expectLater(
      dio.get<Object?>('https://example.com'),
      throwsA(isA<DioException>()),
    );
    await _settle();

    expect(adapter.fetches, 0);
    expect(platform.calls, isEmpty);
  });

  test('records nothing when onRequest answers from a cache', () async {
    final adapter = _FakeAdapter();
    final dio = newDio(adapter, [
      InterceptorsWrapper(
        onRequest: (options, handler) => handler.resolve(
          Response<Object?>(requestOptions: options, statusCode: 200),
        ),
      ),
    ]);

    final response = await dio.get<Object?>('https://example.com');
    await _settle();

    expect(response.statusCode, 200);
    expect(adapter.fetches, 0);
    expect(platform.calls, isEmpty);
  });

  test('records the response when an onResponse interceptor throws', () async {
    final dio = newDio(
      _FakeAdapter(
        headers: {
          'content-length': ['30'],
        },
      ),
      [
        InterceptorsWrapper(
          onResponse: (response, handler) => throw StateError('x'),
        ),
      ],
    );

    await expectLater(
      dio.get<Object?>('https://example.com'),
      throwsA(isA<DioException>()),
    );
    await _settle();

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.statusCode, 200);
    expect(platform.calls.single.transferSize, 30);
  });

  group('extra', () {
    test('stays encodable for other interceptors', () async {
      final dio = newDio(_FakeAdapter(), [
        InterceptorsWrapper(
          onResponse: (response, handler) {
            jsonEncode(response.requestOptions.extra);
            handler.next(response);
          },
        ),
      ]);

      final response = await dio.get<Object?>('https://example.com');

      expect(response.statusCode, 200);
      expect(platform.calls, hasLength(1));
    });

    test('records a request with const extra', () async {
      final response = await newDio(_FakeAdapter()).fetch<Object?>(
        RequestOptions(path: 'https://example.com', extra: const {'k': 1}),
      );

      expect(response.statusCode, 200);
      expect(platform.calls, hasLength(1));
    });

    test('is not changed', () async {
      final response = await newDio(_FakeAdapter()).get<Object?>(
        'https://example.com',
        options: Options(extra: {'k': 1}),
      );

      expect(response.requestOptions.extra, {'k': 1});
    });
  });

  test('returns the response body untouched and records at the headers',
      () async {
    final controller = StreamController<Uint8List>();
    final stream = controller.stream;
    final body = ResponseBody(
      stream,
      200,
      headers: {
        'content-length': ['2'],
      },
    );
    final dio = newDio(_FakeAdapter(body: body));

    final result = await dio.httpClientAdapter
        .fetch(RequestOptions(path: 'https://example.com'), null, null);

    expect(result, same(body));
    expect(result.stream, same(stream));
    expect(platform.calls.single.transferSize, 2);
    final received = result.stream.toList();
    controller.add(Uint8List.fromList([1, 2]));
    await controller.close();
    expect(await received, [
      [1, 2],
    ]);
    expect(platform.calls, hasLength(1));
  });

  test('wraps once when addPostHog is called twice', () async {
    final dio = newDio(_FakeAdapter())..addPostHog();

    await dio.get<Object?>('https://example.com');

    expect(platform.calls, hasLength(1));
  });

  test('close forwards force to the inner adapter', () {
    final adapter = _FakeAdapter();

    newDio(adapter).close(force: true);

    expect(adapter.closedWithForce, isTrue);
  });

  group('transferSize', () {
    Future<int?> transferSize({
      String method = 'GET',
      int status = 200,
      Object? requestLength,
      List<String>? responseLength,
      Object Function(RequestOptions)? error,
    }) async {
      final dio = newDio(
        _FakeAdapter(
          status: status,
          error: error,
          headers: {
            if (responseLength != null) 'content-length': responseLength,
          },
        ),
      );
      try {
        await dio.request<Object?>(
          'https://example.com',
          options: Options(
            method: method,
            headers: {
              if (requestLength != null) 'Content-Length': requestLength,
            },
            validateStatus: (_) => true,
          ),
        );
      } on DioException {
        // The recorded size is what matters here.
      }
      return platform.calls.single.transferSize;
    }

    test('sums request and response content-length', () async {
      expect(
        await transferSize(
            method: 'POST', requestLength: 12, responseLength: ['30']),
        42,
      );
    });

    test('accepts a string request content-length', () async {
      expect(await transferSize(method: 'POST', requestLength: '7'), 7);
    });

    test('accepts repeated identical response content-length', () async {
      expect(await transferSize(responseLength: ['30', '30']), 30);
    });

    test('ignores conflicting response content-length', () async {
      expect(await transferSize(responseLength: ['30', '31']), isNull);
    });

    test('ignores an empty response content-length', () async {
      expect(await transferSize(responseLength: []), isNull);
    });

    test('ignores negative and non-numeric lengths', () async {
      expect(
        await transferSize(requestLength: -5, responseLength: ['-1']),
        isNull,
      );
      platform.calls.clear();
      expect(
        await transferSize(requestLength: 'abc', responseLength: ['abc']),
        isNull,
      );
    });

    for (final (method, status) in [('HEAD', 200), ('GET', 304)]) {
      test('ignores the response content-length of a $method $status',
          () async {
        expect(
          await transferSize(
            method: method,
            status: status,
            requestLength: 12,
            responseLength: ['30'],
          ),
          12,
        );
      });
    }

    test('is null for a failed HEAD without a content-length', () async {
      expect(
        await transferSize(method: 'HEAD', error: _connectionError),
        isNull,
      );
    });

    test('is null when no content-length is known', () async {
      expect(await transferSize(), isNull);
    });
  });

  group('tracing headers', () {
    setUp(() => Posthog().setup(
        PostHogConfig('test_project_token')..tracingHeaders = ['example.com']));
    tearDown(() => Posthog().close());

    test('are added to a request to a listed host', () async {
      final adapter = _FakeAdapter();
      final response = await newDio(adapter).get<Object?>(
        'https://example.com/a',
        options: Options(headers: {'Authorization': 'Bearer token'}),
      );

      expect(adapter.headersSeen.single,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(adapter.headersSeen.single,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(adapter.headersSeen.single,
          containsPair('authorization', 'Bearer token'));
      expect(
        _lowerKeys(response.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
      expect(
        _lowerKeys(response.requestOptions.headers),
        containsPair('authorization', 'Bearer token'),
      );
      expect(platform.calls, hasLength(1));
    });

    test('are not added to a request to an unlisted host', () async {
      final adapter = _FakeAdapter();
      final response = await newDio(adapter).get<Object?>(
        'https://api.example.com/a',
        options: Options(headers: {'x-PostHog-Distinct-Id': 'caller'}),
      );

      expect(
        adapter.headersSeen.single,
        containsPair('x-posthog-distinct-id', 'caller'),
      );
      expect(
        adapter.headersSeen.single.keys,
        isNot(contains('x-posthog-session-id')),
      );
      expect(
        _lowerKeys(response.requestOptions.headers),
        containsPair('x-posthog-distinct-id', 'caller'),
      );
    });

    test('replace a stale value set with other casing without mutating options',
        () async {
      final adapter = _FakeAdapter();
      final response = await newDio(adapter).get<Object?>(
        'https://example.com/a',
        options: Options(headers: {'x-PostHog-Distinct-Id': 'stale'}),
      );

      expect(adapter.headersSeen.single,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(adapter.headersSeen.single,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(
        _lowerKeys(response.requestOptions.headers),
        containsPair('x-posthog-distinct-id', 'stale'),
      );
      expect(
        _lowerKeys(response.requestOptions.headers).keys,
        isNot(contains('x-posthog-session-id')),
      );
    });

    test('preserve caller Content-Length for transferSize', () async {
      final adapter = _FakeAdapter(
        headers: {
          'content-length': ['30'],
        },
      );
      final response = await newDio(adapter).post<Object?>(
        'https://example.com/a',
        options: Options(headers: {'Content-Length': 12}),
      );

      expect(adapter.headersSeen.single, containsPair('content-length', 12));
      expect(
        _lowerKeys(response.requestOptions.headers),
        containsPair('content-length', 12),
      );
      expect(
        _lowerKeys(response.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
      expect(platform.calls.single.transferSize, 42);
    });

    test('are not retained on DioException.requestOptions on bad response',
        () async {
      final dio = newDio(_FakeAdapter(status: 401));
      DioException? caught;
      try {
        await dio.get<Object?>('https://example.com/a');
      } on DioException catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(
        _lowerKeys(caught!.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test('are not retained on DioException.requestOptions on connection error',
        () async {
      final requestOptions = RequestOptions(path: 'https://example.com/a');
      final dio = newDio(_FakeAdapter(error: _connectionError));
      DioException? caught;
      try {
        await dio.fetch<Object?>(requestOptions);
      } on DioException catch (e) {
        caught = e;
      }

      expect(caught, isNotNull);
      expect(caught!.requestOptions, same(requestOptions));
      expect(
        _lowerKeys(caught.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test('are not retained when a request is cancelled mid-flight', () async {
      final token = CancelToken();
      final adapter = _FakeAdapter(neverComplete: true);
      final dio = newDio(adapter);

      DioException? caught;
      final request = dio
          .get<Object?>('https://example.com/a', cancelToken: token)
          .catchError((Object e) {
        caught = e as DioException;
        return Response<Object?>(requestOptions: caught!.requestOptions);
      });
      await _untilFetched(adapter, 1);
      token.cancel();
      await request;

      expect(caught?.type, DioExceptionType.cancel);
      expect(
        _lowerKeys(caught!.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    Future<Response<Object?>> retryOnError(
      _FakeAdapter adapter,
      FutureOr<void> Function() beforeRetry,
    ) {
      late final Dio dio;
      dio = newDio(adapter, [
        InterceptorsWrapper(
          onError: (err, handler) async {
            await beforeRetry();
            handler.resolve(await dio.fetch<Object?>(err.requestOptions));
          },
        ),
      ]);
      return dio.get<Object?>('https://example.com/a');
    }

    test('do not leak into a retry after Posthog.close()', () async {
      final adapter = _FakeAdapter(statuses: [401, 200]);
      final response = await retryOnError(adapter, () => Posthog().close());

      expect(response.statusCode, 200);
      expect(adapter.headersSeen, hasLength(2));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(
        adapter.headersSeen.last.keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test(
        'do not leak into a connection-error retry after tracingHeaders cleared',
        () async {
      var attempt = 0;
      final adapter = _FakeAdapter(
        error: (options) => attempt++ == 0 ? _connectionError(options) : null,
      );
      final response = await retryOnError(
        adapter,
        () => Posthog().setup(
          PostHogConfig('test_project_token')..tracingHeaders = [],
        ),
      );

      expect(response.statusCode, 200);
      expect(adapter.headersSeen, hasLength(2));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(
        adapter.headersSeen.last.keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test(
        'do not leak a stale session id into a retry when sessionId becomes null',
        () async {
      final adapter = _FakeAdapter(statuses: [401, 200]);
      final response = await retryOnError(adapter, () {
        platform.sessionId = null;
      });

      expect(response.statusCode, 200);
      expect(adapter.headersSeen, hasLength(2));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(adapter.headersSeen.last,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(
        adapter.headersSeen.last.keys,
        isNot(contains('x-posthog-session-id')),
      );
    });

    test('are not retained on DioException emitted by response.stream',
        () async {
      final requestOptions = RequestOptions(path: 'https://example.com/a');
      final adapter = _FakeAdapter(
        bodyBuilder: (options) => ResponseBody(
          Stream<Uint8List>.error(
            DioException.receiveTimeout(
              timeout: const Duration(milliseconds: 50),
              requestOptions: options,
            ),
          ),
          200,
        ),
      );
      DioException? caught;
      try {
        await newDio(adapter).fetch<Object?>(requestOptions);
      } on DioException catch (e) {
        caught = e;
      }

      expect(caught?.type, DioExceptionType.receiveTimeout);
      expect(caught!.requestOptions, same(requestOptions));
      expect(
        _lowerKeys(caught.requestOptions.headers).keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test('do not leak into a retry after a response.stream DioException',
        () async {
      var attempt = 0;
      final adapter = _FakeAdapter(
        bodyBuilder: (options) => attempt++ == 0
            ? ResponseBody(
                Stream<Uint8List>.error(
                  DioException.receiveTimeout(
                    timeout: const Duration(milliseconds: 50),
                    requestOptions: options,
                  ),
                ),
                200,
              )
            : null,
      );
      final response = await retryOnError(adapter, () => Posthog().close());

      expect(response.statusCode, 200);
      expect(adapter.headersSeen, hasLength(2));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-distinct-id', 'user-123'));
      expect(adapter.headersSeen.first,
          containsPair('x-posthog-session-id', 'session-123'));
      expect(
        adapter.headersSeen.last.keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
    });

    test('fail open when RequestOptions.copyWith throws', () async {
      final adapter = _FakeAdapter();
      final response = await newDio(adapter).fetch<Object?>(
        _ThrowingCopyRequestOptions(path: 'https://example.com/a'),
      );

      expect(response.statusCode, 200);
      expect(
        adapter.headersSeen.single.keys,
        isNot(contains(startsWith('x-posthog-'))),
      );
      expect(platform.calls, hasLength(1));
    });

    test('preserve const and mutable extra references on a listed host',
        () async {
      final adapter = _FakeAdapter();
      final constResponse = await newDio(adapter).fetch<Object?>(
        RequestOptions(path: 'https://example.com/a', extra: const {'k': 1}),
      );
      expect(constResponse.statusCode, 200);
      expect(constResponse.requestOptions.extra, {'k': 1});

      final mutableExtra = <String, Object?>{'k': 1};
      final mutableAdapter = _FakeAdapter();
      await newDio(mutableAdapter).fetch<Object?>(
        RequestOptions(path: 'https://example.com/a', extra: mutableExtra),
      );
      expect(mutableAdapter.optionsSeen.single.extra, same(mutableExtra));
    });

    test('are read for each request', () async {
      final adapter = _FakeAdapter();
      final dio = newDio(adapter);
      await dio.get<Object?>('https://example.com/a');
      platform.distinctId = 'user-456';
      await dio.get<Object?>('https://example.com/a');

      expect(adapter.headersSeen.last,
          containsPair('x-posthog-distinct-id', 'user-456'));
    });
  });
}
