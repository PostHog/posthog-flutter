import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

class _PreviousOverrides extends HttpOverrides {
  int created = 0;
  int proxyLookups = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created++;
    return super.createHttpClient(context);
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    proxyLookups++;
    return 'DIRECT';
  }
}

class _FailingOverrides extends HttpOverrides {
  _FailingOverrides(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FailingClient(error, stackTrace);
}

class _FailingClient implements HttpClient {
  _FailingClient(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;

  @override
  Future<HttpClientRequest> getUrl(Uri url) =>
      Future<HttpClientRequest>.error(error, stackTrace);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ClientOverrides extends HttpOverrides {
  _ClientOverrides(this.client);

  final HttpClient client;

  @override
  HttpClient createHttpClient(SecurityContext? context) => client;
}

String _memberName(Symbol symbol) {
  final text = symbol.toString();
  return text.substring('Symbol("'.length, text.length - 2);
}

class _FakeClient implements HttpClient {
  _FakeClient([this.onCall]);

  final Object? Function(Invocation invocation)? onCall;
  final List<Invocation> invocations = [];
  final Map<String, Object?> values = {};

  @override
  Object? noSuchMethod(Invocation invocation) {
    invocations.add(invocation);
    final name = _memberName(invocation.memberName);
    if (invocation.isSetter) {
      values[name.substring(0, name.length - 1)] =
          invocation.positionalArguments.single;
      return null;
    }
    if (invocation.isGetter) return values[name];
    return onCall?.call(invocation);
  }
}

class _FakeResponse implements HttpClientResponse {
  @override
  int get statusCode => 200;

  @override
  int get contentLength => -1;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingAfterCloseRequest implements HttpClientRequest {
  _ThrowingAfterCloseRequest(this.response);

  final HttpClientResponse response;
  bool _closed = false;

  @override
  Uri get uri => Uri.parse('http://fake/');

  @override
  String get method => _closed ? throw StateError('method') : 'GET';

  @override
  int get contentLength => _closed ? throw StateError('contentLength') : -1;

  @override
  Future<HttpClientResponse> close() {
    _closed = true;
    return Future.value(response);
  }

  @override
  Future<HttpClientResponse> get done => Future.value(response);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailingFlushRequest implements HttpClientRequest {
  _FailingFlushRequest(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;

  @override
  Uri get uri => Uri.parse('http://fake/flush');

  @override
  String get method => 'GET';

  @override
  int get contentLength => -1;

  @override
  Future<Object?> flush() => Future<Object?>.error(error, stackTrace);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SplitRequest implements HttpClientRequest {
  _SplitRequest(this.closeError);

  final Object closeError;

  @override
  Uri get uri => Uri.parse('http://fake/split');

  @override
  String get method => 'GET';

  @override
  int get contentLength => -1;

  @override
  Future<HttpClientResponse> get done => Future.value(_FakeResponse());

  @override
  Future<HttpClientResponse> close() => Future.error(closeError);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ChainingOverrides extends HttpOverrides {
  _ChainingOverrides(this.previous);

  final HttpOverrides previous;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      previous.createHttpClient(context);
}

typedef _Handler = Future<void> Function(HttpRequest request);

void main() {
  late _FakePlatform platform;
  late PosthogFlutterPlatformInterface previousPlatform;
  late HttpServer server;
  late _Handler handler;
  HttpOverrides? globalBefore;

  Uri url(String path) =>
      Uri.parse('http://${server.address.host}:${server.port}$path');

  setUp(() async {
    globalBefore = HttpOverrides.current;
    previousPlatform = PosthogFlutterPlatformInterface.instance;
    platform = _FakePlatform();
    PosthogFlutterPlatformInterface.instance = platform;
    handler = (request) async {
      request.response.write('ok');
      await request.response.close();
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => handler(request));
  });

  tearDown(() async {
    await server.close(force: true);
    PosthogFlutterPlatformInterface.instance = previousPlatform;
    expect(HttpOverrides.current, same(globalBefore));
  });

  // install() sets the global; restore it at once and run the hook in a zone.
  HttpOverrides installedHook({HttpOverrides? previous, int installs = 1}) {
    try {
      if (previous != null) HttpOverrides.global = previous;
      for (var i = 0; i < installs; i++) {
        PostHogHttpOverrides.install();
      }
      return HttpOverrides.current!;
    } finally {
      HttpOverrides.global = globalBefore;
    }
  }

  Future<T> withHook<T>(
    Future<T> Function() body, {
    HttpOverrides? previous,
    int installs = 1,
  }) =>
      HttpOverrides.runWithHttpOverrides(
        body,
        installedHook(previous: previous, installs: installs),
      );

  Future<String> readBody(HttpClientResponse response) =>
      utf8.decoder.bind(response).join();

  Future<HttpClientResponse> send(
    Future<HttpClientRequest> Function(HttpClient client) open,
  ) async {
    final client = HttpClient();
    final request = await open(client);
    final response = await request.close();
    await readBody(response);
    client.close();
    return response;
  }

  test('records a dart:io HttpClient request', () async {
    handler = (request) async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      request.response.write('ok');
      await request.response.close();
    };
    final before = DateTime.now();
    await withHook(() => send((c) => c.getUrl(url('/a?b=1'))));
    final after = DateTime.now();

    expect(platform.calls, hasLength(1));
    final call = platform.calls.single;
    expect(call.url, url('/a?b=1'));
    expect(call.method, 'GET');
    expect(call.statusCode, 200);
    expect(call.startTime.isBefore(before), isFalse);
    expect(call.startTime.add(call.duration).isAfter(after), isFalse);
    expect(call.duration >= const Duration(milliseconds: 20), isTrue);
  });

  test('records a request opened with host, port and path', () async {
    await withHook(
      () => send(
        (c) => c.post(server.address.host, server.port, '/a?b=1'),
      ),
    );

    expect(platform.calls.single.url, url('/a?b=1'));
    expect(platform.calls.single.method, 'POST');
    expect(platform.calls.single.statusCode, 200);
  });

  test('records a package:http default client request', () async {
    await withHook(() async {
      final client = http.Client();
      final response = await client.get(url('/http'));
      client.close();
      expect(response.body, 'ok');
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, url('/http'));
    expect(platform.calls.single.statusCode, 200);
  });

  test('records a Dio default adapter request', () async {
    await withHook(() async {
      final dio = Dio();
      final response = await dio.get<String>(url('/dio').toString());
      dio.close();
      expect(response.data, 'ok');
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, url('/dio'));
    expect(platform.calls.single.statusCode, 200);
  });

  test('creates the client through the previous override', () async {
    final previous = _PreviousOverrides();

    await withHook(
      () async {
        await send((c) => c.getUrl(url('/')));
      },
      previous: previous,
    );

    expect(previous.created, 1);
    expect(previous.proxyLookups, greaterThan(0));
    expect(platform.calls, hasLength(1));
  });

  test('forwards client members to the inner client', () async {
    final inner = _FakeClient();
    Future<bool> authenticate(Uri url, String scheme, String? realm) async =>
        true;
    Future<ConnectionTask<Socket>> connectionFactory(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    ) =>
        Socket.startConnect('localhost', 1);
    String findProxy(Uri url) => 'DIRECT';
    Future<bool> authenticateProxy(
      String host,
      int port,
      String scheme,
      String? realm,
    ) async =>
        true;
    bool badCertificateCallback(X509Certificate cert, String host, int port) =>
        false;
    void keyLog(String line) {}
    final credentials = HttpClientBasicCredentials('user', 'pass');
    final credentialsUrl = Uri.parse('http://h/');

    await withHook(
      () async {
        final client = HttpClient()
          ..idleTimeout = const Duration(seconds: 3)
          ..connectionTimeout = const Duration(seconds: 4)
          ..maxConnectionsPerHost = 5
          ..autoUncompress = false
          ..userAgent = 'agent'
          ..authenticate = authenticate
          ..connectionFactory = connectionFactory
          ..findProxy = findProxy
          ..authenticateProxy = authenticateProxy
          ..badCertificateCallback = badCertificateCallback
          ..keyLog = keyLog;
        client.addCredentials(credentialsUrl, 'realm', credentials);
        client.addProxyCredentials('proxy', 8080, 'proxy-realm', credentials);

        expect(client.idleTimeout, const Duration(seconds: 3));
        expect(client.connectionTimeout, const Duration(seconds: 4));
        expect(client.maxConnectionsPerHost, 5);
        expect(client.autoUncompress, isFalse);
        expect(client.userAgent, 'agent');

        client.close(force: true);
      },
      previous: _ClientOverrides(inner),
    );

    expect(inner.values, {
      'idleTimeout': const Duration(seconds: 3),
      'connectionTimeout': const Duration(seconds: 4),
      'maxConnectionsPerHost': 5,
      'autoUncompress': false,
      'userAgent': 'agent',
      'authenticate': same(authenticate),
      'connectionFactory': same(connectionFactory),
      'findProxy': same(findProxy),
      'authenticateProxy': same(authenticateProxy),
      'badCertificateCallback': same(badCertificateCallback),
      'keyLog': same(keyLog),
    });
    Invocation called(String name) =>
        inner.invocations.singleWhere((i) => _memberName(i.memberName) == name);
    expect(
      called('addCredentials').positionalArguments,
      [credentialsUrl, 'realm', same(credentials)],
    );
    expect(
      called('addProxyCredentials').positionalArguments,
      ['proxy', 8080, 'proxy-realm', same(credentials)],
    );
    expect(called('close').namedArguments, {#force: true});
    for (final getter in [
      'idleTimeout',
      'connectionTimeout',
      'maxConnectionsPerHost',
      'autoUncompress',
      'userAgent',
    ]) {
      expect(
        inner.invocations
            .where((i) => i.isGetter && _memberName(i.memberName) == getter),
        hasLength(1),
      );
    }
  });

  test('install twice wraps once', () async {
    await withHook(() => send((c) => c.getUrl(url('/'))), installs: 2);

    expect(platform.calls, hasLength(1));
  });

  test('install sets the global override once', () async {
    try {
      PostHogHttpOverrides.install();
      final installed = HttpOverrides.current;
      PostHogHttpOverrides.install();

      expect(installed, allOf(isNotNull, isNot(same(globalBefore))));
      expect(HttpOverrides.current, same(installed));
      await send((c) => c.getUrl(url('/')));
    } finally {
      HttpOverrides.global = globalBefore;
    }

    expect(platform.calls, hasLength(1));
  });

  test('install through a chaining override wraps once', () async {
    try {
      PostHogHttpOverrides.install();
      HttpOverrides.global = _ChainingOverrides(HttpOverrides.current!);
      PostHogHttpOverrides.install();

      await send((c) => c.getUrl(url('/')));
    } finally {
      HttpOverrides.global = globalBefore;
    }

    expect(platform.calls, hasLength(1));
  });

  test('install inside a zone keeps the zone override out of the global',
      () async {
    final zoned = _PreviousOverrides();
    try {
      HttpOverrides.runWithHttpOverrides(PostHogHttpOverrides.install, zoned);

      expect(
        HttpOverrides.current,
        allOf(isNotNull, isNot(same(globalBefore)), isNot(same(zoned))),
      );
      await send((c) => c.getUrl(url('/')));
    } finally {
      HttpOverrides.global = globalBefore;
    }

    expect(zoned.created, 0);
    expect(platform.calls, hasLength(1));
  });

  test('a failed package:http upload records one sample with a null status',
      () async {
    await withHook(() async {
      final client = http.Client();
      final request = http.StreamedRequest('POST', url('/upload'));
      request.sink.add([1, 2, 3]);
      request.sink.addError(StateError('upload'));
      unawaited(request.sink.close());
      await expectLater(client.send(request), throwsA(isA<StateError>()));
      client.close();
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, url('/upload'));
    expect(platform.calls.single.method, 'POST');
    expect(platform.calls.single.statusCode, isNull);
  });

  test('a failed Dio upload records one sample with a null status', () async {
    await withHook(() async {
      final dio = Dio();
      await expectLater(
        dio.post<String>(
          url('/upload').toString(),
          data: Stream<List<int>>.error(StateError('upload')),
        ),
        throwsA(isA<DioException>()),
      );
      dio.close();
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.method, 'POST');
    expect(platform.calls.single.statusCode, isNull);
  });

  test('a failed flush records one sample and gives the caller the same error',
      () async {
    final error = StateError('flush');
    final stackTrace = StackTrace.current;
    final inner = _FakeClient(
      (_) => Future<HttpClientRequest>.value(
        _FailingFlushRequest(error, stackTrace),
      ),
    );

    Object? caught;
    StackTrace? caughtStackTrace;
    await withHook(
      () async {
        final request = await HttpClient().getUrl(url('/flush'));
        try {
          await request.flush();
        } catch (e, s) {
          caught = e;
          caughtStackTrace = s;
        }
      },
      previous: _ClientOverrides(inner),
    );

    expect(caught, same(error));
    expect(caughtStackTrace.toString(), stackTrace.toString());
    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.statusCode, isNull);
  });

  test('an override set after install replaces the hook', () async {
    final hook = installedHook();
    final replacing = _PreviousOverrides();

    await HttpOverrides.runWithHttpOverrides(
      () => HttpOverrides.runWithHttpOverrides(
        () => send((c) => c.getUrl(url('/'))),
        replacing,
      ),
      hook,
    );

    expect(replacing.created, 1);
    expect(platform.calls, isEmpty);
  });

  test('connection refused records a null status and rethrows', () async {
    final refused = url('/refused?x=1');
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

    await withHook(() async {
      final client = HttpClient();
      await expectLater(
        client.get(refused.host, refused.port, '/refused?x=1'),
        throwsA(isA<SocketException>()),
      );
      client.close();
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, refused);
    expect(platform.calls.single.method, 'GET');
    expect(platform.calls.single.statusCode, isNull);
    expect(platform.calls.single.transferSize, isNull);
  });

  test('a failed open by URL records no fragment', () async {
    await withHook(
      () async {
        await expectLater(
          HttpClient().getUrl(Uri.parse('http://h/p?q=1#token=secret')),
          throwsA(isA<StateError>()),
        );
      },
      previous: _FailingOverrides(StateError('open'), StackTrace.current),
    );

    expect(platform.calls.single.url, Uri.parse('http://h/p?q=1'));
  });

  test('a failed open gives the caller the same error and stack trace',
      () async {
    final error = StateError('open failed');
    final stackTrace = StackTrace.current;
    Object? caught;
    StackTrace? caughtTrace;

    await withHook(
      () async {
        try {
          await HttpClient().getUrl(url('/'));
        } catch (e, st) {
          caught = e;
          caughtTrace = st;
        }
      },
      previous: _FailingOverrides(error, stackTrace),
    );

    expect(caught, same(error));
    expect(caughtTrace.toString(), stackTrace.toString());
    expect(platform.calls.single.statusCode, isNull);
  });

  group('a failed open by host, port and path records the URL dart:io builds',
      () {
    final cases = {
      '/p?q=1':
          Uri(scheme: 'http', host: 'h', port: 1, path: '/p', query: 'q=1'),
      '/p#frag': Uri(scheme: 'http', host: 'h', port: 1, path: '/p#frag'),
      '/p?': Uri(scheme: 'http', host: 'h', port: 1, path: '/p', query: ''),
    };
    for (final MapEntry(key: path, value: expected) in cases.entries) {
      test(path, () async {
        final error = StateError('open failed');
        final client =
            _FakeClient((_) => Future<HttpClientRequest>.error(error));

        await withHook(
          () => expectLater(
            HttpClient().open('GET', 'h', 1, path),
            throwsA(same(error)),
          ),
          previous: _ClientOverrides(client),
        );

        expect(platform.calls.single.url, expected);
        expect(platform.calls.single.statusCode, isNull);
      });
    }
  });

  test('an open that throws synchronously rethrows and records once', () async {
    final error = StateError('open failed');
    final client = _FakeClient((_) => throw error);

    await withHook(
      () async => expect(
        () => HttpClient().getUrl(url('/')),
        throwsA(same(error)),
      ),
      previous: _ClientOverrides(client),
    );

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, url('/'));
    expect(platform.calls.single.statusCode, isNull);
  });

  test('records a 500 and keeps the body readable and unchanged', () async {
    handler = (request) async {
      request.response.statusCode = 500;
      request.response.write('server error body');
      await request.response.close();
    };
    late String body;

    await withHook(() async {
      final client = HttpClient();
      final response = await (await client.getUrl(url('/'))).close();
      body = await readBody(response);
      client.close();
    });

    expect(body, 'server error body');
    expect(platform.calls.single.statusCode, 500);
  });

  test('a throwing recorder does not break the request', () async {
    platform.throwOnCapture = true;

    final response = await withHook(() => send((c) => c.getUrl(url('/'))));

    expect(response.statusCode, 200);
    expect(platform.calls, isEmpty);
  });

  test('a request read that throws after the response adds no unhandled error',
      () async {
    final response = _FakeResponse();
    final client = _FakeClient(
      (_) => Future<HttpClientRequest>.value(
        _ThrowingAfterCloseRequest(response),
      ),
    );
    final errors = <Object>[];
    HttpClientResponse? received;

    await runZonedGuarded(
      () => withHook(
        () async {
          final request = await HttpClient().getUrl(url('/'));
          received = await request.close();
        },
        previous: _ClientOverrides(client),
      ),
      (error, _) => errors.add(error),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(received, same(response));
    expect(errors, isEmpty);
  });

  test('a throwing recorder does not replace the request error', () async {
    platform.throwOnCapture = true;
    final error = StateError('open failed');

    await withHook(
      () => expectLater(HttpClient().getUrl(url('/')), throwsA(same(error))),
      previous: _FailingOverrides(error, StackTrace.current),
    );
  });

  test('forwards request settings to the inner request', () async {
    String? seenHeader;
    handler = (request) async {
      seenHeader = request.headers.value('x-test');
      request.response.statusCode = 302;
      request.response.headers.set('location', '/elsewhere');
      await request.response.close();
    };
    late HttpClientResponse response;

    await withHook(() async {
      final client = HttpClient()..userAgent = 'test-agent';
      expect(client.userAgent, 'test-agent');
      final request = await client.getUrl(url('/'));
      request
        ..followRedirects = false
        ..maxRedirects = 2
        ..persistentConnection = false;
      request.headers.set('x-test', 'yes');
      expect(request.followRedirects, isFalse);
      expect(request.maxRedirects, 2);
      expect(request.persistentConnection, isFalse);
      response = await request.close();
      await readBody(response);
      client.close();
    });

    expect(seenHeader, 'yes');
    expect(response.statusCode, 302);
    expect(platform.calls.single.statusCode, 302);
  });

  test('a followed redirect records one sample', () async {
    handler = (request) async {
      if (request.uri.path == '/from') {
        await request.response.redirect(Uri.parse('/to'));
      } else {
        request.response.write('ok');
        await request.response.close();
      }
    };

    await withHook(() => send((c) => c.getUrl(url('/from'))));

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.url, url('/from'));
    expect(platform.calls.single.statusCode, 200);
  });

  test('abort records one sample with a null status', () async {
    await withHook(() async {
      final client = HttpClient();
      final request = await client.getUrl(url('/'));
      request.abort();
      await expectLater(request.done, throwsA(isA<HttpException>()));
      await expectLater(request.close(), throwsA(isA<HttpException>()));
      client.close();
    });

    expect(platform.calls, hasLength(1));
    expect(platform.calls.single.statusCode, isNull);
  });

  test('awaiting both close and done records one sample', () async {
    await withHook(() async {
      final client = HttpClient();
      final request = await client.getUrl(url('/'));
      final response = await request.close();
      expect(await request.done, same(response));
      await readBody(response);
      client.close();
    });

    expect(platform.calls, hasLength(1));
  });

  test('a request that is never sent adds no unhandled error', () async {
    final errors = <Object>[];

    await runZonedGuarded(
      () => withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/'));
        request.done.ignore();
        client.close(force: true);
      }),
      (error, _) => errors.add(error),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(errors, isEmpty);
  });

  group('transferSize', () {
    void respondWith(String body, {required bool knownLength}) {
      handler = (request) async {
        await request.drain<void>();
        if (knownLength) {
          request.response.contentLength = body.length;
        } else {
          request.response.headers.chunkedTransferEncoding = true;
        }
        request.response.write(body);
        await request.response.close();
      };
    }

    test('sums request and response content lengths', () async {
      respondWith('x' * 30, knownLength: true);

      await withHook(
        () => send((c) async {
          final request = await c.postUrl(url('/'));
          request.contentLength = 12;
          request.write('y' * 12);
          return request;
        }),
      );

      expect(platform.calls.single.transferSize, 42);
    });

    test('uses the response length when the request length is unknown',
        () async {
      respondWith('x' * 30, knownLength: true);

      await withHook(
        () => send((c) async {
          final request = await c.postUrl(url('/'));
          request.write('y' * 12);
          return request;
        }),
      );

      expect(platform.calls.single.transferSize, 30);
    });

    test('uses the request length when the response length is unknown',
        () async {
      respondWith('x' * 30, knownLength: false);

      await withHook(
        () => send((c) async {
          final request = await c.postUrl(url('/'));
          request.contentLength = 12;
          request.write('y' * 12);
          return request;
        }),
      );

      expect(platform.calls.single.transferSize, 12);
    });

    for (final (method, status) in [('HEAD', 200), ('GET', 304)]) {
      test('ignores the response content length of a $method $status',
          () async {
        handler = (request) async {
          await request.drain<void>();
          request.response
            ..statusCode = status
            ..contentLength = 30;
          final socket =
              await request.response.detachSocket(writeHeaders: true);
          await socket.close();
        };
        int? contentLength;

        await withHook(() async {
          final response = await send((c) async {
            final request = await c.openUrl(method, url('/'));
            request.contentLength = 12;
            request.write('y' * 12);
            return request;
          });
          contentLength = response.contentLength;
        });

        expect(contentLength, 30);
        expect(platform.calls.single.transferSize, 12);
      });
    }

    test('is null when both content lengths are unknown', () async {
      respondWith('x' * 30, knownLength: false);

      await withHook(
        () => send((c) async {
          final request = await c.postUrl(url('/'));
          request.write('y' * 12);
          return request;
        }),
      );

      expect(platform.calls.single.transferSize, isNull);
    });
  });

  test(
      'documented behavior: hook plus PostHogHttpClient over the default '
      'client records two samples', () async {
    await withHook(() async {
      final client = PostHogHttpClient();
      await client.get(url('/'));
      client.close();
    });

    expect(platform.calls, hasLength(2));
  });

  group('a close() failure the app leaves unhandled reaches the zone', () {
    for (final hook in [false, true]) {
      final label = hook ? 'with the hook' : 'without the hook';

      void dropConnection() {
        handler = (request) async {
          final socket =
              await request.response.detachSocket(writeHeaders: false);
          socket.destroy();
        };
      }

      Future<void> expectOneZoneError(
        void Function(HttpClientRequest request) use,
      ) async {
        dropConnection();
        final errors = <Object>[];

        await runZonedGuarded(
          () async {
            Future<void> body() async {
              final client = HttpClient();
              use(await client.getUrl(url('/')));
              await Future<void>.delayed(const Duration(milliseconds: 100));
              client.close(force: true);
            }

            if (hook) {
              await withHook(body);
            } else {
              await body();
            }
          },
          (error, _) => errors.add(error),
        );

        expect(errors, [isA<HttpException>()]);
        if (hook) expect(platform.calls.single.statusCode, isNull);
      }

      test('unawaited close() $label', () {
        return expectOneZoneError((request) => unawaited(request.close()));
      });

      test('close() skipped by a throw before its await $label', () {
        return expectOneZoneError((request) {
          try {
            request.close();
            throw StateError('before await');
          } on StateError catch (_) {}
        });
      });

      test('done and close() both read $label', () {
        late bool sameFuture;
        return expectOneZoneError((request) {
          sameFuture = identical(request.done, request.close());
        }).then((_) => expect(sameFuture, isTrue));
      });

      test('an awaited close() failure reaches only the caller $label',
          () async {
        dropConnection();
        final errors = <Object>[];
        Object? caught;

        await runZonedGuarded(
          () async {
            Future<void> body() async {
              final client = HttpClient();
              final request = await client.getUrl(url('/'));
              try {
                await request.close();
              } on HttpException catch (e) {
                caught = e;
              }
              client.close(force: true);
            }

            if (hook) {
              await withHook(body);
            } else {
              await body();
            }
          },
          (error, _) => errors.add(error),
        );

        expect(caught, isA<HttpException>());
        expect(errors, isEmpty);
        if (hook) expect(platform.calls.single.statusCode, isNull);
      });
    }

    test('close() keeps its own error when the inner done differs', () async {
      final closeError = StateError('close');
      final errors = <Object>[];
      Object? caught;

      await runZonedGuarded(
        () async {
          await withHook(
            () async {
              final request = await HttpClient().getUrl(url('/'));
              request.done.ignore();
              try {
                await request.close();
              } on StateError catch (e) {
                caught = e;
              }
            },
            previous: _ClientOverrides(
              _FakeClient(
                (_) => Future<HttpClientRequest>.value(
                  _SplitRequest(closeError),
                ),
              ),
            ),
          );
        },
        (error, _) => errors.add(error),
      );

      expect(caught, same(closeError));
      expect(errors, isEmpty);
    });
  });

  group('tracing headers', () {
    setUp(() => Posthog().setup(PostHogConfig('test_project_token')
      ..tracingHeaders = [InternetAddress.loopbackIPv4.address]));
    tearDown(() => Posthog().close());

    Future<HttpHeaders> received(
      Future<HttpClientRequest> Function(HttpClient client) open,
    ) async {
      late HttpHeaders headers;
      handler = (request) async {
        headers = request.headers;
        await request.response.close();
      };
      await withHook(() => send(open));
      return headers;
    }

    test('are added to a request to a listed host', () async {
      final headers = await received((client) => client.getUrl(url('/a')));

      expect(headers['x-posthog-distinct-id'], ['user-123']);
      expect(headers['x-posthog-session-id'], ['session-123']);
      expect(platform.calls, hasLength(1));
    });

    test('are added to a request opened with host, port and path', () async {
      final headers = await received(
        (client) => client.get(server.address.host, server.port, '/a'),
      );

      expect(headers['x-posthog-distinct-id'], ['user-123']);
    });

    test('are not added to a request to an unlisted host', () async {
      await Posthog().setup(PostHogConfig('test_project_token')
        ..tracingHeaders = ['example.com']);

      final headers = await received((client) => client.getUrl(url('/a')));

      expect(headers['x-posthog-distinct-id'], isNull);
      expect(headers['x-posthog-session-id'], isNull);
    });

    test('are added to a package:http default client request', () async {
      late HttpHeaders headers;
      handler = (request) async {
        headers = request.headers;
        await request.response.close();
      };
      await withHook(() async {
        final client = http.Client();
        await client
            .get(url('/a'), headers: {'X-PostHog-Distinct-Id': 'stale'});
        client.close();
      });

      expect(headers['x-posthog-distinct-id'], ['user-123']);
    });
  });
}
