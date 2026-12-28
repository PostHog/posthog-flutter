import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/replay/network_capture_internal.dart';
import 'package:posthog_http/posthog_http.dart';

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

Never _failInnerSend() => throw http.ClientException('unreachable');

class _UnsizedRequest extends http.BaseRequest {
  _UnsizedRequest() : super('GET', Uri.parse('https://example.com'));

  @override
  int? get contentLength => throw StateError('contentLength');
}

class _ThrowingTriggerRequest extends http.BaseRequest with http.Abortable {
  _ThrowingTriggerRequest() : super('GET', Uri.parse('https://example.com'));

  @override
  Future<void>? get abortTrigger => throw StateError('abortTrigger');
}

class _ThrowingGetterResponse extends http.StreamedResponse {
  _ThrowingGetterResponse() : super(const Stream.empty(), 200);

  // Set after construction, which reads both getters.
  String? throwing;

  @override
  int get statusCode =>
      throwing == 'statusCode' ? throw StateError('statusCode') : 200;

  @override
  int? get contentLength =>
      throwing == 'contentLength' ? throw StateError('contentLength') : null;
}

// Throws from [url] when it is null.
class _UrlResponse extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _UrlResponse(this._url)
      : super(
          Stream.value(utf8.encode('{"ok":true}')),
          200,
          headers: {'content-type': 'application/json'},
        );

  final Uri? _url;

  @override
  Uri get url => _url ?? (throw StateError('url'));
}

// Fails the getter named by [broken], which is read only when it is wrapped.
class _BrokenGetterResponse extends http.StreamedResponse {
  _BrokenGetterResponse()
      : super(
          Stream.value(utf8.encode('{"ok":true}')),
          200,
          headers: {'content-type': 'application/json'},
        );

  // Set after construction, which reads contentLength.
  String? broken;

  T _read<T>(String getter, T value) =>
      broken == getter ? throw StateError(getter) : value;

  @override
  int? get contentLength =>
      broken == 'negative contentLength' ? -1 : super.contentLength;

  @override
  bool get isRedirect => _read('isRedirect', false);

  @override
  bool get persistentConnection => _read('persistentConnection', true);

  @override
  String? get reasonPhrase => _read('reasonPhrase', null);

  @override
  http.BaseRequest? get request => _read('request', null);
}

class _RespondingClient extends http.BaseClient {
  _RespondingClient(this.response);

  final http.StreamedResponse response;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      response;
}

