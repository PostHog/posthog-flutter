import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';
import 'package:posthog_dio/posthog_dio.dart';

typedef _Call = ({
  Uri url,
  String method,
  int? statusCode,
  DateTime startTime,
  Duration duration,
  int? transferSize,
  Map<String, String>? requestHeaders,
  Map<String, String>? responseHeaders,
  String? requestBody,
  String? responseBody,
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
  Future<void> startSessionRecording({bool resumeCurrent = true}) async {}

  @override
  Future<void> stopSessionRecording() async {}

  @override
  void captureNetworkRequest({
    required Uri url,
    required String method,
    int? statusCode,
    required DateTime startTime,
    required Duration duration,
    int? transferSize,
    Map<String, String>? requestHeaders,
    Map<String, String>? responseHeaders,
    String? requestBody,
    String? responseBody,
  }) {
    if (throwOnCapture) throw StateError('recorder failure');
    calls.add((
      url: url,
      method: method,
      statusCode: statusCode,
      startTime: startTime,
      duration: duration,
      transferSize: transferSize,
      requestHeaders: requestHeaders,
      responseHeaders: responseHeaders,
      requestBody: requestBody,
      responseBody: responseBody,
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
  final List<Uint8List> requestBodiesSeen = [];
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
    if (requestStream != null) {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in requestStream) {
        builder.add(chunk);
      }
      requestBodiesSeen.add(builder.takeBytes());
    }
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

class _SendingAdapter implements HttpClientAdapter {
  _SendingAdapter(this.send);

  final Future<void> Function(Stream<Uint8List> requestStream) send;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await send(requestStream!);
    return ResponseBody.fromString('ok', 200);
  }

  @override
  void close({bool force = false}) {}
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

Future<void> _drainMacrotasks() async {
  // Wait for the macrotask queue (and any background body worker isolate) to
  // drain, with a bounded timeout so regressions fail instead of hanging.
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  do {
    await Future<void>.delayed(Duration.zero);
  } while (PostHogNetworkCaptureQueue.instance.pendingRecordCount > 0 &&
      DateTime.now().isBefore(deadline));
  await Future<void>.delayed(Duration.zero);
}

Future<void> _untilFetched(_FakeAdapter adapter, int fetches) async {
  while (adapter.fetches < fetches) {
    await _settle();
  }
}

DioException _connectionError(RequestOptions options) =>
    DioException.connectionError(requestOptions: options, reason: 'down');

class _ReadOnlyStreamBody extends ResponseBody {
  _ReadOnlyStreamBody(super.stream, super.statusCode, {super.headers});

  @override
  set stream(Stream<Uint8List> value) => throw StateError('read-only');
}

class _ThrowingRedirectsBody extends ResponseBody {
  _ThrowingRedirectsBody()
      : super(
          Stream.value(utf8.encode('{"ok":true}')),
          200,
          headers: {
            'content-type': ['application/json'],
          },
        );

  @override
  List<RedirectRecord>? get redirects => throw StateError('redirects');
}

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
    PostHogNetworkCaptureState.instance.resetForTesting();
    PostHogNetworkCaptureQueue.instance.clear();
    PosthogFlutterPlatformInterface.instance = previous;
  });

  Dio newDio(HttpClientAdapter adapter,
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

  test('does not record URL credentials', () async {
    await newDio(_FakeAdapter())
        .get<Object?>('https://user:secret@example.com/a?b=1');

    expect(platform.calls.single.url.toString(), 'https://example.com/a?b=1');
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

  group('network headers and bodies', () {
    Future<void> configureReplay({
      bool localHeaders = true,
      bool localBodies = true,
      bool remoteHeaders = true,
      bool remoteBodies = true,
      String host = 'https://us.i.posthog.com',
      PostHogCapturedNetworkRequest? Function(PostHogCapturedNetworkRequest)?
          maskCallback,
    }) async {
      final config = PostHogConfig('test_project_token')
        ..host = host
        ..sessionReplayConfig.captureNetworkHeaders = localHeaders
        ..sessionReplayConfig.captureNetworkBodies = localBodies
        ..sessionReplayConfig.maskCapturedNetworkRequest = maskCallback;
      await Posthog().setup(config);
      PostHogNetworkCaptureState.instance.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: remoteHeaders,
        remoteNetworkBodies: remoteBodies,
      );
    }

    tearDown(() async {
      await Posthog().close();
    });

    test('captures, lowercases, joins, and redacts headers without mutation',
        () async {
      await configureReplay(localBodies: false, remoteBodies: false);
      final reqHeaders = <String, Object?>{
        'X-Custom': ['one', 'two'],
        'Authorization': 'Bearer secret',
        'Location': 'https://example.com/callback?code=123',
        'X-Firebase-AppCheck': 'appcheck-val',
        'X-JWT': 'eyJ.abc.def',
        'Content-Location': '/items/1',
        'X-User-Location': 'NYC',
      };
      final responseHeaders = <String, List<String>>{
        'Set-Cookie': ['a=1', 'b=2'],
        'X-Multi': ['alpha', 'beta'],
        'Location': ['https://example.com/next?token=xyz'],
        'Content-Location': ['/resolved/1'],
        'X-User-Location': ['LDN'],
        'Content-Length': ['2'],
      };
      final dio = newDio(_FakeAdapter(headers: responseHeaders));

      await dio.get<Object?>(
        'https://example.com/headers',
        options: Options(headers: reqHeaders),
      );
      await _drainMacrotasks();

      expect(reqHeaders['Authorization'], 'Bearer secret');
      expect(responseHeaders['Set-Cookie'], ['a=1', 'b=2']);
      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.requestHeaders?['x-custom'], 'one, two');
      expect(call.requestHeaders?['authorization'], 'redacted');
      expect(call.requestHeaders?['location'], 'redacted');
      expect(call.requestHeaders?['x-firebase-appcheck'], 'redacted');
      expect(call.requestHeaders?['x-jwt'], 'redacted');
      expect(call.requestHeaders?['content-location'], '/items/1');
      expect(call.requestHeaders?['x-user-location'], 'NYC');
      expect(call.responseHeaders?['set-cookie'], 'redacted');
      expect(call.responseHeaders?['x-multi'], 'alpha, beta');
      expect(call.responseHeaders?['location'], 'redacted');
      expect(call.responseHeaders?['content-location'], '/resolved/1');
      expect(call.responseHeaders?['x-user-location'], 'LDN');
    });

    test(
        'captures String, Map JSON, and Uint8List bodies and omits fields-only FormData',
        () async {
      await configureReplay();
      final dio = newDio(_FakeAdapter());

      await dio.post<Object?>('https://example.com/str', data: 'hello world');
      await dio.post<Object?>('https://example.com/map', data: {'ok': true});
      await dio.post<Object?>(
        'https://example.com/bytes',
        data: Uint8List.fromList(utf8.encode('raw bytes')),
      );
      await dio.post<Object?>(
        'https://example.com/form',
        data: FormData.fromMap({'a': '1', 'b': 'two'}),
      );
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(
        platform.calls.map((c) => c.requestBody).toList(),
        ['hello world', '{"ok":true}', 'raw bytes', null],
      );
    });

    test('captures List<int> as JSON wire text and Uint8List as raw UTF-8 text',
        () async {
      await configureReplay();
      final adapter = _FakeAdapter();
      final dio = newDio(adapter);

      await dio.post<Object?>(
        'https://example.com/list-small',
        data: [1, 2, 3],
        options: Options(contentType: Headers.jsonContentType),
      );
      await dio.post<Object?>(
        'https://example.com/list-ascii',
        data: [65, 66, 67],
        options: Options(contentType: Headers.jsonContentType),
      );
      await dio.post<Object?>(
        'https://example.com/list-wide',
        data: [321, 322, 323],
        options: Options(contentType: Headers.jsonContentType),
      );
      await dio.post<Object?>(
        'https://example.com/uint8',
        data: Uint8List.fromList(utf8.encode('raw utf8')),
      );
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(
        adapter.requestBodiesSeen.map(utf8.decode).toList(),
        ['[1,2,3]', '[65,66,67]', '[321,322,323]', 'raw utf8'],
      );
      expect(
        platform.calls.map((c) => c.requestBody).toList(),
        ['[1,2,3]', '[65,66,67]', '[321,322,323]', 'raw utf8'],
      );
    });

    test(
        'captures wire bytes from custom encrypting Transformer and requestEncoder',
        () async {
      await configureReplay();

      final encryptAdapter = _FakeAdapter();
      final encryptDio = newDio(encryptAdapter)
        ..transformer = _EncryptingTransformer();
      await encryptDio.post<Object?>(
        'https://example.com/encrypted',
        data: {'secret': 'plaintext'},
      );

      final encoderAdapter = _FakeAdapter();
      final encoderDio = newDio(encoderAdapter);
      await encoderDio.post<Object?>(
        'https://example.com/encoded',
        data: {'plain': true},
        options: Options(
          requestEncoder: (request, options) =>
              utf8.encode('ENC:${base64Url.encode(utf8.encode(request))}'),
        ),
      );
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(platform.calls, hasLength(2));
      final expectedCipher =
          'CIPHER:${base64Url.encode(utf8.encode('{"secret":"plaintext"}'))}';
      expect(
        utf8.decode(encryptAdapter.requestBodiesSeen.single),
        expectedCipher,
      );
      expect(platform.calls[0].requestBody, expectedCipher);

      final expectedEncoded =
          'ENC:${base64Url.encode(utf8.encode('{"plain":true}'))}';
      expect(
        utf8.decode(encoderAdapter.requestBodiesSeen.single),
        expectedEncoded,
      );
      expect(platform.calls[1].requestBody, expectedEncoded);
    });

    group('a request stream sent more than once', () {
      Future<void> sendTwice(
        Stream<Uint8List> source,
        Future<void> Function(Stream<Uint8List> requestStream) send,
      ) async {
        await configureReplay();
        final response =
            await newDio(_SendingAdapter(send)).httpClientAdapter.fetch(
                  RequestOptions(
                    path: 'https://example.com/resend',
                    method: 'POST',
                    data: 'in memory',
                    contentType: Headers.textPlainContentType,
                  ),
                  source,
                  null,
                );
        await response.stream.drain<void>();
        await _drainMacrotasks();
        expect(platform.calls, hasLength(1));
      }

      // Emits 'body 1' to the first listener, 'body 2' to the second, and so on.
      Stream<Uint8List> numberedBodies() {
        var listens = 0;
        return Stream.multi((controller) {
          controller
            ..add(utf8.encode('body ${++listens}'))
            ..close();
        });
      }

      test('reaches the inner adapter each time and is recorded once',
          () async {
        await configureReplay();
        final sent = <String>[];
        final dio = newDio(
          _SendingAdapter((requestStream) async {
            try {
              sent.add(await utf8.decodeStream(requestStream));
              throw StateError('first transport failed');
            } on StateError {
              sent.add(await utf8.decodeStream(requestStream));
            }
          }),
        );

        final response =
            await dio.post<Object?>('https://example.com', data: {'a': 1});
        await _drainMacrotasks();

        expect(response.statusCode, 200);
        expect(sent, ['{"a":1}', '{"a":1}']);
        expect(platform.calls.single.requestBody, '{"a":1}');
      });

      test('records the body that completed last', () async {
        await sendTwice(numberedBodies(), (requestStream) async {
          await requestStream.drain<void>();
          await requestStream.drain<void>();
        });

        expect(platform.calls.single.requestBody, 'body 2');
      });

      test('records the whole body after a partial first send', () async {
        final source = Stream.fromIterable([
          utf8.encode('in '),
          utf8.encode('memory'),
        ]);
        await sendTwice(source, (requestStream) async {
          await requestStream.first;
          await requestStream.drain<void>();
        });

        expect(platform.calls.single.requestBody, 'in memory');
      });

      test('keeps the sent body when a later send is cancelled', () async {
        await sendTwice(numberedBodies(), (requestStream) async {
          await requestStream.drain<void>();
          await requestStream.listen(null).cancel();
        });

        expect(platform.calls.single.requestBody, 'body 1');
      });

      test('keeps the sent body when a later send fails', () async {
        var listens = 0;
        final failure = StateError('source failed');
        final source = Stream<Uint8List>.multi((controller) {
          controller.add(utf8.encode('body'));
          if (++listens == 2) controller.addError(failure);
          controller.close();
        });
        await sendTwice(source, (requestStream) async {
          await requestStream.drain<void>();
          await expectLater(
            requestStream.drain<void>(),
            throwsA(same(failure)),
          );
        });

        expect(platform.calls.single.requestBody, 'body');
      });

      test('keeps the body of a send that outruns a cancelled one', () async {
        await sendTwice(numberedBodies(), (requestStream) async {
          final first = requestStream.drain<void>();
          final second = requestStream.listen(null)..pause();
          await first;
          await second.cancel();
        });

        expect(platform.calls.single.requestBody, 'body 1');
      });

      for (final isBroadcast in [true, false]) {
        test('is broadcast like its source ($isBroadcast)', () async {
          final source = Stream<Uint8List>.multi(
            (controller) => controller.close(),
            isBroadcast: isBroadcast,
          );
          await sendTwice(source, (requestStream) async {
            expect(requestStream.isBroadcast, isBroadcast);
          });
        });
      }

      test('fails with the error of a source that allows one listener',
          () async {
        final source = StreamController<Uint8List>()
          ..add(utf8.encode('body'))
          ..close();
        await sendTwice(source.stream, (requestStream) async {
          expect(source.hasListener, isFalse);
          await requestStream.drain<void>();
          await expectLater(requestStream.drain<void>(), throwsStateError);
        });

        expect(platform.calls.single.requestBody, 'body');
      });
    });

    test('skips FormData with files, Stream, and gzip request bodies',
        () async {
      await configureReplay();
      var streamListened = false;
      final dio = newDio(_FakeAdapter());

      final fileForm = FormData()
        ..fields.add(const MapEntry('name', 'doc'))
        ..files.add(
          MapEntry(
            'file',
            MultipartFile.fromBytes([1, 2, 3], filename: 'a.bin'),
          ),
        );
      await dio.post<Object?>('https://example.com/file', data: fileForm);

      final requestStream = Stream<List<int>>.multi((controller) {
        streamListened = true;
        controller.add(utf8.encode('streamed'));
        controller.close();
      });
      final streamResult = await dio.httpClientAdapter.fetch(
        RequestOptions(
          path: 'https://example.com/stream',
          method: 'POST',
          data: requestStream,
        ),
        null,
        null,
      );
      await streamResult.stream.drain<void>();
      await dio.post<Object?>(
        'https://example.com/gzip-req',
        data: 'plain text',
        options: Options(headers: {'Content-Encoding': 'gzip'}),
      );
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(streamListened, isFalse);
      expect(platform.calls, hasLength(3));
      expect(platform.calls.every((c) => c.requestBody == null), isTrue);
    });

    test('tees chunked response until EOF with duration covering body read',
        () async {
      await configureReplay();
      final controller = StreamController<Uint8List>();
      final body = ResponseBody(
        controller.stream,
        200,
        headers: {
          'content-type': ['text/plain'],
          'content-length': ['10'],
        },
      );
      final dio = newDio(_FakeAdapter(body: body));

      final result = await dio.httpClientAdapter.fetch(
          RequestOptions(path: 'https://example.com/chunked'), null, null);
      await _drainMacrotasks();
      expect(platform.calls, isEmpty);

      final chunksFuture = result.stream.toList();
      controller.add(Uint8List.fromList(utf8.encode('hello ')));
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(platform.calls, isEmpty);
      controller.add(Uint8List.fromList(utf8.encode('back')));
      await controller.close();
      final chunks = await chunksFuture;
      await _drainMacrotasks();

      expect(utf8.decode(chunks.expand((c) => c).toList()), 'hello back');
      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.transferSize, 10);
      expect(call.responseBody, 'hello back');
      expect(call.duration >= const Duration(milliseconds: 20), isTrue);
    });

    test('a response stream that was already read fails instead of hanging',
        () async {
      await configureReplay();
      fakeAsync((async) {
        final source = Stream.value(utf8.encode('body'))..listen(null);
        final dio = newDio(
          _FakeAdapter(
            body: ResponseBody(
              source,
              200,
              headers: {
                'content-type': ['text/plain'],
              },
            ),
          ),
        );
        Object? failure;
        final uncaught = <Object>[];
        runZonedGuarded(
          () => dio
              .get<Object?>('https://example.com/read')
              .then<void>((_) {}, onError: (Object e) => failure = e),
          (error, _) => uncaught.add(error),
        );
        async.elapse(Duration.zero);

        expect(
          failure,
          isA<DioException>().having((e) => e.error, 'error', isStateError),
        );
        expect(uncaught, isEmpty);
        expect(platform.calls, hasLength(1));
        expect(platform.calls.single.statusCode, 200);
        expect(platform.calls.single.responseBody, isNull);
      });
    });

    test('early cancel drops partial body and omits transferSize', () async {
      await configureReplay();
      final controller = StreamController<Uint8List>();
      final cancelCompleter = Completer<void>();
      final body = ResponseBody(
        controller.stream,
        200,
        headers: {
          'content-type': ['text/plain'],
          'content-length': ['100'],
        },
      );
      final dio = newDio(_FakeAdapter(body: body));

      final result = await dio.httpClientAdapter.fetch(
        RequestOptions(path: 'https://example.com/cancel-body'),
        null,
        cancelCompleter.future,
      );
      final firstChunk = Completer<void>();
      final sub = result.stream.listen((_) {
        if (!firstChunk.isCompleted) firstChunk.complete();
      });
      controller.add(Uint8List.fromList(utf8.encode('partial')));
      await firstChunk.future;
      cancelCompleter.complete();
      await sub.cancel();
      await _drainMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.transferSize, isNull);
      expect(call.responseBody, isNull);
    });

    test(
        'mid-body stream error forwards original error and omits body and size',
        () async {
      await configureReplay();
      final failure = StateError('stream boom');
      final controller = StreamController<Uint8List>();
      final body = ResponseBody(
        controller.stream,
        206,
        headers: {
          'content-type': ['text/plain'],
          'content-length': ['50'],
        },
      );
      final dio = newDio(_FakeAdapter(body: body));

      final result = await dio.httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com/err'), null, null);
      Object? caught;
      final done = Completer<void>();
      result.stream.listen(
        (_) {},
        onError: (Object e) {
          caught = e;
          done.complete();
        },
      );
      controller.add(Uint8List.fromList(utf8.encode('part')));
      controller.addError(failure);
      await done.future;
      await controller.close();
      await _drainMacrotasks();

      expect(caught, same(failure));
      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 206);
      expect(call.transferSize, isNull);
      expect(call.responseBody, isNull);
    });

    group('a response Dio rejects without reading', () {
      Future<ResponseBody> rejected(int status) async =>
          ResponseBody.fromString(
            '{"error":"boom"}',
            status,
            headers: {
              'content-type': ['application/json'],
              'content-length': ['16'],
            },
          );

      Future<RequestOptions> send(
        int status, {
        required bool receiveDataWhenStatusError,
        ResponseType responseType = ResponseType.json,
        ValidateStatus? validateStatus,
      }) async {
        final dio = newDio(_FakeAdapter(body: await rejected(status)));
        final options = Options(
          method: 'POST',
          receiveDataWhenStatusError: receiveDataWhenStatusError,
          responseType: responseType,
          validateStatus: validateStatus,
        ).compose(dio.options, 'https://example.com/a', data: {'q': 'x'});
        try {
          await dio.fetch<Object?>(options);
        } on DioException catch (_) {}
        await _drainMacrotasks();
        return options;
      }

      for (final responseType in [ResponseType.json, ResponseType.stream]) {
        test('is recorded once without a response body ($responseType)',
            () async {
          await configureReplay();
          var validations = 0;
          bool validateStatus(int? status) {
            validations++;
            return false;
          }

          final options = await send(
            500,
            receiveDataWhenStatusError: false,
            responseType: responseType,
            validateStatus: validateStatus,
          );

          final call = platform.calls.single;
          expect(call.statusCode, 500);
          expect(call.requestBody, '{"q":"x"}');
          expect(call.responseHeaders?['content-type'], 'application/json');
          expect(call.responseBody, isNull);
          expect(call.transferSize, isNull);
          expect(validations, 1);
          expect(options.validateStatus, same(validateStatus));
        });
      }

      test('is recorded once when validateStatus throws', () async {
        await configureReplay();

        await send(
          500,
          receiveDataWhenStatusError: true,
          validateStatus: (_) => throw StateError('validator'),
        );

        expect(platform.calls.single.statusCode, 500);
        expect(platform.calls.single.responseBody, isNull);
        expect(platform.calls.single.transferSize, isNull);
      });

      test('keeps the body of an accepted response', () async {
        await configureReplay();

        await send(200, receiveDataWhenStatusError: false);

        expect(platform.calls.single.responseBody, '{"error":"boom"}');
      });
    });

    group('unread response', () {
      late StreamController<Uint8List> source;
      late ResponseBody response;

      void sendRequest(FakeAsync async, {Future<void>? cancelFuture}) {
        source = StreamController<Uint8List>();
        final dio = newDio(
          _FakeAdapter(
            body: ResponseBody(
              source.stream,
              500,
              headers: {
                'content-type': ['text/plain'],
                'content-length': ['4'],
              },
            ),
          ),
        );
        unawaited(
          dio.httpClientAdapter
              .fetch(
                RequestOptions(
                  path: 'https://example.com/unread',
                  method: 'POST',
                  data: 'req-body',
                ),
                null,
                cancelFuture,
              )
              .then((value) => response = value),
        );
        async.flushMicrotasks();
      }

      test('is never recorded', () async {
        await configureReplay();
        fakeAsync((async) {
          sendRequest(async);
          async.elapse(const Duration(hours: 1));

          expect(platform.calls, isEmpty);
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('read late is recorded once with its body at the end', () async {
        await configureReplay();
        fakeAsync((async) {
          sendRequest(async);
          async.elapse(const Duration(hours: 1));
          List<Uint8List>? chunks;
          unawaited(response.stream.toList().then((v) => chunks = v));
          source.add(utf8.encode('la'));
          async.elapse(Duration.zero);
          expect(platform.calls, isEmpty);

          source.add(utf8.encode('te'));
          unawaited(source.close());
          async.elapse(const Duration(hours: 1));

          expect(chunks?.map(utf8.decode), ['la', 'te']);
          final call = platform.calls.single;
          expect(call.statusCode, 500);
          expect(call.requestBody, 'req-body');
          expect(call.responseBody, 'late');
          expect(call.transferSize, 4);
        });
      });

      test('is recorded at once when the request is cancelled', () async {
        await configureReplay();
        fakeAsync((async) {
          final cancel = Completer<void>();
          final clock = Stopwatch()..start();
          sendRequest(async, cancelFuture: cancel.future);
          final untilHeaders = clock.elapsed;
          // The session clock is real, so only real time tells the headers and
          // the cancel apart.
          while (clock.elapsed <= untilHeaders * 2) {}
          cancel.complete();
          async.elapse(Duration.zero);

          expect(platform.calls, hasLength(1));
          expect(platform.calls.single.statusCode, 500);
          expect(platform.calls.single.responseBody, isNull);
          expect(platform.calls.single.transferSize, isNull);
          expect(platform.calls.single.duration, greaterThan(untilHeaders));
        });
      });

      for (final (name, invalidate) in [
        ('stopSessionRecording', () => Posthog().stopSessionRecording()),
        ('optOut', () => Posthog().optOut()),
        ('reset', () => Posthog().reset()),
      ]) {
        test('is dropped when read after $name()', () async {
          await configureReplay();
          fakeAsync((async) {
            sendRequest(async);
            invalidate().ignore();
            async.elapse(Duration.zero);
            List<Uint8List>? chunks;
            unawaited(response.stream.toList().then((v) => chunks = v));
            source.add(utf8.encode('late'));
            unawaited(source.close());
            async.elapse(Duration.zero);

            expect(chunks?.map(utf8.decode), ['late']);
            expect(platform.calls, isEmpty);
          });
        });
      }

      test('is recorded at once when its stream cannot be replaced', () async {
        await configureReplay();
        fakeAsync((async) {
          final body = _ReadOnlyStreamBody(
            Stream.value(utf8.encode('body')),
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          );
          ResponseBody? result;
          unawaited(
            newDio(_FakeAdapter(body: body))
                .httpClientAdapter
                .fetch(RequestOptions(path: 'https://example.com'), null, null)
                .then((value) => result = value),
          );
          async.elapse(Duration.zero);

          expect(result, same(body));
          expect(platform.calls, hasLength(1));
          expect(platform.calls.single.statusCode, 200);
          expect(platform.calls.single.responseBody, isNull);
        });
      });
    });

    test('a full Content-Length body is kept when the app cancels before done',
        () async {
      await configureReplay();
      final source = StreamController<Uint8List>();
      final body = ResponseBody(
        source.stream,
        200,
        headers: {
          'content-type': ['application/json'],
          'content-encoding': ['identity'],
          'content-length': ['11'],
        },
      );

      final result =
          await newDio(_FakeAdapter(body: body)).httpClientAdapter.fetch(
                RequestOptions(
                  path: 'https://example.com/first',
                  headers: {'content-length': '8'},
                ),
                null,
                null,
              );
      source.add(utf8.encode('{"ok":true}'));
      final first = await result.stream.first;
      await source.close();
      await _drainMacrotasks();

      expect(utf8.decode(first), '{"ok":true}');
      final call = platform.calls.single;
      expect(call.responseBody, '{"ok":true}');
      expect(call.transferSize, 19);
    });

    test('an encoded body does not end at its compressed Content-Length',
        () async {
      await configureReplay();
      final source = StreamController<Uint8List>();
      final body = ResponseBody(
        source.stream,
        200,
        headers: {
          'content-type': ['text/plain'],
          'content-encoding': ['gzip'],
          'content-length': ['2'],
        },
      );

      final result = await newDio(_FakeAdapter(body: body))
          .httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com/gz'), null, null);
      final done = result.stream.drain<void>();
      source.add(utf8.encode('ok'));
      await _drainMacrotasks();
      expect(platform.calls, isEmpty);
      source.add(utf8.encode(' more'));
      await source.close();
      await done;
      await _drainMacrotasks();

      expect(platform.calls.single.responseBody, 'ok more');
    });

    group('redirects', () {
      Future<_Call> callAfter(ResponseBody body) async {
        await configureReplay();
        final result =
            await newDio(_FakeAdapter(body: body)).httpClientAdapter.fetch(
                  RequestOptions(path: 'https://api.example.com/r'),
                  null,
                  null,
                );
        await result.stream.drain<void>();
        await _drainMacrotasks();
        return platform.calls.single;
      }

      ResponseBody redirected(List<String>? locations) => ResponseBody(
            Stream.value(utf8.encode('{"ok":true}')),
            200,
            headers: {
              'content-type': ['application/json'],
            },
            redirects: locations
                ?.map((l) => RedirectRecord(302, 'GET', Uri.parse(l)))
                .toList(),
          );

      for (final (name, locations, expected) in [
        (
          'a denied host',
          ['https://api.segment.io/x'],
          'api.segment.io is in deny list',
        ),
        (
          'a relative hop on a denied host',
          ['https://api.segment.io/x', '/y'],
          'api.segment.io is in deny list',
        ),
        ('an allowed host', ['https://cdn.example.com/x'], '{"ok":true}'),
        ('nowhere', <String>[], '{"ok":true}'),
        ('nowhere (null)', null, '{"ok":true}'),
      ]) {
        test('to $name', () async {
          final call = await callAfter(redirected(locations));

          expect(call.responseBody, expected);
          expect(call.url, Uri.parse('https://api.example.com/r'));
        });
      }

      test('that throw omit the body and keep the response', () async {
        final call = await callAfter(_ThrowingRedirectsBody());

        expect(call.statusCode, 200);
        expect(call.responseBody, isNull);
      });
    });

    test(
        'captures transparently decompressed gzip response past compressed length',
        () async {
      await configureReplay();
      final text = '{"message":"${'x' * 90}","password":"secret"}';
      expect(utf8.encode(text).length, greaterThan(67));
      final controller = StreamController<Uint8List>();
      final body = ResponseBody(
        controller.stream,
        200,
        headers: {
          'content-type': ['application/json'],
          'content-encoding': ['gzip'],
          'content-length': ['67'],
        },
      );
      final dio = newDio(_FakeAdapter(body: body));

      final result = await dio.httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com/gz'), null, null);
      final received = result.stream.toList();
      controller.add(Uint8List.fromList(utf8.encode(text)));
      await controller.close();
      await received;
      await _drainMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(
        platform.calls.single.responseBody,
        '[SessionRecording] Response body redacted as might contain: password',
      );
    });

    test('Steps 1-3 omit or emit placeholder without wrapping response stream',
        () async {
      await configureReplay();

      for (final contentType in [
        'image/gif',
        'application/grpc+proto',
        'application/proto',
        'text/event-stream',
      ]) {
        platform.calls.clear();
        final stream = Stream<Uint8List>.fromIterable([]);
        final body = ResponseBody(
          stream,
          200,
          headers: {
            'content-type': [contentType],
          },
        );
        final dio = newDio(_FakeAdapter(body: body));
        final result = await dio.httpClientAdapter.fetch(
          RequestOptions(path: 'https://api.segment.io/v1/t'),
          null,
          null,
        );
        await _drainMacrotasks();
        expect(result.stream, same(stream), reason: contentType);
        expect(platform.calls.single.responseBody, isNull, reason: contentType);
      }

      // Step 2: denied host beats Step 3 size limit.
      platform.calls.clear();
      final deniedStream = Stream<Uint8List>.fromIterable([]);
      final deniedBody = ResponseBody(
        deniedStream,
        200,
        headers: {
          'content-type': ['application/json'],
          'content-length': ['1000001'],
        },
      );
      final deniedResult =
          await newDio(_FakeAdapter(body: deniedBody)).httpClientAdapter.fetch(
                RequestOptions(path: 'https://api.segment.io/v1/t'),
                null,
                null,
              );
      await _drainMacrotasks();
      expect(deniedResult.stream, same(deniedStream));
      expect(
        platform.calls.single.responseBody,
        'api.segment.io is in deny list',
      );

      // Step 3: declared Content-Length > 1_000_000 emits size marker without wrapping.
      platform.calls.clear();
      final bigStream = Stream<Uint8List>.fromIterable([]);
      final bigBody = ResponseBody(
        bigStream,
        200,
        headers: {
          'content-type': ['text/plain'],
          'content-length': ['1000001'],
        },
      );
      final bigResult =
          await newDio(_FakeAdapter(body: bigBody)).httpClientAdapter.fetch(
                RequestOptions(path: 'https://example.com/big'),
                null,
                null,
              );
      await _drainMacrotasks();
      expect(bigResult.stream, same(bigStream));
      expect(platform.calls.single.responseBody, bodyTooLargeMarker);
    });

    group('a request body', () {
      const denied = 'https://api.segment.io/x';
      const allowed = 'https://example.com/x';
      const deniedMarker = 'api.segment.io is in deny list';
      final exact = 'a' * maxNetworkBodyBytes;
      final over = 'a' * (maxNetworkBodyBytes + 1);
      final exactForm = {'a': 'a' * (maxNetworkBodyBytes - 2)};
      final overForm = {'a': 'a' * (maxNetworkBodyBytes - 1)};

      for (final (name, url, body, recorded) in [
        ('to a denied host', denied, '{"a":1}', deniedMarker),
        ('over the size limit', allowed, over, bodyTooLargeMarker),
        ('at the size limit', allowed, exact, exact),
      ]) {
        test('$name that Dio sends is recorded as expected', () async {
          await configureReplay();
          final adapter = _FakeAdapter();
          await newDio(adapter).post<Object?>(url, data: body);
          await _drainMacrotasks();

          expect(utf8.decode(adapter.requestBodiesSeen.single), body);
          expect(platform.calls.single.requestBody, recorded);
        });
      }

      for (final (name, url, length, marker) in [
        ('to a denied host', denied, 7, deniedMarker),
        ('over the size limit', allowed, 1000001, bodyTooLargeMarker),
      ]) {
        test('$name reaches the inner adapter without a wrapper', () async {
          await configureReplay();
          final stream = Stream.value(utf8.encode('{"a":1}'));
          Stream<Uint8List>? sent;
          final response = await newDio(
            _SendingAdapter((requestStream) async => sent = requestStream),
          ).httpClientAdapter.fetch(
                RequestOptions(
                  path: url,
                  method: 'POST',
                  headers: {Headers.contentLengthHeader: length},
                  contentType: Headers.jsonContentType,
                ),
                stream,
                null,
              );
          await response.stream.drain<void>();
          await _drainMacrotasks();

          expect(sent, same(stream));
          expect(platform.calls.single.requestBody, marker);
        });
      }

      for (final (name, url, data, contentType, recorded) in [
        ('text to a denied host', denied, '{"a":1}', null, deniedMarker),
        ('text over the limit', allowed, over, null, bodyTooLargeMarker),
        ('text at the limit', allowed, exact, null, exact),
        (
          'bytes to a denied host',
          denied,
          utf8.encode('{"a":1}'),
          null,
          deniedMarker,
        ),
        (
          'bytes over the limit',
          allowed,
          utf8.encode(over),
          null,
          bodyTooLargeMarker,
        ),
        ('bytes at the limit', allowed, utf8.encode(exact), null, exact),
        (
          'a form to a denied host',
          denied,
          {'a': '1'},
          Headers.formUrlEncodedContentType,
          deniedMarker,
        ),
        (
          'a form over the limit',
          allowed,
          overForm,
          Headers.formUrlEncodedContentType,
          bodyTooLargeMarker,
        ),
        (
          'a form at the limit',
          allowed,
          exactForm,
          Headers.formUrlEncodedContentType,
          'a=${exactForm['a']}',
        ),
      ]) {
        test('without a request stream: $name', () async {
          await configureReplay();
          final response = await newDio(_FakeAdapter()).httpClientAdapter.fetch(
                RequestOptions(
                  path: url,
                  method: 'POST',
                  data: data,
                  contentType: contentType ?? Headers.textPlainContentType,
                ),
                null,
                null,
              );
          await response.stream.drain<void>();
          await _drainMacrotasks();

          expect(platform.calls.single.requestBody, recorded);
        });
      }
    });

    test('captures 1_000_000-byte body and replaces 1_000_001-byte body',
        () async {
      await configureReplay();
      final exact = 'a' * 1000000;
      final over = 'a' * 1000001;

      await newDio(
        _FakeAdapter(
          bodyBuilder: (_) => ResponseBody.fromString(
            exact,
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          ),
        ),
      ).get<String>('https://example.com/exact');

      await newDio(
        _FakeAdapter(
          bodyBuilder: (_) => ResponseBody.fromString(
            over,
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          ),
        ),
      ).get<String>('https://example.com/over');
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(platform.calls, hasLength(2));
      expect(platform.calls[0].responseBody?.length, 1000000);
      expect(platform.calls[1].responseBody, bodyTooLargeMarker);
    });

    test(
        'defers maskCapturedNetworkRequest to a macrotask and replaces scrubber',
        () async {
      final trace = <String>[];
      await configureReplay(
        maskCallback: (record) {
          trace.add('callback');
          expect(record.responseBody, '{"password":"raw"}');
          record.responseBody = '{"password":"custom"}';
          return record;
        },
      );
      final controller = StreamController<Uint8List>();
      final dio = newDio(
        _FakeAdapter(
          body: ResponseBody(
            controller.stream,
            200,
            headers: {
              'content-type': ['application/json'],
            },
          ),
        ),
      );

      final result = await dio.httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com/cb'), null, null);
      final readDone = Completer<void>();
      final chunks = <Uint8List>[];
      result.stream.listen(
        chunks.add,
        onDone: () {
          trace.add('read-eof');
          readDone.complete();
        },
      );
      controller.add(Uint8List.fromList(utf8.encode('{"password":"raw"}')));
      await controller.close();
      await readDone.future;
      trace.add('await-resume');

      expect(
        utf8.decode(chunks.expand((c) => c).toList()),
        '{"password":"raw"}',
      );
      expect(trace, ['read-eof', 'await-resume']);
      expect(platform.calls, isEmpty);

      await _drainMacrotasks();
      expect(trace, ['read-eof', 'await-resume', 'callback']);
      expect(platform.calls.single.responseBody, '{"password":"custom"}');
    });

    test(
        'mid-stream stop drops record even after restart; remote off drops body',
        () async {
      // Mid-stream stopSessionRecording() followed by startSessionRecording().
      await configureReplay();
      final stopController = StreamController<Uint8List>();
      final stopDio = newDio(
        _FakeAdapter(
          body: ResponseBody(
            stopController.stream,
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          ),
        ),
      );
      final stopResult = await stopDio.httpClientAdapter
          .fetch(RequestOptions(path: 'https://example.com/stop'), null, null);
      final stopRead = stopResult.stream.toList();
      stopController.add(Uint8List.fromList(utf8.encode('secret')));
      await Posthog().stopSessionRecording();
      await Posthog().startSessionRecording();
      PostHogNetworkCaptureState.instance.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 1,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: true,
      );
      stopController.add(Uint8List.fromList(utf8.encode(' more')));
      await stopController.close();
      await stopRead;
      await _drainMacrotasks();
      expect(platform.calls, isEmpty);

      // Mid-stream remoteNetworkBodies = false drops body while keeping record.
      await configureReplay();
      final bodyOffController = StreamController<Uint8List>();
      final bodyOffDio = newDio(
        _FakeAdapter(
          body: ResponseBody(
            bodyOffController.stream,
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          ),
        ),
      );
      final bodyOffResult = await bodyOffDio.httpClientAdapter.fetch(
        RequestOptions(path: 'https://example.com/body-off'),
        null,
        null,
      );
      final bodyOffRead = bodyOffResult.stream.toList();
      bodyOffController.add(Uint8List.fromList(utf8.encode('partial')));
      PostHogNetworkCaptureState.instance.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: false,
      );
      bodyOffController.add(Uint8List.fromList(utf8.encode(' tail')));
      await bodyOffController.close();
      await bodyOffRead;
      await _drainMacrotasks();
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
    });

    test(
        'captures URL-encoded Map body using form-urlencoded wire format, not JSON',
        () async {
      await configureReplay();
      final adapter = _FakeAdapter();
      final dio = newDio(adapter);

      await dio.post<Object?>(
        'https://example.com/form-map',
        data: {'user': 'ada', 'greeting': 'hello world'},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      await _drainMacrotasks();

      expect(
        utf8.decode(adapter.requestBodiesSeen.single),
        'user=ada&greeting=hello+world',
      );
      expect(platform.calls, hasLength(1));
      expect(
        platform.calls.single.requestBody,
        'user=ada&greeting=hello+world',
      );
    });

    test(
        'omits a small raw gzip response body and marks one that declares over 1MB',
        () async {
      await configureReplay();
      final rawGzip = Uint8List.fromList([0x1f, 0x8b, 0x08, 0x00, 0x01, 0x02]);
      final dio = newDio(
        _FakeAdapter(
          bodyBuilder: (options) => ResponseBody.fromBytes(
            rawGzip,
            200,
            headers: {
              'content-type': ['application/json'],
              'content-encoding': ['gzip'],
              if (options.uri.path == '/gz-big') 'content-length': ['5000000'],
            },
          ),
        ),
      );

      final smallRes = await dio.get<List<int>>('https://example.com/gz-small',
          options: Options(responseType: ResponseType.bytes));
      final bigRes = await dio.get<List<int>>('https://example.com/gz-big',
          options: Options(responseType: ResponseType.bytes));
      await _drainMacrotasks();
      await _drainMacrotasks();

      expect(smallRes.data, rawGzip);
      expect(bigRes.data, rawGzip);
      expect(platform.calls, hasLength(2));
      expect(platform.calls[0].responseBody, isNull);
      expect(platform.calls[1].responseBody, bodyTooLargeMarker);
    });

    test('bodies are decoded with their declared charset', () async {
      await configureReplay();
      const contentType = 'text/plain; charset=iso-8859-1';
      final result = await newDio(
        _FakeAdapter(
          body: ResponseBody(
            Stream.value(Uint8List.fromList(latin1.encode('café'))),
            200,
            headers: {
              'content-type': [contentType],
            },
          ),
        ),
      ).httpClientAdapter.fetch(
            RequestOptions(
              path: 'https://example.com/latin1',
              method: 'POST',
              contentType: contentType,
            ),
            Stream.value(Uint8List.fromList(latin1.encode('thé'))),
            null,
          );
      await result.stream.drain<void>();
      await _drainMacrotasks();

      expect(platform.calls.single.requestBody, 'thé');
      expect(platform.calls.single.responseBody, 'café');
    });

    test('an unread gzip response that declares over 1MB is recorded at once',
        () async {
      await configureReplay();
      final stream = Stream.value(utf8.encode('{"ok":true}'));
      final result = await newDio(
        _FakeAdapter(
          body: ResponseBody(
            stream,
            200,
            headers: {
              'content-type': ['application/json'],
              'content-encoding': ['gzip'],
              'content-length': ['1000001'],
            },
          ),
        ),
      ).httpClientAdapter.fetch(
            RequestOptions(path: 'https://example.com/gz-big'),
            null,
            null,
          );
      await _drainMacrotasks();

      expect(result.stream, same(stream));
      expect(platform.calls.single.responseBody, bodyTooLargeMarker);
      expect(platform.calls.single.transferSize, 1000001);
    });

    test(
        'skips non-http(s) schemes, WebSocket upgrades, and own-ingestion URLs',
        () async {
      await configureReplay();
      final dio = newDio(_FakeAdapter());

      await dio.httpClientAdapter
          .fetch(RequestOptions(path: 'ftp://example.com/file'), null, null);
      await dio.get<Object?>(
        'https://example.com/ws',
        options: Options(headers: {'Upgrade': 'websocket'}),
      );
      await dio.post<Object?>('https://us.i.posthog.com/batch', data: '{}');
      await dio.post<Object?>('https://us.i.posthog.com/s/', data: '{}');
      await _drainMacrotasks();

      expect(platform.calls, isEmpty);
    });
  });
}

class _EncryptingTransformer extends BackgroundTransformer {
  @override
  Future<String> transformRequest(RequestOptions options) async {
    final plain = await super.transformRequest(options);
    return 'CIPHER:${base64Url.encode(utf8.encode(plain))}';
  }
}
