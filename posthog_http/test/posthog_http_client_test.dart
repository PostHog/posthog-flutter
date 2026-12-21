import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_http/posthog_http.dart';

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

Never _failInnerSend() => throw http.ClientException('unreachable');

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
}