class _ClosingClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      throw UnimplementedError();

  @override
  void close() => closed = true;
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
    PostHogNetworkCaptureQueue.instance.clear();
    PostHogNetworkCaptureState.instance.resetForTesting();
    PosthogFlutterPlatformInterface.instance = previous;
  });

  PostHogHttpClient clientReturning(int status, {String body = 'ok'}) =>
      PostHogHttpClient(
        inner: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return http.Response(body, status);
        }),
      );

  test('records a 200 response', () async {
    final before = DateTime.now();
    await clientReturning(200).get(Uri.parse('https://example.com/a?b=1'));
    final after = DateTime.now();

    expect(platform.calls, hasLength(1));
    final call = platform.calls.single;
    expect(call.url, Uri.parse('https://example.com/a?b=1'));
    expect(call.method, 'GET');
    expect(call.statusCode, 200);
    expect(call.startTime.isBefore(before), isFalse);
    expect(call.startTime.add(call.duration).isAfter(after), isFalse);
    expect(call.duration >= const Duration(milliseconds: 20), isTrue);
  });

  test('records the query string but not the fragment', () async {
    late Uri sent;
    final client = PostHogHttpClient(
      inner: MockClient((request) async {
        sent = request.url;
        return http.Response('', 200);
      }),
    );
    final url = Uri.parse('https://example.com/a?b=1#token');

    await client.get(url);

    expect(platform.calls.single.url.toString(), 'https://example.com/a?b=1');
    expect(sent, url);
  });

  test('does not record URL credentials', () async {
    await clientReturning(200)
        .get(Uri.parse('https://user:secret@example.com/a?b=1'));

    expect(platform.calls.single.url.toString(), 'https://example.com/a?b=1');
  });

  test('records a 500 response', () async {
    final response =
        await clientReturning(500).post(Uri.parse('https://example.com'));

    expect(response.statusCode, 500);
    expect(platform.calls.single.statusCode, 500);
    expect(platform.calls.single.method, 'POST');
  });

  test('records a client exception with a null status and rethrows it',
      () async {
    final error = http.ClientException('unreachable');
    final client = PostHogHttpClient(inner: MockClient((_) => throw error));

    await expectLater(
      client.get(Uri.parse('https://example.com')),
      throwsA(same(error)),
    );

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.statusCode, isNull);
  });

  test('keeps the original stack trace of an inner error', () async {
    final client = PostHogHttpClient(
      inner: MockClient((_) async => _failInnerSend()),
    );

    StackTrace? trace;
    try {
      await client.get(Uri.parse('https://example.com'));
    } on http.ClientException catch (_, st) {
      trace = st;
    }

    expect(trace.toString(), contains('_failInnerSend'));
  });

  test('a throwing recorder does not break the request', () async {
    platform.throwOnCapture = true;

    final response =
        await clientReturning(200).get(Uri.parse('https://example.com'));

    expect(response.statusCode, 200);
    expect(platform.calls, isEmpty);
  });

  test('a throwing recorder does not replace the request error', () async {
    platform.throwOnCapture = true;
    final error = http.ClientException('unreachable');
    final client = PostHogHttpClient(inner: MockClient((_) => throw error));

    await expectLater(
      client.get(Uri.parse('https://example.com')),
      throwsA(same(error)),
    );
  });

  test('keeps the response body readable and unchanged', () async {
    final response = await clientReturning(200, body: 'hello body')
        .get(Uri.parse('https://example.com'));

    expect(response.body, 'hello body');
  });

  group('transferSize', () {
    test('sums request and response content lengths', () async {
      await clientReturning(200, body: 'x' * 30).post(
        Uri.parse('https://example.com'),
        body: 'y' * 12,
      );

      expect(platform.calls.single.transferSize, 42);
    });

    test('uses the request length when the response length is unknown',
        () async {
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(const Stream.empty(), 200),
        ),
      );

      await client.post(Uri.parse('https://example.com'), body: 'y' * 12);

      expect(platform.calls.single.transferSize, 12);
    });

    test('uses the response length when the request length is unknown',
        () async {
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            Stream.value(utf8.encode('x' * 30)),
            200,
            contentLength: 30,
          ),
        ),
      );
      final request = http.StreamedRequest('GET', Uri.parse('https://e.com'));
      final sent = client.send(request);
      request.sink.close();
      await sent;

      expect(platform.calls.single.transferSize, 30);
    });

    test('uses the request length when the request fails', () async {
      final client = PostHogHttpClient(
        inner: MockClient((_) => throw http.ClientException('unreachable')),
      );

      await expectLater(
        client.post(Uri.parse('https://example.com'), body: 'y' * 12),
        throwsA(isA<http.ClientException>()),
      );

      expect(platform.calls.single.transferSize, 12);
    });

    for (final (method, status) in [('HEAD', 200), ('GET', 304)]) {
      test('ignores the response content length of a $method $status',
          () async {
        final client = PostHogHttpClient(
          inner: MockClient.streaming(
            (_, __) async => http.StreamedResponse(
              const Stream.empty(),
              status,
              contentLength: 30,
            ),
          ),
        );
        final request = http.Request(method, Uri.parse('https://example.com'))
          ..body = 'y' * 12;

        await client.send(request);

        expect(platform.calls.single.transferSize, 12);
      });
    }

    // MockClient would copy the response, so it can't carry overridden getters.
    PostHogHttpClient returning(http.StreamedResponse response) =>
        PostHogHttpClient(inner: _RespondingClient(response));

    test('a request whose contentLength throws is still sent and recorded',
        () async {
      final client = returning(
        http.StreamedResponse(const Stream.empty(), 200, contentLength: 30),
      );

      final response = await client.send(_UnsizedRequest());

      expect(response.statusCode, 200);
      expect(platform.calls.single.transferSize, 30);
    });

    test('a request whose contentLength throws keeps the transport error',
        () async {
      final client = PostHogHttpClient(
        inner: MockClient.streaming((_, __) => _failInnerSend()),
      );

      await expectLater(
        client.send(_UnsizedRequest()),
        throwsA(isA<http.ClientException>()),
      );

      expect(platform.calls.single.transferSize, isNull);
    });

    for (final (getter, status, size) in [
      ('contentLength', 200, 12),
      ('statusCode', null, 12),
    ]) {
      test('a response whose $getter throws is still returned and recorded',
          () async {
        final response = _ThrowingGetterResponse();
        final client = returning(response);
        response.throwing = getter;

        final request = http.Request('POST', Uri.parse('https://example.com'))
          ..body = 'y' * 12;
        expect(await client.send(request), same(response));

        expect(platform.calls.single.statusCode, status);
        expect(platform.calls.single.transferSize, size);
      });
    }

    test('is null when both content lengths are unknown', () async {
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            Stream.value(utf8.encode('ok')),
            200,
          ),
        ),
      );
      final request = http.StreamedRequest('GET', Uri.parse('https://e.com'));
      final sent = client.send(request);
      request.sink.close();
      await sent;

      expect(platform.calls.single.transferSize, isNull);
    });
  });

  test('close closes the inner client', () {
    final inner = _ClosingClient();
    PostHogHttpClient(inner: inner).close();

    expect(inner.closed, isTrue);
  });

  group('tracing headers', () {
    setUp(() => Posthog().setup(
        PostHogConfig('test_project_token')..tracingHeaders = ['example.com']));
    tearDown(() => Posthog().close());

    PostHogHttpClient capturing(List<Map<String, String>> seen) =>
        PostHogHttpClient(
          inner: MockClient((request) async {
            final lower = {
              for (final e in request.headers.entries)
                e.key.toLowerCase(): e.value,
            };
            expect(lower, hasLength(request.headers.length));
            seen.add(lower);
            return http.Response('ok', 200);
          }),
        );

    test('are added to a request to a listed host', () async {
      final seen = <Map<String, String>>[];
      await capturing(seen).get(Uri.parse('https://example.com/a'));

      expect(seen.single, containsPair('x-posthog-distinct-id', 'user-123'));
      expect(seen.single, containsPair('x-posthog-session-id', 'session-123'));
      expect(platform.calls, hasLength(1));
    });

    test('are not added to a request to an unlisted host', () async {
      final seen = <Map<String, String>>[];
      await capturing(seen).get(Uri.parse('https://other.example/a'));

      expect(seen.single.keys, isNot(contains(startsWith('x-posthog-'))));
    });

    test('replace a stale value set with other casing', () async {
      final seen = <Map<String, String>>[];
      await capturing(seen).get(
        Uri.parse('https://example.com/a'),
        headers: {'x-PostHog-Distinct-Id': 'stale'},
      );

      expect(seen.single, containsPair('x-posthog-distinct-id', 'user-123'));
    });
  });

  group('headers and bodies', () {
    Future<void> flushMacrotasks() async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      do {
        await Future<void>.delayed(Duration.zero);
      } while (PostHogNetworkCaptureQueue.instance.pendingRecordCount > 0 &&
          DateTime.now().isBefore(deadline));
      await Future<void>.delayed(Duration.zero);
    }

    Future<void> enableReplayPayloads({
      bool captureHeaders = true,
      bool captureBodies = true,
      bool remoteTiming = true,
      bool remoteHeaders = true,
      bool remoteBodies = true,
      PostHogCapturedNetworkRequest? Function(PostHogCapturedNetworkRequest)?
          maskCapturedNetworkRequest,
      String? host,
    }) async {
      final config = PostHogConfig('test_project_token');
      if (host != null) config.host = host;
      config.sessionReplay = true;
      config.sessionReplayConfig
        ..captureNetworkTelemetry = true
        ..captureNetworkHeaders = captureHeaders
        ..captureNetworkBodies = captureBodies
        ..maskCapturedNetworkRequest = maskCapturedNetworkRequest;
      await Posthog().setup(config);
      PostHogNetworkCaptureState.instance.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: remoteTiming,
        remoteNetworkHeaders: remoteHeaders,
        remoteNetworkBodies: remoteBodies,
      );
    }

    tearDown(() async {
      await Posthog().close();
      PostHogNetworkCaptureQueue.instance.clear();
      PostHogNetworkCaptureState.instance.resetForTesting();
    });

    test('captures, lowercases, and redacts sensitive request/response headers',
        () async {
      await enableReplayPayloads(captureHeaders: true, captureBodies: false);
      final client = PostHogHttpClient(
        inner: MockClient((request) async {
          return http.Response(
            '{"ok":true}',
            200,
            headers: {
              'Content-Type': 'application/json',
              'Set-Cookie': 'sid=abc',
              'Location': 'https://next.example',
              'X-Firebase-AppCheck': 'appcheck-token',
              'X-JWT': 'jwt-val',
              'Content-Location': '/items/1',
              'X-User-Location': 'NYC',
              'X-Multi': 'a, b',
            },
          );
        }),
      );

      await client.get(
        Uri.parse('https://example.com/headers'),
        headers: {
          'Authorization': 'Bearer secret',
          'X-Custom-Header': 'val',
        },
      );
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.requestHeaders?['authorization'], 'redacted');
      expect(call.requestHeaders?['x-custom-header'], 'val');
      expect(call.responseHeaders?['content-type'], 'application/json');
      expect(call.responseHeaders?['set-cookie'], 'redacted');
      expect(call.responseHeaders?['location'], 'redacted');
      expect(call.responseHeaders?['x-firebase-appcheck'], 'redacted');
      expect(call.responseHeaders?['x-jwt'], 'redacted');
      expect(call.responseHeaders?['content-location'], '/items/1');
      expect(call.responseHeaders?['x-user-location'], 'NYC');
      expect(call.responseHeaders?['x-multi'], 'a, b');
      expect(call.requestBody, isNull);
      expect(call.responseBody, isNull);
    });

    test(
        'captures http.Request body and skips StreamedRequest/MultipartRequest',
        () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: MockClient((request) async {
          return http.Response(
            '{"status":"ok"}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      await client.post(
        Uri.parse('https://example.com/json'),
        headers: {'content-type': 'application/json'},
        body: '{"hello":"world"}',
      );

      final streamed =
          http.StreamedRequest('POST', Uri.parse('https://example.com/stream'));
      streamed.headers['content-type'] = 'text/plain';
      streamed.sink.add(utf8.encode('stream-body'));
      unawaited(streamed.sink.close());
      final streamedRes = await client.send(streamed);
      await streamedRes.stream.drain<void>();

      final multipart = http.MultipartRequest(
        'POST',
        Uri.parse('https://example.com/multi'),
      )..fields['name'] = 'alice';
      final multipartRes = await client.send(multipart);
      await multipartRes.stream.drain<void>();

      await flushMacrotasks();

      expect(platform.calls, hasLength(3));
      expect(platform.calls[0].requestBody, '{"hello":"world"}');
      expect(platform.calls[0].responseBody, '{"status":"ok"}');
      expect(platform.calls[1].requestBody, isNull);
      expect(platform.calls[2].requestBody, isNull);
    });

    test('omits gzip-encoded request body in Step 1', () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: MockClient((request) async => http.Response('ok', 200)),
      );

      final request = http.Request('POST', Uri.parse('https://example.com/gz'))
        ..headers['content-encoding'] = 'gzip'
        ..headers['content-type'] = 'application/json'
        ..bodyBytes = Uint8List.fromList([1, 2, 3, 4]);
      final response = await client.send(request);
      await response.stream.drain<void>();
      await flushMacrotasks();

      expect(platform.calls.single.requestBody, isNull);
      expect(platform.calls.single.responseBody, 'ok');
    });

    test('holds chunked response body until EOF', () async {
      await enableReplayPayloads();
      final controller = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            controller.stream,
            200,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/chunked')),
      );
      final chunks = <String>[];
      final done = response.stream
          .listen((c) => chunks.add(utf8.decode(c)))
          .asFuture<void>();

      controller.add(utf8.encode('hello '));
      await flushMacrotasks();
      expect(platform.calls, isEmpty);

      controller.add(utf8.encode('world'));
      await controller.close();
      await done;
      await flushMacrotasks();

      expect(chunks.join(), 'hello world');
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.responseBody, 'hello world');
      expect(platform.calls.single.statusCode, 200);
    });

    test('early cancel drops partial response body and omits transferSize',
        () async {
      await enableReplayPayloads();
      final controller = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            controller.stream,
            200,
            contentLength: 100,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/cancel')),
      );
      final firstChunk = Completer<void>();
      final sub = response.stream.listen((_) {
        if (!firstChunk.isCompleted) firstChunk.complete();
      });

      controller.add(utf8.encode('partial'));
      await firstChunk.future;
      await sub.cancel();
      await controller.close();
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    test('mid-body stream error forwards error unchanged and omits body/size',
        () async {
      await enableReplayPayloads();
      final boom = StateError('stream exploded');
      final controller = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            controller.stream,
            200,
            contentLength: 50,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/err')),
      );
      Object? caught;
      final done = Completer<void>();
      response.stream.listen(
        (_) {},
        onError: (Object e) {
          caught = e;
        },
        onDone: done.complete,
      );

      controller.add(utf8.encode('before-error'));
      controller.addError(boom);
      await controller.close();
      await done.future;
      await flushMacrotasks();

      expect(caught, same(boom));
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    group('unread response', () {
      late StreamController<List<int>> source;
      late http.StreamedResponse response;

      void sendRequest(FakeAsync async) {
        source = StreamController<List<int>>();
        final client = PostHogHttpClient(
          inner: MockClient.streaming(
            (_, __) async => http.StreamedResponse(
              source.stream,
              500,
              contentLength: 4,
              headers: {'content-type': 'text/plain'},
            ),
          ),
        );
        final request =
            http.Request('POST', Uri.parse('https://example.com/unread'))
              ..body = 'req-body';
        unawaited(client.send(request).then((value) => response = value));
        async.flushMicrotasks();
      }

      test('is never recorded', () async {
        await enableReplayPayloads();
        fakeAsync((async) {
          sendRequest(async);
          async.elapse(const Duration(hours: 1));

          expect(platform.calls, isEmpty);
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('read late is recorded once with its body at the end', () async {
        await enableReplayPayloads();
        fakeAsync((async) {
          sendRequest(async);
          async.elapse(const Duration(hours: 1));
          String? body;
          unawaited(response.stream.bytesToString().then((v) => body = v));
          source.add(utf8.encode('la'));
          async.elapse(Duration.zero);
          expect(platform.calls, isEmpty);

          source.add(utf8.encode('te'));
          unawaited(source.close());
          async.elapse(const Duration(hours: 1));

          expect(body, 'late');
          final call = platform.calls.single;
          expect(call.statusCode, 500);
          expect(call.requestBody, 'req-body');
          expect(call.responseBody, 'late');
          expect(call.transferSize, 12);
        });
      });

      for (final (name, invalidate) in [
        ('stopSessionRecording', () => Posthog().stopSessionRecording()),
        ('optOut', () => Posthog().optOut()),
        ('reset', () => Posthog().reset()),
      ]) {
        test('is dropped when read after $name()', () async {
          await enableReplayPayloads();
          fakeAsync((async) {
            sendRequest(async);
            invalidate().ignore();
            async.elapse(Duration.zero);
            String? body;
            unawaited(response.stream.bytesToString().then((v) => body = v));
            source.add(utf8.encode('late'));
            unawaited(source.close());
            async.elapse(Duration.zero);

            expect(body, 'late');
            expect(platform.calls, isEmpty);
          });
        });
      }
    });

    test('a full Content-Length body is kept when the app cancels before done',
        () async {
      await enableReplayPayloads();
      final source = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            source.stream,
            200,
            contentLength: 11,
            headers: {
              'content-type': 'application/json',
              'content-encoding': 'identity',
            },
          ),
        ),
      );

      final response = await client.send(
        http.Request('POST', Uri.parse('https://example.com/first'))
          ..body = 'req-body',
      );
      source.add(utf8.encode('{"ok":true}'));
      final first = await response.stream.first;
      await source.close();
      await flushMacrotasks();

      expect(utf8.decode(first), '{"ok":true}');
      final call = platform.calls.single;
      expect(call.responseBody, '{"ok":true}');
      expect(call.transferSize, 19);
    });

    test('an encoded body does not end at its compressed Content-Length',
        () async {
      await enableReplayPayloads();
      final source = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            source.stream,
            200,
            contentLength: 2,
            headers: {
              'content-type': 'text/plain',
              'content-encoding': 'gzip',
            },
          ),
        ),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/gz')),
      );
      final done = response.stream.drain<void>();
      source.add(utf8.encode('ok'));
      await flushMacrotasks();
      expect(platform.calls, isEmpty);
      source.add(utf8.encode(' more'));
      await source.close();
      await done;
      await flushMacrotasks();

      expect(platform.calls.single.responseBody, 'ok more');
    });

    for (final broken in [
      'negative contentLength',
      'isRedirect',
      'persistentConnection',
      'reasonPhrase',
      'request',
    ]) {
      test('a response that cannot be wrapped ($broken) is returned unread',
          () async {
        await enableReplayPayloads();
        final response = _BrokenGetterResponse()..broken = broken;
        final request = http.Request('POST', Uri.parse('https://example.com'))
          ..headers['content-type'] = 'text/plain'
          ..body = 'sent';

        final result = await PostHogHttpClient(
          inner: _RespondingClient(response),
        ).send(request);

        expect(result, same(response));
        expect(await result.stream.bytesToString(), '{"ok":true}');
        await flushMacrotasks();

        final call = platform.calls.single;
        expect(call.statusCode, 200);
        expect(call.requestBody, 'sent');
        expect(call.responseHeaders?['content-type'], 'application/json');
        expect(call.responseBody, isNull);
      });
    }

    for (final bodies in [false, true]) {
      test('joins repeated response headers with ", " (bodies: $bodies)',
          () async {
        await enableReplayPayloads(captureBodies: bodies);
        final client = PostHogHttpClient(
          inner: MockClient((_) async => http.Response(
                'ok',
                200,
                headers: {
                  'content-type': 'text/plain',
                  'Vary': 'Accept-Encoding,Origin',
                  'cache-control': 'private="a,b",no-store',
                  'content-location': '/items?ids=1,2',
                  'etag': '"a,b"',
                  'x-geo': '51.5,-0.12',
                },
              )),
        );

        await client.get(Uri.parse('https://example.com'));
        await flushMacrotasks();

        final headers = platform.calls.single.responseHeaders;
        expect(headers?['vary'], 'Accept-Encoding, Origin');
        expect(headers?['cache-control'], 'private="a,b",no-store');
        expect(headers?['content-location'], '/items?ids=1,2');
        expect(headers?['etag'], '"a,b"');
        expect(headers?['x-geo'], '51.5,-0.12');
      });
    }

    test('a listed content encoding still omits the response body', () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: MockClient((_) async => http.Response(
              'ok',
              200,
              headers: {
                'content-type': 'text/plain',
                'content-encoding': 'gzip, br',
              },
            )),
      );

      await client.get(Uri.parse('https://example.com'));
      await flushMacrotasks();

      expect(platform.calls.single.responseBody, isNull);
    });

    group('response url', () {
      for (final (url, expected) in [
        ('https://api.segment.io/x', 'api.segment.io is in deny list'),
        ('//api.segment.io/x', 'api.segment.io is in deny list'),
        ('https://cdn.example.com/x', '{"ok":true}'),
        ('/relative', null),
        ('https://api.example.com/r', '{"ok":true}'),
        (null, null),
      ]) {
        test('$url', () async {
          await enableReplayPayloads();
          final response = _UrlResponse(url == null ? null : Uri.parse(url));

          final result =
              await PostHogHttpClient(inner: _RespondingClient(response)).send(
            http.Request('GET', Uri.parse('https://api.example.com/r')),
          );
          expect(await result.stream.bytesToString(), '{"ok":true}');
          await flushMacrotasks();

          final call = platform.calls.single;
          expect(call.statusCode, 200);
          expect(call.responseBody, expected);
          expect(call.url, Uri.parse('https://api.example.com/r'));
        });
      }
    });

    test('an unknown final host omits only the response body', () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: _RespondingClient(_UrlResponse(Uri.parse('/relative'))),
      );

      await client.post(
        Uri.parse('https://api.example.com/r'),
        body: 'request body',
      );
      await flushMacrotasks();

      final call = platform.calls.single;
      expect(call.requestBody, 'request body');
      expect(call.responseHeaders, {'content-type': 'application/json'});
      expect(call.responseBody, isNull);
    });

    test('a denied original host keeps its marker after a relative redirect',
        () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: _RespondingClient(_UrlResponse(Uri.parse('/relative'))),
      );

      await client.get(Uri.parse('https://api.segment.io/r'));
      await flushMacrotasks();

      expect(
        platform.calls.single.responseBody,
        'api.segment.io is in deny list',
      );
    });

    test('a relative redirect on a denied host records the deny-list marker',
        () async {
      await enableReplayPayloads();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final location = switch (request.uri.path) {
          '/start' => 'http://api.segment.io/a',
          '/a' => '/b',
          _ => null,
        };
        if (location == null) {
          request.response
            ..headers.contentType = ContentType.text
            ..write('denied body');
        } else {
          request.response
            ..statusCode = 302
            ..headers.set('location', location);
        }
        await request.response.close();
      });
      final ioClient = HttpClient()
        ..connectionFactory = (url, proxyHost, proxyPort) =>
            Socket.startConnect(server.address, server.port);
      final client = PostHogHttpClient(inner: IOClient(ioClient));
      addTearDown(client.close);

      final response =
          await client.get(Uri.parse('http://api.example.com/start'));
      await flushMacrotasks();

      expect(response.body, 'denied body');
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.responseBody, 'api.segment.io is in deny list');
    });

    test('a relative redirect on an allowed host records the response body',
        () async {
      await enableReplayPayloads();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (request.uri.path == '/old') {
          request.response
            ..statusCode = 302
            ..headers.set('location', '/new');
        } else {
          request.response
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
        }
        await request.response.close();
      });
      final client = PostHogHttpClient(inner: IOClient());
      addTearDown(client.close);

      final response = await client
          .get(Uri.parse('http://${server.address.host}:${server.port}/old'));
      await flushMacrotasks();

      expect(response.body, '{"ok":true}');
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.responseBody, '{"ok":true}');
    });

    group('abort trigger', () {
      late Completer<void> trigger;
      setUp(() => trigger = Completer<void>());

      Future<http.StreamedResponse> sendToServer({
        bool endResponse = true,
      }) async {
        await enableReplayPayloads();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          request.response
            ..statusCode = 500
            ..headers.contentType = ContentType.json
            ..bufferOutput = false
            ..write('{"error":true}');
          await (endResponse
              ? request.response.close()
              : request.response.flush());
        });
        final client = PostHogHttpClient(inner: IOClient());
        addTearDown(client.close);
        return client.send(
          http.AbortableRequest(
            'POST',
            Uri.parse('http://${server.address.host}:${server.port}/x'),
            abortTrigger: trigger.future,
          )..body = 'req-body',
        );
      }

      Future<http.StreamedResponse> sendToStub(http.BaseRequest request) async {
        await enableReplayPayloads();
        return PostHogHttpClient(
          inner: _RespondingClient(
            http.StreamedResponse(
              Stream.value(utf8.encode('{"error":true}')),
              500,
              headers: {'content-type': 'application/json'},
            ),
          ),
        ).send(request);
      }

      void expectOneRecord({required String? responseBody}) {
        final call = platform.calls.single;
        expect(call.statusCode, 500);
        expect(call.responseHeaders?['content-type'], contains('json'));
        expect(call.responseBody, responseBody);
        if (responseBody == null) expect(call.transferSize, isNull);
      }

      test('before reading records the response without its body', () async {
        await sendToServer();
        await flushMacrotasks();
        expect(platform.calls, isEmpty);

        trigger.complete();
        await flushMacrotasks();

        expectOneRecord(responseBody: null);
        expect(platform.calls.single.requestBody, 'req-body');
      });

      test('while reading records the response once without its body',
          () async {
        final response = await sendToServer(endResponse: false);
        final firstChunk = Completer<void>();
        final done = Completer<void>();
        final errors = <Object>[];
        response.stream.listen(
          (_) => firstChunk.complete(),
          onError: errors.add,
          onDone: done.complete,
        );
        await firstChunk.future;

        trigger.complete();
        await done.future;
        await flushMacrotasks();

        expect(errors.single, isA<http.RequestAbortedException>());
        expectOneRecord(responseBody: null);
      });

      test('after reading keeps the one record with its body', () async {
        final response = await sendToServer();
        await response.stream.drain<void>();

        trigger.complete();
        await flushMacrotasks();

        expectOneRecord(responseBody: '{"error":true}');
      });

      // IOClient itself leaks the error of a trigger, so this uses a stub.
      test('that fails before reading records once and leaks no error',
          () async {
        await sendToStub(
          http.AbortableRequest(
            'GET',
            Uri.parse('https://example.com/x'),
            abortTrigger: trigger.future,
          ),
        );

        trigger.completeError(StateError('trigger'));
        await flushMacrotasks();

        expectOneRecord(responseBody: null);
      });

      test('that the inner client ignores keeps a body being read', () async {
        final response = await sendToStub(
          http.AbortableRequest(
            'GET',
            Uri.parse('https://example.com/x'),
            abortTrigger: trigger.future,
          ),
        );
        final body = response.stream.bytesToString();

        trigger.complete();

        expect(await body, '{"error":true}');
        await flushMacrotasks();
        expectOneRecord(responseBody: '{"error":true}');
      });

      test('whose getter throws still returns a readable response', () async {
        final response = await sendToStub(_ThrowingTriggerRequest());

        expect(await response.stream.bytesToString(), '{"error":true}');
        await flushMacrotasks();
        expectOneRecord(responseBody: null);
      });
    });

    for (final (name, url, body, recorded) in [
      (
        'to a denied host',
        'https://api.segment.io/x',
        '{"a":1}',
        'api.segment.io is in deny list',
      ),
      (
        'over the size limit',
        'https://example.com/x',
        'a' * (maxNetworkBodyBytes + 1),
        bodyTooLargeMarker,
      ),
      (
        'at the size limit',
        'https://example.com/x',
        'a' * maxNetworkBodyBytes,
        'a' * maxNetworkBodyBytes,
      ),
    ]) {
      test('a request body $name is recorded as expected', () async {
        await enableReplayPayloads();
        late String sent;
        final client = PostHogHttpClient(
          inner: MockClient((request) async {
            sent = request.body;
            return http.Response('', 204);
          }),
        );
        await client.post(Uri.parse(url), body: body);
        await flushMacrotasks();

        expect(sent, body);
        expect(platform.calls.single.requestBody, recorded);
      });
    }

    test('enforces Steps 1-3 precedence and exact 1,000,000-byte boundary',
        () async {
      await enableReplayPayloads();

      final client = PostHogHttpClient(
        inner: MockClient((request) async {
          return switch (request.url.path) {
            '/img' => http.Response.bytes(
                [1, 2, 3],
                200,
                headers: {'content-type': 'image/png'},
              ),
            '/grpc' => http.Response.bytes(
                [1, 2, 3],
                200,
                headers: {'content-type': 'application/grpc'},
              ),
            '/proto' => http.Response.bytes(
                [1, 2, 3],
                200,
                headers: {'content-type': 'application/x-protobuf'},
              ),
            '/sse' => http.Response(
                'data: hi\n\n',
                200,
                headers: {'content-type': 'text/event-stream'},
              ),
            '/deny' => http.Response(
                'secret',
                200,
                headers: {'content-type': 'text/plain'},
              ),
            '/deny-img' => http.Response.bytes(
                [1, 2, 3],
                200,
                headers: {'content-type': 'image/png'},
              ),
            '/deny-big' => http.Response(
                'a' * (maxNetworkBodyBytes + 1),
                200,
                headers: {'content-type': 'text/plain'},
              ),
            '/exact' => http.Response(
                'a' * maxNetworkBodyBytes,
                200,
                headers: {'content-type': 'text/plain'},
              ),
            '/over' => http.Response(
                'a' * (maxNetworkBodyBytes + 1),
                200,
                headers: {'content-type': 'text/plain'},
              ),
            _ => http.Response('ok', 200),
          };
        }),
      );

      await client.get(Uri.parse('https://example.com/img'));
      await client.get(Uri.parse('https://example.com/grpc'));
      await client.get(Uri.parse('https://example.com/proto'));
      await client.get(Uri.parse('https://example.com/sse'));
      await client.get(Uri.parse('https://api.segment.io/deny'));
      await client.get(Uri.parse('https://api.segment.io/deny-img'));
      await client.get(Uri.parse('https://api.segment.io/deny-big'));
      await client.get(Uri.parse('https://example.com/exact'));
      await client.get(Uri.parse('https://example.com/over'));
      await flushMacrotasks();

      expect(platform.calls, hasLength(9));
      expect(platform.calls[0].responseBody, isNull);
      expect(platform.calls[1].responseBody, isNull);
      expect(platform.calls[2].responseBody, isNull);
      expect(platform.calls[3].responseBody, isNull);
      expect(platform.calls[4].responseBody, 'api.segment.io is in deny list');
      expect(platform.calls[5].responseBody, isNull);
      expect(platform.calls[6].responseBody, 'api.segment.io is in deny list');
      expect(platform.calls[7].responseBody?.length, maxNetworkBodyBytes);
      expect(platform.calls[8].responseBody, bodyTooLargeMarker);
    });

    test('default scrubber redacts sensitive bodies when callback is null',
        () async {
      await enableReplayPayloads();
      final client = PostHogHttpClient(
        inner: MockClient((_) async => http.Response(
              '{"token":"abc"}',
              200,
              headers: {'content-type': 'application/json'},
            )),
      );

      await client.post(
        Uri.parse('https://example.com/login'),
        headers: {'content-type': 'application/json'},
        body: '{"password":"hunter2"}',
      );
      await flushMacrotasks();

      expect(
        platform.calls.single.requestBody,
        '[SessionRecording] Request body redacted as might contain: password',
      );
      expect(
        platform.calls.single.responseBody,
        '[SessionRecording] Response body redacted as might contain: token',
      );
    });

    test(
        'maskCapturedNetworkRequest runs on macrotask and replaces default scrubber',
        () async {
      var callbackCount = 0;
      await enableReplayPayloads(
        maskCapturedNetworkRequest: (req) {
          callbackCount++;
          if (req.url.endsWith('/drop')) return null;
          req.responseBody = 'custom:${req.responseBody}';
          return req;
        },
      );
      final client = PostHogHttpClient(
        inner: MockClient((_) async => http.Response(
              '{"password":"keep"}',
              200,
              headers: {'content-type': 'application/json'},
            )),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/keep')),
      );
      await response.stream.bytesToString();
      // Immediately at read-eof, callback must NOT have run yet.
      expect(callbackCount, 0);
      await Future<void>.microtask(() {});
      // Still deferred past microtasks onto a Timer.run macrotask.
      expect(callbackCount, 0);
      await flushMacrotasks();

      expect(callbackCount, 1);
      expect(
        platform.calls.single.responseBody,
        'custom:{"password":"keep"}',
      );

      await client.get(Uri.parse('https://example.com/drop'));
      await flushMacrotasks();
      expect(callbackCount, 2);
      expect(platform.calls, hasLength(1));
    });

    test(
        'mid-stream stopSessionRecording drops entire record even after restart',
        () async {
      await enableReplayPayloads();
      final controller = StreamController<List<int>>();
      final client = PostHogHttpClient(
        inner: MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            controller.stream,
            200,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );

      final response = await client.send(
        http.Request('GET', Uri.parse('https://example.com/stop')),
      );
      final done = response.stream.listen((_) {}).asFuture<void>();

      controller.add(utf8.encode('chunk1'));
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
      controller.add(utf8.encode('chunk2'));
      await controller.close();
      await done;
      await flushMacrotasks();

      expect(platform.calls, isEmpty);
    });

    test(
        'remoteNetworkBodies=false omits body while keeping timing and headers',
        () async {
      await enableReplayPayloads(remoteBodies: false);
      final client = PostHogHttpClient(
        inner: MockClient((_) async => http.Response(
              '{"secret":"nope"}',
              200,
              headers: {'content-type': 'application/json'},
            )),
      );

      await client.post(
        Uri.parse('https://example.com/no-body'),
        headers: {'content-type': 'application/json'},
        body: '{"req":"nope"}',
      );
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, isNull);
      expect(platform.calls.single.responseBody, isNull);
      expect(
        platform.calls.single.responseHeaders?['content-type'],
        'application/json',
      );
    });

    test(
        'omits a small raw gzip response body and marks one that declares over 1MB',
        () async {
      await enableReplayPayloads();
      final rawGzip = Uint8List.fromList([0x1f, 0x8b, 0x08, 0x00, 0x01, 0x02]);
      final client = PostHogHttpClient(
        inner: MockClient.streaming((request, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.value(rawGzip),
            200,
            contentLength: request.url.path == '/gz-big' ? 5000000 : null,
            headers: {
              'content-type': 'application/json',
              'content-encoding': 'gzip',
              if (request.url.path == '/gz-big') 'content-length': '5000000',
            },
          );
        }),
      );

      final smallRes = await client.send(
        http.Request('GET', Uri.parse('https://example.com/gz-small')),
      );
      final smallBytes = await smallRes.stream.toBytes();
      final bigRes = await client.send(
        http.Request('GET', Uri.parse('https://example.com/gz-big')),
      );
      final bigBytes = await bigRes.stream.toBytes();
      await flushMacrotasks();

      expect(smallBytes, rawGzip);
      expect(bigBytes, rawGzip);
      expect(platform.calls, hasLength(2));
      expect(platform.calls[0].responseBody, isNull);
      expect(platform.calls[1].responseBody, bodyTooLargeMarker);
    });

    test('bodies are decoded with their declared charset', () async {
      await enableReplayPayloads();
      const headers = {'content-type': 'text/plain; charset=iso-8859-1'};
      final response = await PostHogHttpClient(
        inner: _RespondingClient(
          http.StreamedResponse(
            Stream.value(latin1.encode('café')),
            200,
            headers: headers,
          ),
        ),
      ).send(
        http.Request('POST', Uri.parse('https://example.com/latin1'))
          ..headers.addAll(headers)
          ..bodyBytes = latin1.encode('thé'),
      );
      await response.stream.drain<void>();
      await flushMacrotasks();

      expect(platform.calls.single.requestBody, 'thé');
      expect(platform.calls.single.responseBody, 'café');
    });

    test('an unread gzip response that declares over 1MB is recorded at once',
        () async {
      await enableReplayPayloads();
      final response = http.StreamedResponse(
        Stream.value(utf8.encode('{"ok":true}')),
        200,
        contentLength: 1000001,
        headers: {
          'content-type': 'application/json',
          'content-encoding': 'gzip',
        },
      );

      final result = await PostHogHttpClient(inner: _RespondingClient(response))
          .send(http.Request('GET', Uri.parse('https://example.com/gz-big')));
      await flushMacrotasks();

      expect(result, same(response));
      expect(platform.calls.single.responseBody, bodyTooLargeMarker);
      expect(platform.calls.single.transferSize, 1000001);
    });

    test('skips WebSocket upgrade and own-ingestion URLs', () async {
      await enableReplayPayloads(host: 'https://us.i.posthog.com');
      final client = PostHogHttpClient(
        inner: MockClient((_) async => http.Response('ok', 200)),
      );

      await client.get(
        Uri.parse('https://example.com/ws'),
        headers: {'Upgrade': 'websocket'},
      );
      await client.post(
        Uri.parse('https://us.i.posthog.com/batch/'),
        body: '{}',
      );
      await flushMacrotasks();

      expect(platform.calls, isEmpty);
    });

    test(
        'preserves IOStreamedResponse and BaseResponseWithUrl across redirects when capturing bodies',
        () async {
      await enableReplayPayloads();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final finalUrl =
          Uri.parse('http://${server.address.host}:${server.port}/final');
      server.listen((request) async {
        if (request.uri.path == '/start') {
          request.response
            ..statusCode = 302
            ..headers.set('location', finalUrl.toString());
        } else {
          request.response
            ..statusCode = 200
            ..headers.set('content-type', 'text/plain')
            ..write('redirected body');
        }
        await request.response.close();
      });

      final client = PostHogHttpClient(inner: IOClient());
      addTearDown(client.close);

      final startUrl =
          Uri.parse('http://${server.address.host}:${server.port}/start');
      final response = await client.send(http.Request('GET', startUrl));

      expect(response, isA<IOStreamedResponse>());
      expect(response, isA<http.BaseResponseWithUrl>());
      expect((response as http.BaseResponseWithUrl).url, finalUrl);

      final body = await response.stream.bytesToString();
      await flushMacrotasks();

      expect(body, 'redirected body');
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, 'redirected body');
    });

    test(
        'detachSocket on wrapped IOStreamedResponse delegates and records once as incomplete',
        () async {
      await enableReplayPayloads();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        request.response
          ..statusCode = 200
          ..headers.set('content-type', 'text/plain')
          ..contentLength = 12
          ..write('socket-bytes');
        await request.response.close();
      });

      final client = PostHogHttpClient(inner: IOClient());
      addTearDown(client.close);

      final url =
          Uri.parse('http://${server.address.host}:${server.port}/detach');
      final response = await client.send(http.Request('GET', url));
      expect(response, isA<IOStreamedResponse>());

      final socket = await (response as IOStreamedResponse).detachSocket();
      socket.destroy();
      // Even if a caller also cancels the stream after detaching, it must not
      // double-record.
      final sub = response.stream.listen((_) {}, onError: (Object _) {});
      await sub.cancel();
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });
  });
}
