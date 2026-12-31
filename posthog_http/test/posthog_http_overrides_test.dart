import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:posthog_flutter/posthog_flutter.dart';
// ignore: implementation_imports
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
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

class _Counter {
  _Counter({this.error});

  final Error? error;
  int calls = 0;

  @override
  String toString() {
    calls++;
    final error = this.error;
    if (error != null) throw error;
    return '$calls;';
  }
}

class _ThrowingGetterResponse implements HttpClientResponse {
  _ThrowingGetterResponse(this.getter);

  final String getter;

  @override
  int get statusCode => getter == 'statusCode' ? throw StateError(getter) : 200;

  @override
  int get contentLength =>
      getter == 'contentLength' ? throw StateError(getter) : 30;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SizedRequest implements HttpClientRequest {
  _SizedRequest(this.response);

  final HttpClientResponse response;

  @override
  Uri get uri => Uri.parse('http://fake/sized');

  @override
  String get method => 'POST';

  @override
  int get contentLength => 12;

  @override
  Future<HttpClientResponse> close() => Future.value(response);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

class _FailingUploadRequest implements HttpClientRequest {
  @override
  final HttpHeaders headers = _MemoryHttpHeaders()
    ..set('content-type', 'text/plain');

  @override
  Uri get uri => Uri.parse('http://fake/upload');

  @override
  String get method => 'POST';

  @override
  int get contentLength => 8;

  @override
  Encoding get encoding => utf8;

  @override
  void write(Object? object) {}

  @override
  Future<Object?> flush() => Future<Object?>.error(StateError('flush'));

  @override
  Future<Object?> addStream(Stream<List<int>> stream) =>
      Future<Object?>.error(StateError('addStream'));

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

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

/// Sends every connection to [server], whatever host the URL names.
class _LoopbackOverrides extends HttpOverrides {
  _LoopbackOverrides(this.server);

  final HttpServer server;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(server.address, server.port);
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
    PostHogNetworkCaptureQueue.instance.clear();
    PostHogNetworkCaptureState.instance.resetForTesting();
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

  group('a WebSocket.connect that fails to open records nothing', () {
    for (final target in [
      'ws://host/socket?token=secret',
      'ws://host/socket',
      'wss://host/socket?token=secret',
    ]) {
      test(target, () async {
        final refused = Uri.parse(target).replace(
          host: server.address.host,
          port: server.port,
        );
        await server.close(force: true);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

        await withHook(
          () => expectLater(
            // dart:io caches its static client, so pass one from this zone.
            WebSocket.connect('$refused', customClient: HttpClient()),
            throwsA(isA<SocketException>()),
          ),
        );

        expect(platform.calls, isEmpty);
      });
    }
  });

  group('a refused openUrl that is not a WebSocket is still recorded', () {
    for (final (method, path) in [
      ('GET', '/refused?x=1'),
      ('GET', '/refused#section'),
      ('POST', '/refused#'),
    ]) {
      test('$method $path', () async {
        final refused = url(path);
        await server.close(force: true);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

        await withHook(
          () => expectLater(
            HttpClient().openUrl(method, refused),
            throwsA(isA<SocketException>()),
          ),
        );

        expect(platform.calls.single.url, refused.removeFragment());
        expect(platform.calls.single.statusCode, isNull);
      });
    }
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

    for (final (getter, status, size) in [
      ('contentLength', 200, 12),
      ('statusCode', null, 12),
    ]) {
      test('a response whose $getter throws is still returned and recorded',
          () async {
        final response = _ThrowingGetterResponse(getter);
        final fake = _SizedRequest(response);

        await withHook(
          () async {
            final request = await HttpClient().postUrl(fake.uri);
            expect(await request.close(), same(response));
          },
          previous: _ClientOverrides(
            _FakeClient((_) => Future<HttpClientRequest>.value(fake)),
          ),
        );

        expect(platform.calls.single.statusCode, status);
        expect(platform.calls.single.transferSize, size);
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

  group('headers and bodies', () {
    Future<void> flushMacrotasks() async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (PostHogNetworkCaptureQueue.instance.pendingRecordCount > 0 &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(Duration.zero);
    }

    Future<PostHogConfig> enableReplayPayloads({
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
      return config;
    }

    tearDown(() async {
      await Posthog().close();
      PostHogNetworkCaptureQueue.instance.clear();
      PostHogNetworkCaptureState.instance.resetForTesting();
    });

    test(
        'captures, lowercases, joins multi-value, and redacts sensitive headers',
        () async {
      await enableReplayPayloads(captureHeaders: true, captureBodies: false);
      handler = (request) async {
        request.response.headers
          ..set('Content-Type', 'application/json')
          ..add('X-Multi', 'one')
          ..add('X-Multi', 'two')
          ..set('Set-Cookie', 'sid=abc')
          ..set('Location', 'https://next.example')
          ..set('X-Firebase-AppCheck', 'appcheck-token')
          ..set('X-JWT', 'jwt-val')
          ..set('Content-Location', '/items/1')
          ..set('X-User-Location', 'NYC');
        request.response.write('{"ok":true}');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/headers'));
        request.headers
          ..set('Authorization', 'Bearer secret')
          ..add('X-Req-Multi', 'first')
          ..add('X-Req-Multi', 'second');
        final response = await request.close();
        await readBody(response);
        client.close();
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.requestHeaders?['authorization'], 'redacted');
      expect(call.requestHeaders?['x-req-multi'], 'first, second');
      expect(call.responseHeaders?['content-type'], 'application/json');
      expect(call.responseHeaders?['x-multi'], 'one, two');
      expect(call.responseHeaders?['set-cookie'], 'redacted');
      expect(call.responseHeaders?['location'], 'redacted');
      expect(call.responseHeaders?['x-firebase-appcheck'], 'redacted');
      expect(call.responseHeaders?['x-jwt'], 'redacted');
      expect(call.responseHeaders?['content-location'], '/items/1');
      expect(call.responseHeaders?['x-user-location'], 'NYC');
      expect(call.requestBody, isNull);
      expect(call.responseBody, isNull);
    });

    test(
        'captures write/add/writeAll/writeln/writeCharCode and skips chunked addStream/gzip',
        () async {
      await enableReplayPayloads();
      handler = (request) async {
        await request.drain<void>();
        request.response.headers.set('content-type', 'text/plain');
        request.response.write('ok');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();

        final req1 = await client.postUrl(url('/writers'));
        req1.headers.set('content-type', 'text/plain');
        req1.write('a');
        req1.writeAll(['b', 'c'], '-');
        req1.writeln('d');
        req1.writeCharCode(0x21);
        req1.add(utf8.encode('e'));
        final res1 = await req1.close();
        await readBody(res1);

        final req2 = await client.postUrl(url('/streamed'));
        req2.headers.set('content-type', 'text/plain');
        await req2.addStream(Stream.value(utf8.encode('stream-data')));
        final res2 = await req2.close();
        await readBody(res2);

        final req3 = await client.postUrl(url('/gz-req'));
        req3.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        req3.add(gzip.encode(utf8.encode('{"a":1}')));
        final res3 = await req3.close();
        await readBody(res3);

        client.close();
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(3));
      expect(platform.calls[0].requestBody, 'ab-cd\n!e');
      expect(platform.calls[0].responseBody, 'ok');
      expect(platform.calls[1].requestBody, isNull);
      expect(platform.calls[2].requestBody, isNull);
    });

    group('addStream()', () {
      late List<int> received;

      setUp(() {
        received = [];
        handler = (request) async {
          received = [for (final chunk in await request.toList()) ...chunk];
          await request.response.close();
        };
      });

      Future<void> httpSend(http.BaseRequest request) async {
        final client = http.Client();
        await http.Response.fromStream(await client.send(request));
        client.close();
      }

      http.Request httpPost(Uri url, String type, List<int> body) =>
          http.Request('POST', url)
            ..headers['content-type'] = type
            ..bodyBytes = body;

      Future<void> dioPost(Uri url, Object? data, {String? type}) async {
        final dio = Dio();
        await dio.postUri<Object?>(
          url,
          data: data,
          options: Options(contentType: type),
        );
        dio.close();
      }

      final recorded = <String, (Future<void> Function(Uri url), String)>{
        'an http.post JSON string': (
          (url) => httpSend(
                httpPost(url, 'application/json', utf8.encode('{"a":"é"}')),
              ),
          '{"a":"é"}',
        ),
        'http.post form fields': (
          (url) => httpSend(
                http.Request('POST', url)..bodyFields = {'a': '1', 'b': '2'},
              ),
          'a=1&b=2',
        ),
        // Looks the same as http.post(body: text) from dart:io.
        'an http.StreamedRequest with a Content-Length': (
          (url) {
            final request = http.StreamedRequest('POST', url)
              ..headers['content-type'] = 'text/plain'
              ..contentLength = 5;
            request.sink
              ..add(utf8.encode('he'))
              ..add(utf8.encode('llo'))
              ..close();
            return httpSend(request);
          },
          'hello',
        ),
        'a Dio Map': ((url) => dioPost(url, {'a': 1}), '{"a":1}'),
        'a Dio String': (
          (url) => dioPost(url, 'hello', type: 'text/plain'),
          'hello',
        ),
      };
      for (final MapEntry(key: name, value: (sendBody, body))
          in recorded.entries) {
        test('records $name', () async {
          await enableReplayPayloads();
          await withHook(() => sendBody(url('/upload')));
          await flushMacrotasks();

          expect(utf8.decode(received), body);
          expect(platform.calls.single.requestBody, body);
          expect(platform.calls.single.statusCode, 200);
        });
      }

      final skipped = <String, Future<void> Function(Uri url)>{
        'an http.MultipartRequest': (url) => httpSend(
              http.MultipartRequest('POST', url)..fields['a'] = '1',
            ),
        'an http.StreamedRequest without a Content-Length': (url) {
          final request = http.StreamedRequest('POST', url)
            ..headers['content-type'] = 'text/plain';
          request.sink
            ..add(utf8.encode('hello'))
            ..close();
          return httpSend(request);
        },
        'an http.post image': (url) =>
            httpSend(httpPost(url, 'image/png', utf8.encode('hello'))),
        'a Dio FormData': (url) => dioPost(url, FormData.fromMap({'a': '1'})),
        'a Dio Stream': (url) => dioPost(
              url,
              Stream.value(utf8.encode('hello')),
              type: 'text/plain',
            ),
      };
      for (final MapEntry(key: name, value: sendBody) in skipped.entries) {
        test('sends but does not record $name', () async {
          await enableReplayPayloads();
          await withHook(() => sendBody(url('/upload')));
          await flushMacrotasks();

          expect(received, isNotEmpty);
          expect(platform.calls.single.requestBody, isNull);
          expect(platform.calls.single.statusCode, 200);
        });
      }

      test('records no body for an empty http.post', () async {
        await enableReplayPayloads();
        await withHook(
          () => httpSend(httpPost(url('/upload'), 'text/plain', const [])),
        );
        await flushMacrotasks();

        expect(received, isEmpty);
        expect(platform.calls.single.requestBody, isNull);
      });

      final clients = <String, Future<void> Function(Uri url, String body)>{
        'http.post': (url, body) =>
            httpSend(httpPost(url, 'text/plain', utf8.encode(body))),
        'Dio': (url, body) => dioPost(url, body, type: 'text/plain'),
      };
      for (final MapEntry(key: name, value: post) in clients.entries) {
        test('replaces a $name body over the size limit', () async {
          await enableReplayPayloads();
          await withHook(
            () => post(url('/upload'), 'a' * (maxNetworkBodyBytes + 1)),
          );
          await flushMacrotasks();

          expect(received, hasLength(maxNetworkBodyBytes + 1));
          expect(platform.calls.single.requestBody, bodyTooLargeMarker);
        });

        test('replaces a $name body sent to a denied host', () async {
          await enableReplayPayloads();
          await withHook(
            () => post(Uri.parse('http://api.segment.io/v1/t'), 'hello'),
            previous: _LoopbackOverrides(server),
          );
          await flushMacrotasks();

          expect(utf8.decode(received), 'hello');
          expect(
            platform.calls.single.requestBody,
            'api.segment.io is in deny list',
          );
        });
      }

      Future<void> postHello(
        Future<void> Function(HttpClientRequest request) writeBody,
      ) =>
          withHook(() async {
            final client = HttpClient();
            final request = await client.postUrl(url('/upload'));
            request.headers.set('content-type', 'text/plain');
            request.contentLength = 5;
            await writeBody(request);
            await readBody(await request.close());
            client.close();
          });

      test('joins add() and several addStream() calls in order', () async {
        await enableReplayPayloads();
        await postHello((request) async {
          request.add(utf8.encode('h'));
          await request.addStream(Stream.value(utf8.encode('el')));
          await request.addStream(Stream.value(utf8.encode('lo')));
        });
        await flushMacrotasks();

        expect(utf8.decode(received), 'hello');
        expect(platform.calls.single.requestBody, 'hello');
      });

      test('omits the body when capture was off for one chunk', () async {
        final config = (await enableReplayPayloads()).sessionReplayConfig;
        Stream<List<int>> body() async* {
          yield utf8.encode('he');
          config.captureNetworkBodies = false;
          yield utf8.encode('l');
          config.captureNetworkBodies = true;
          yield utf8.encode('lo');
        }

        await postHello((request) => request.addStream(body()));
        await flushMacrotasks();

        expect(utf8.decode(received), 'hello');
        expect(platform.calls.single.requestBody, isNull);
      });

      test('omits the body when capture was off for the first stream',
          () async {
        final config = (await enableReplayPayloads()).sessionReplayConfig;
        await postHello((request) async {
          config.captureNetworkBodies = false;
          await request.addStream(Stream.value(utf8.encode('he')));
          config.captureNetworkBodies = true;
          await request.addStream(Stream.value(utf8.encode('llo')));
        });
        await flushMacrotasks();

        expect(utf8.decode(received), 'hello');
        expect(platform.calls.single.requestBody, isNull);
      });

      test('forwards a stream error and omits the partial body', () async {
        await enableReplayPayloads();
        // The failed upload drops the connection.
        handler = (request) => request.drain<void>().catchError((_) {});
        final error = StateError('source');
        Stream<List<int>> body() async* {
          yield utf8.encode('he');
          throw error;
        }

        await expectLater(
          postHello((request) => request.addStream(body())),
          throwsA(same(error)),
        );
        await flushMacrotasks();

        expect(platform.calls.single.statusCode, isNull);
        expect(platform.calls.single.requestBody, isNull);
      });
    });

    group('a stateful object is stringified once per write', () {
      final writers =
          <String, (void Function(HttpClientRequest, Object), String)>{
        'write': (
          (r, o) => r
            ..write(o)
            ..write(o),
          '1;2;'
        ),
        'writeln': (
          (r, o) => r
            ..writeln(o)
            ..writeln(o),
          '1;\n2;\n'
        ),
        'writeAll': ((r, o) => r.writeAll([o, null, o], ','), '1;,null,2;'),
      };
      for (final type in ['text/plain', 'image/png']) {
        for (final MapEntry(key: name, value: (writeTo, sent))
            in writers.entries) {
          test('$name, $type', () async {
            await enableReplayPayloads();
            String? received;
            handler = (request) async {
              received = await utf8.decoder.bind(request).join();
              await request.response.close();
            };

            await withHook(() async {
              await send((c) async {
                final request = await c.postUrl(url('/once'));
                request.headers.set('content-type', type);
                writeTo(request, _Counter());
                return request;
              });
            });
            await flushMacrotasks();

            expect(received, sent);
            expect(
              platform.calls.single.requestBody,
              type == 'text/plain' ? sent : isNot(contains('1;')),
            );
          });
        }
      }

      test('writeAll iterates a lazy iterable once', () async {
        await enableReplayPayloads();
        String? received;
        handler = (request) async {
          received = await utf8.decoder.bind(request).join();
          await request.response.close();
        };
        var iterations = 0;
        Iterable<Object?> items() sync* {
          iterations++;
          yield _Counter();
        }

        await withHook(() async {
          await send((c) async {
            final request = await c.postUrl(url('/lazy'));
            request.headers.set('content-type', 'text/plain');
            request.writeAll(items());
            return request;
          });
        });
        await flushMacrotasks();

        expect(iterations, 1);
        expect(received, '1;');
        expect(platform.calls.single.requestBody, '1;');
      });

      // Unlike dart:io, the separator before the throwing item is not sent.
      test('a throwing toString() reaches the app once per write', () async {
        await enableReplayPayloads();
        String? received;
        handler = (request) async {
          received = await utf8.decoder.bind(request).join();
          await request.response.close();
        };
        final throwing = _Counter(error: StateError('toString'));

        await withHook(() async {
          await send((c) async {
            final request = await c.postUrl(url('/throws'));
            request.headers.set('content-type', 'text/plain');
            expect(
              () => request.writeAll(['a', throwing, 'b'], ','),
              throwsStateError,
            );
            expect(() => request.write(throwing), throwsStateError);
            expect(() => request.writeln(throwing), throwsStateError);
            return request;
          });
        });
        await flushMacrotasks();

        expect(throwing.calls, 3);
        expect(received, 'a');
        expect(platform.calls.single.requestBody, 'a');
      });
    });

    test('holds chunked response body until EOF', () async {
      await enableReplayPayloads();
      final releaseSecond = Completer<void>();
      handler = (request) async {
        request.response.bufferOutput = false;
        request.response.headers
          ..set('content-type', 'text/plain')
          ..chunkedTransferEncoding = true;
        request.response.write('first-');
        await request.response.flush();
        await releaseSecond.future;
        request.response.write('second');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/chunked'));
        final response = await request.close();
        final firstSeen = Completer<void>();
        final buf = StringBuffer();
        final done = response.listen((chunk) {
          buf.write(utf8.decode(chunk));
          if (!firstSeen.isCompleted) firstSeen.complete();
        }).asFuture<void>();

        await firstSeen.future;
        await flushMacrotasks();
        expect(platform.calls, isEmpty);

        releaseSecond.complete();
        await done;
        await flushMacrotasks();
        expect(buf.toString(), 'first-second');
        client.close();
      });

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.responseBody, 'first-second');
      expect(platform.calls.single.statusCode, 200);
    });

    test('early cancel drops partial response body and omits transferSize',
        () async {
      await enableReplayPayloads();
      final releaseServer = Completer<void>();
      handler = (request) async {
        request.response.bufferOutput = false;
        request.response.headers.set('content-type', 'text/plain');
        request.response.contentLength = 500;
        request.response.write('x' * 100);
        await request.response.flush();
        await releaseServer.future;
        try {
          await request.response.close();
        } catch (_) {}
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/cancel'));
        final response = await request.close();
        final first = Completer<void>();
        final sub = response.listen((_) {
          if (!first.isCompleted) first.complete();
        });
        await first.future;
        await sub.cancel();
        releaseServer.complete();
        await flushMacrotasks();
        client.close(force: true);
      });

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    Future<void> dropMidBody(HttpRequest request) async {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.write(
        'HTTP/1.1 200 OK\r\n'
        'Content-Type: text/plain\r\n'
        'Content-Length: 100\r\n'
        '\r\n'
        'partial',
      );
      await socket.flush();
      socket.destroy();
    }

    test('mid-body stream error forwards error unchanged and omits body/size',
        () async {
      await enableReplayPayloads();
      handler = dropMidBody;

      Object? caught;
      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/err'));
        final response = await request.close();
        try {
          await readBody(response);
        } catch (e) {
          caught = e;
        }
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(caught, isA<HttpException>());
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    test('mid-body stream error without onError adds no unhandled error',
        () async {
      await enableReplayPayloads();
      handler = dropMidBody;

      final received = <int>[];
      final uncaught = <Object>[];
      final done = Completer<void>();
      await runZonedGuarded(
        () => withHook(() async {
          final client = HttpClient();
          final request = await client.getUrl(url('/err'));
          final response = await request.close();
          response.listen(received.addAll, onDone: done.complete);
          await done.future;
          client.close(force: true);
        }),
        (error, _) => uncaught.add(error),
      );
      await flushMacrotasks();

      expect(utf8.decode(received), 'partial');
      expect(uncaught, isEmpty);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
    });

    group('unread response', () {
      late _ControlledRequest request;
      late HttpClientResponse response;

      void sendRequest(FakeAsync async) {
        request = _ControlledRequest(url('/unread'));
        unawaited(
          withHook(
            () async {
              final opened = await HttpClient().postUrl(request.uri);
              opened.headers.set('content-type', 'text/plain');
              opened.write('req-body');
              response = await opened.close();
            },
            previous: _ClientOverrides(
              _FakeClient((_) => Future<HttpClientRequest>.value(request)),
            ),
          ),
        );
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
          unawaited(readBody(response).then((v) => body = v));
          request.source.add(utf8.encode('o'));
          async.elapse(Duration.zero);
          expect(platform.calls, isEmpty);

          request.source.add(utf8.encode('k'));
          unawaited(request.source.close());
          async.elapse(const Duration(hours: 1));

          expect(body, 'ok');
          final call = platform.calls.single;
          expect(call.statusCode, 200);
          expect(call.requestBody, 'req-body');
          expect(call.responseBody, 'ok');
          expect(call.transferSize, 2);
        });
      });

      test('is dropped when read after recording stops', () async {
        await enableReplayPayloads();
        fakeAsync((async) {
          sendRequest(async);
          unawaited(Posthog().stopSessionRecording());
          async.elapse(Duration.zero);
          String? body;
          unawaited(readBody(response).then((v) => body = v));
          request.source.add(utf8.encode('ok'));
          unawaited(request.source.close());
          async.elapse(Duration.zero);

          expect(body, 'ok');
          expect(platform.calls, isEmpty);
        });
      });

      for (final (name, handOver) in [
        ('detachSocket', (HttpClientResponse r) => r.detachSocket()),
        ('redirect', (HttpClientResponse r) => r.redirect()),
      ]) {
        test('$name() records it at once', () async {
          await enableReplayPayloads();
          fakeAsync((async) {
            final clock = Stopwatch()..start();
            sendRequest(async);
            final untilHeaders = clock.elapsed;
            // The session clock is real, so only real time tells the headers
            // and the hand-over apart.
            while (clock.elapsed <= untilHeaders * 2) {}
            unawaited(handOver(response));
            async.elapse(Duration.zero);

            final call = platform.calls.single;
            expect(call.responseBody, isNull);
            expect(call.transferSize, isNull);
            expect(call.duration, greaterThan(untilHeaders));
          });
        });
      }

      test('done and close() with separate futures keep the body being read',
          () async {
        await enableReplayPayloads();
        fakeAsync((async) {
          request = _ControlledRequest(url('/separate-futures'));
          late HttpClientRequest opened;
          unawaited(
            withHook(
              () async {
                opened = await HttpClient().postUrl(request.uri);
                response = await opened.close();
                await opened.done;
              },
              previous: _ClientOverrides(
                _FakeClient((_) => Future<HttpClientRequest>.value(request)),
              ),
            ),
          );
          async.flushMicrotasks();
          unawaited(readBody(response));
          opened.abort();
          async.elapse(Duration.zero);
          expect(platform.calls, isEmpty);

          request.source.add(utf8.encode('ok'));
          unawaited(request.source.close());
          async.elapse(Duration.zero);

          expect(platform.calls, hasLength(1));
          expect(platform.calls.single.responseBody, 'ok');
        });
      });
    });

    group('controlled response', () {
      Future<HttpClientResponse> respond(_ControlledRequest request) =>
          withHook(
            () async => (await HttpClient().getUrl(request.uri)).close(),
            previous: _ClientOverrides(
              _FakeClient((_) => Future<HttpClientRequest>.value(request)),
            ),
          );

      test('a full Content-Length body is kept when the app cancels early',
          () async {
        await enableReplayPayloads();
        final request = _ControlledRequest(url('/first'))..contentLength = 8;

        final response = await respond(request);
        request.source.add(utf8.encode('ok'));
        final first = await response.first;
        await request.source.close();
        await flushMacrotasks();

        expect(utf8.decode(first), 'ok');
        expect(platform.calls.single.responseBody, 'ok');
        expect(platform.calls.single.transferSize, 10);
      });

      for (final compressionState in [
        HttpClientResponseCompressionState.decompressed,
        null,
      ]) {
        test('$compressionState does not end at the declared length', () async {
          await enableReplayPayloads();
          final request = _ControlledRequest(url('/gzip'));
          request.response.state = compressionState;

          final response = await respond(request);
          final body = readBody(response);
          request.source.add(utf8.encode('ok'));
          await flushMacrotasks();
          expect(platform.calls, isEmpty);
          request.source.add(utf8.encode(' more'));
          await request.source.close();

          expect(await body, 'ok more');
          await flushMacrotasks();
          expect(platform.calls.single.responseBody, 'ok more');
        });
      }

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
        ('an allowed host', ['https://cdn.example.com/x'], 'ok'),
        ('nowhere', <String>[], 'ok'),
        ('a list that throws', null, null),
      ]) {
        test('redirect to $name', () async {
          await enableReplayPayloads();
          final request =
              _ControlledRequest(Uri.parse('https://api.example.com/r'));
          request.response.locations = locations;

          final response = await respond(request);
          request.source.add(utf8.encode('ok'));
          unawaited(request.source.close());

          expect(await readBody(response), 'ok');
          await flushMacrotasks();
          final call = platform.calls.single;
          expect(call.statusCode, 200);
          expect(call.responseBody, expected);
          expect(call.url, request.uri);
        });
      }
    });

    test(
        'transparently decompressed gzip captures full body past compressed Content-Length',
        () async {
      await enableReplayPayloads();
      final payload =
          '{"message":"${'decompress-me-' * 20}","token":"secret-val"}';
      final compressed = gzip.encode(utf8.encode(payload));
      expect(compressed.length, lessThan(payload.length));

      handler = (request) async {
        request.response.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        request.response.contentLength = compressed.length;
        request.response.add(compressed);
        await request.response.close();
      };

      late HttpClientResponseCompressionState compressionState;
      late int wireLength;
      late String body;
      await withHook(() async {
        final client = HttpClient()..autoUncompress = true;
        final request = await client.getUrl(url('/gzip-auto'));
        final response = await request.close();
        compressionState = response.compressionState;
        wireLength = response.contentLength;
        body = await readBody(response);
        client.close();
      });
      await flushMacrotasks();

      expect(
        compressionState,
        HttpClientResponseCompressionState.decompressed,
      );
      expect(wireLength, compressed.length);
      expect(body, payload);
      expect(platform.calls, hasLength(1));
      expect(
        platform.calls.single.responseBody,
        '[SessionRecording] Response body redacted as might contain: secret',
      );
    });

    test('an unread gzip response with Content-Length 0 is recorded at once',
        () async {
      await enableReplayPayloads();
      handler = (request) async {
        request.response.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        request.response.contentLength = 0;
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/gzip-empty'));
        final response = await request.close();
        expect(
          response.compressionState,
          HttpClientResponseCompressionState.decompressed,
        );
        expect(response.contentLength, 0);
        await flushMacrotasks();

        expect(platform.calls, hasLength(1));
        expect(platform.calls.single.statusCode, 200);
        expect(platform.calls.single.responseBody, isNull);

        await response.drain<void>();
        client.close();
      });
      await flushMacrotasks();
      expect(platform.calls, hasLength(1));
    });

    test('a gzip response with an unknown length keeps its body', () async {
      await enableReplayPayloads();
      handler = (request) async {
        request.response.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        request.response.add(gzip.encode(utf8.encode('{"ok":true}')));
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/gzip-chunked'));
        final response = await request.close();
        expect(response.contentLength, -1);
        expect(await readBody(response), '{"ok":true}');
        client.close();
      });
      await flushMacrotasks();

      expect(platform.calls.single.responseBody, '{"ok":true}');
    });

    test(
        'transparently decompressed gzip with Content-Length > 1MB emits size marker even when cancelled after chunk 1',
        () async {
      await enableReplayPayloads();
      const alphabet =
          'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
      final rng = Random(42);
      final randomChars = List<int>.generate(
        1450000,
        (_) => alphabet.codeUnitAt(rng.nextInt(alphabet.length)),
      );
      final payloadBytes = <int>[
        ...utf8.encode('{"data":"'),
        ...randomChars,
        ...utf8.encode('"}'),
      ];
      final compressed = gzip.encode(payloadBytes);
      expect(compressed.length, greaterThan(maxNetworkBodyBytes));

      handler = (request) async {
        request.response.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        request.response.contentLength = compressed.length;
        request.response.add(compressed);
        await request.response.close();
      };

      late HttpClientResponseCompressionState compressionState;
      await withHook(() async {
        final client = HttpClient()..autoUncompress = true;
        final request = await client.getUrl(url('/gzip-big'));
        final response = await request.close();
        compressionState = response.compressionState;
        final firstChunk = Completer<void>();
        final sub = response.listen((_) {
          if (!firstChunk.isCompleted) firstChunk.complete();
        });
        await firstChunk.future;
        await sub.cancel();
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(
        compressionState,
        HttpClientResponseCompressionState.decompressed,
      );
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.responseBody, bodyTooLargeMarker);
    });

    test(
        'undecoded compressed response (autoUncompress=false) is omitted in Step 1',
        () async {
      await enableReplayPayloads();
      final compressed = gzip.encode(utf8.encode('{"hello":"compressed"}'));
      handler = (request) async {
        request.response.headers
          ..set('content-type', 'application/json')
          ..set('content-encoding', 'gzip');
        request.response.contentLength = compressed.length;
        request.response.add(compressed);
        await request.response.close();
      };

      late HttpClientResponseCompressionState compressionState;
      await withHook(() async {
        final client = HttpClient()..autoUncompress = false;
        final request = await client.getUrl(url('/gzip-raw'));
        final response = await request.close();
        compressionState = response.compressionState;
        await response.drain<void>();
        client.close();
      });
      await flushMacrotasks();

      expect(compressionState, HttpClientResponseCompressionState.compressed);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.responseBody, isNull);
    });

    test(
        'detachSocket finalizes incomplete and omits responseBody/transferSize',
        () async {
      await enableReplayPayloads();
      handler = (request) async {
        request.response.headers.set('content-type', 'text/plain');
        request.response.contentLength = 50;
        request.response.write('x' * 50);
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/detach'));
        final response = await request.close();
        final socket = await response.detachSocket();
        socket.destroy();
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.statusCode, 200);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    test('enforces Steps 1-3 precedence and exact 1,000,000-byte boundary',
        () async {
      await enableReplayPayloads();
      final exactBody = 'a' * maxNetworkBodyBytes;
      final overBody = 'a' * (maxNetworkBodyBytes + 1);
      handler = (request) async {
        switch (request.uri.path) {
          case '/img':
            request.response.headers.set('content-type', 'image/png');
            request.response.add([1, 2, 3]);
          case '/grpc':
            request.response.headers.set('content-type', 'application/grpc');
            request.response.add([1, 2, 3]);
          case '/sse':
            request.response.headers.set('content-type', 'text/event-stream');
            request.response.write('data: hi\n\n');
          case '/exact':
            request.response.headers.set('content-type', 'text/plain');
            request.response.contentLength = exactBody.length;
            request.response.write(exactBody);
          case '/over':
            request.response.headers.set('content-type', 'text/plain');
            request.response.contentLength = overBody.length;
            request.response.write(overBody);
          default:
            request.response.headers.set('content-type', 'text/plain');
            request.response.write('ok');
        }
        await request.response.close();
      };

      final denyClient = _FakeClient(
        (_) => Future<HttpClientRequest>.value(
          _DenyHostRequest(Uri.parse('https://api.segment.io/v1/t')),
        ),
      );
      await withHook(
        () async {
          await send((c) => c.getUrl(url('/img')));
          await send((c) => c.getUrl(url('/grpc')));
          await send((c) => c.getUrl(url('/sse')));
          await send((c) => c.getUrl(url('/exact')));
          await send((c) => c.getUrl(url('/over')));
        },
      );
      await withHook(
        () async {
          final request = await HttpClient()
              .postUrl(Uri.parse('https://api.segment.io/v1/t'));
          request.headers.set('content-type', 'text/plain');
          request.contentLength = maxNetworkBodyBytes + 1;
          request.write('x');
          final response = await request.close();
          await readBody(response);
        },
        previous: _ClientOverrides(denyClient),
      );
      await flushMacrotasks();

      expect(platform.calls, hasLength(6));
      expect(platform.calls[0].responseBody, isNull);
      expect(platform.calls[1].responseBody, isNull);
      expect(platform.calls[2].responseBody, isNull);
      expect(platform.calls[3].responseBody?.length, maxNetworkBodyBytes);
      expect(platform.calls[4].responseBody, bodyTooLargeMarker);
      expect(platform.calls[5].requestBody, 'api.segment.io is in deny list');
      expect(platform.calls[5].responseBody, 'api.segment.io is in deny list');
    });

    test(
        'maskCapturedNetworkRequest runs on macrotask and replaces default scrubber',
        () async {
      var callbackCount = 0;
      await enableReplayPayloads(
        maskCapturedNetworkRequest: (req) {
          callbackCount++;
          if (req.url.endsWith('/drop')) return null;
          req.responseBody = 'masked:${req.responseBody}';
          return req;
        },
      );
      handler = (request) async {
        request.response.headers.set('content-type', 'application/json');
        request.response.write('{"password":"keep"}');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final req = await client.getUrl(url('/keep'));
        final res = await req.close();
        await readBody(res);
        // Immediately at read-eof, callback must NOT have run yet.
        expect(callbackCount, 0);
        await Future<void>.microtask(() {});
        expect(callbackCount, 0);
        await flushMacrotasks();

        final dropReq = await client.getUrl(url('/drop'));
        final dropRes = await dropReq.close();
        await readBody(dropRes);
        await flushMacrotasks();
        client.close();
      });

      expect(callbackCount, 2);
      expect(platform.calls, hasLength(1));
      expect(
        platform.calls.single.responseBody,
        'masked:{"password":"keep"}',
      );
    });

    test(
        'mid-stream stopSessionRecording drops entire record even after restart',
        () async {
      await enableReplayPayloads();
      final releaseSecond = Completer<void>();
      handler = (request) async {
        request.response.bufferOutput = false;
        request.response.headers
          ..set('content-type', 'text/plain')
          ..chunkedTransferEncoding = true;
        request.response.write('chunk1');
        await request.response.flush();
        await releaseSecond.future;
        request.response.write('chunk2');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/stop'));
        final response = await request.close();
        final first = Completer<void>();
        final done = response.listen((_) {
          if (!first.isCompleted) first.complete();
        }).asFuture<void>();

        await first.future;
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
        releaseSecond.complete();
        await done;
        await flushMacrotasks();
        client.close();
      });

      expect(platform.calls, isEmpty);
    });

    test(
        'remoteNetworkBodies=false omits body while keeping timing and headers',
        () async {
      await enableReplayPayloads(remoteBodies: false);
      handler = (request) async {
        await request.drain<void>();
        request.response.headers.set('content-type', 'application/json');
        request.response.write('{"secret":"nope"}');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final req = await client.postUrl(url('/no-body'));
        req.headers.set('content-type', 'application/json');
        req.write('{"req":"nope"}');
        final res = await req.close();
        await readBody(res);
        client.close();
      });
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
        'manual response.redirect() still records the 302 when body capture is enabled',
        () async {
      await enableReplayPayloads(captureBodies: true);
      handler = (request) async {
        if (request.uri.path == '/from') {
          request.response
            ..statusCode = 302
            ..headers.set('location', '/to')
            ..headers.set('content-type', 'text/plain')
            ..write('Redirecting...');
        } else {
          request.response
            ..statusCode = 200
            ..headers.set('content-type', 'text/plain')
            ..write('arrived');
        }
        await request.response.close();
      };

      late String finalBody;
      await withHook(() async {
        final client = HttpClient();
        final request = await client.getUrl(url('/from'));
        request.followRedirects = false;
        final response = await request.close();
        final redirected = await response.redirect();
        finalBody = await readBody(redirected);
        client.close();
      });
      await flushMacrotasks();

      expect(finalBody, 'arrived');
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.url, url('/from'));
      expect(platform.calls.single.statusCode, 302);
      expect(platform.calls.single.responseBody, isNull);
      expect(platform.calls.single.transferSize, isNull);
    });

    test(
        'writeAll stays lazy on octet-stream and stops buffering past 1MB while delivering all items',
        () async {
      await enableReplayPayloads(captureBodies: true);

      // (a) application/octet-stream: 0 items pulled before _inner.writeAll consumes them.
      var pulledBeforeInner = -1;
      var pulled = 0;
      Iterable<Object?> octetItems() sync* {
        for (var i = 0; i < 3; i++) {
          pulled++;
          yield 'chunk-$i';
        }
      }

      final deliveredOctet = <Object?>[];
      final octetReq = _WriteAllCaptureRequest(
        Uri.parse('https://example.com/bin'),
        onWriteAll: (objects, separator) {
          pulledBeforeInner = pulled;
          deliveredOctet.addAll(objects);
        },
      )..headers.set('content-type', 'application/octet-stream');
      await withHook(
        () async {
          final req = await HttpClient().postUrl(octetReq.uri);
          req.headers.set('content-type', 'application/octet-stream');
          req.writeAll(octetItems(), ',');
          final res = await req.close();
          await readBody(res);
        },
        previous: _ClientOverrides(
          _FakeClient(
            (_) => Future<HttpClientRequest>.value(octetReq),
          ),
        ),
      );
      await flushMacrotasks();

      expect(pulledBeforeInner, 0);
      expect(deliveredOctet, ['chunk-0', 'chunk-1', 'chunk-2']);
      expect(platform.calls.single.requestBody, isNull);

      // (b) >1 MB lazy generator stops buffering at 1,000,000 bytes, emits
      // bodyTooLargeMarker, and still delivers every item to _inner.
      platform.calls.clear();
      final items = List<_CountingString>.generate(
        1100,
        (_) => _CountingString('a' * 1000),
      );
      Iterable<Object?> bigItems() sync* {
        for (final item in items) {
          yield item;
        }
      }

      var receivedBytes = 0;
      handler = (request) async {
        await for (final chunk in request) {
          receivedBytes += chunk.length;
        }
        request.response.headers.set('content-type', 'text/plain');
        request.response.write('ok');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final req = await client.postUrl(url('/big-write-all'));
        req.headers.set('content-type', 'text/plain');
        req.writeAll(bigItems());
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(receivedBytes, 1100 * 1000);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, bodyTooLargeMarker);
      // Items 0..1000 are stringified once for both _inner and capture.
      expect(items.first.toStringCalls, 1);
      expect(items[1000].toStringCalls, 1);
      expect(
        items.sublist(1001).every((item) => item.toStringCalls == 1),
        isTrue,
      );

      // (c) Item 1000 trips overflow: items up to it reach _inner as Strings,
      // later ones as the original objects.
      platform.calls.clear();
      final delivered = <Object?>[];
      final fakeReq = _WriteAllCaptureRequest(
        Uri.parse('https://example.com/big-write-all-fake'),
        onWriteAll: (objects, _) => delivered.addAll(objects),
      );
      await withHook(
        () async {
          final req = await HttpClient().postUrl(fakeReq.uri);
          req.headers.set('content-type', 'text/plain');
          req.writeAll(bigItems());
          final res = await req.close();
          await readBody(res);
        },
        previous: _ClientOverrides(
          _FakeClient((_) => Future<HttpClientRequest>.value(fakeReq)),
        ),
      );
      await flushMacrotasks();

      expect(delivered, hasLength(items.length));
      expect(delivered.take(1001), everyElement(isA<String>()));
      for (var i = 1001; i < items.length; i++) {
        expect(delivered[i], same(items[i]));
      }
      expect(platform.calls.single.requestBody, bodyTooLargeMarker);
    });

    test(
        'writeAll records Step 2 deny-list and Step 3 oversized placeholders without buffering',
        () async {
      await enableReplayPayloads(captureBodies: true);

      // (a) Deny-listed host with non-empty writeAll emits host deny-list marker.
      final denyDelivered = <Object?>[];
      final denyReq = _WriteAllCaptureRequest(
        Uri.parse('https://api.segment.io/v1/t'),
        onWriteAll: (objects, _) => denyDelivered.addAll(objects),
      );
      await withHook(
        () async {
          final req = await HttpClient().postUrl(denyReq.uri);
          req.headers.set('content-type', 'text/plain');
          req.writeAll(['hello', 'world'], ',');
          final res = await req.close();
          await readBody(res);
        },
        previous: _ClientOverrides(
          _FakeClient((_) => Future<HttpClientRequest>.value(denyReq)),
        ),
      );

      // (b) Declared Content-Length > 1MB with non-empty writeAll emits bodyTooLargeMarker.
      final bigDelivered = <Object?>[];
      final bigReq = _WriteAllCaptureRequest(
        Uri.parse('https://example.com/big-write-all-declared'),
        onWriteAll: (objects, _) => bigDelivered.addAll(objects),
      );
      await withHook(
        () async {
          final req = await HttpClient().postUrl(bigReq.uri);
          req.headers.set('content-type', 'text/plain');
          req.contentLength = maxNetworkBodyBytes + 1;
          req.writeAll(['', ''], ',');
          final res = await req.close();
          await readBody(res);
        },
        previous: _ClientOverrides(
          _FakeClient((_) => Future<HttpClientRequest>.value(bigReq)),
        ),
      );

      // (c) Empty writeAll to a deny-listed host still omits requestBody (hasBody = false).
      final emptyDenyReq = _WriteAllCaptureRequest(
        Uri.parse('https://api.segment.io/v1/empty'),
        onWriteAll: (objects, _) => objects.toList(),
      );
      await withHook(
        () async {
          final req = await HttpClient().postUrl(emptyDenyReq.uri);
          req.headers.set('content-type', 'text/plain');
          req.writeAll(const <Object?>[], ',');
          final res = await req.close();
          await readBody(res);
        },
        previous: _ClientOverrides(
          _FakeClient((_) => Future<HttpClientRequest>.value(emptyDenyReq)),
        ),
      );
      await flushMacrotasks();

      expect(denyDelivered, ['hello', 'world']);
      expect(bigDelivered, ['', '']);
      expect(platform.calls, hasLength(3));
      expect(platform.calls[0].requestBody, 'api.segment.io is in deny list');
      expect(platform.calls[1].requestBody, bodyTooLargeMarker);
      expect(platform.calls[2].requestBody, isNull);
    });

    test(
        'default timing-only config records all 45 concurrent requests through PosthogFlutterIO without dropping at 32',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // TestWidgetsFlutterBinding installs a mock HttpOverrides that returns
      // 400 with no loopback request; restore the prior global override so
      // this test exercises 45 real concurrent loopback requests.
      HttpOverrides.global = globalBefore;
      const channel = MethodChannel('posthog_flutter');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final sentEvents = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'sendNetworkEvent') {
          sentEvents.add(call.arguments as Map<Object?, Object?>);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final ioPlatform = PosthogFlutterIO();
      PosthogFlutterPlatformInterface.instance = ioPlatform;
      addTearDown(() => PosthogFlutterPlatformInterface.instance = platform);

      final config = PostHogConfig('test_project_token')..sessionReplay = true;
      expect(config.sessionReplayConfig.captureNetworkHeaders, isFalse);
      expect(config.sessionReplayConfig.captureNetworkBodies, isFalse);
      expect(config.sessionReplayConfig.maskCapturedNetworkRequest, isNull);
      await Posthog().setup(config);
      PostHogNetworkCaptureState.instance.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: true,
      );

      handler = (request) async {
        request.response.write('ok');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        await Future.wait(
          List.generate(45, (i) async {
            final req = await client.getUrl(url('/burst/$i'));
            final res = await req.close();
            await readBody(res);
          }),
        );
        client.close();
      });

      for (var i = 0; i < 50 && sentEvents.length < 45; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      expect(sentEvents, hasLength(45));
      expect(
        sentEvents.map((e) => Uri.parse(e['url']! as String).path),
        unorderedEquals([for (var i = 0; i < 45; i++) '/burst/$i']),
      );
      expect(
        sentEvents.every(
          (e) =>
              e['requestHeaders'] == null &&
              e['responseHeaders'] == null &&
              e['requestBody'] == null &&
              e['responseBody'] == null,
        ),
        isTrue,
      );
    });

    test('skips WebSocket upgrade and own-ingestion URLs', () async {
      await enableReplayPayloads(
          host: 'http://${server.address.host}:${server.port}');
      handler = (request) async {
        request.response.statusCode = 200;
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final wsReq = await client.getUrl(url('/ws'));
        wsReq.headers.set('Upgrade', 'websocket');
        final wsRes = await wsReq.close();
        await readBody(wsRes);

        final ownReq = await client.postUrl(url('/batch/'));
        final ownRes = await ownReq.close();
        await readBody(ownRes);
        client.close();
      });
      await flushMacrotasks();

      expect(platform.calls, isEmpty);
    });

    test(
        'Dio CancelToken mid-body via PostHogHttpOverrides records status and headers without partial body or transferSize',
        () async {
      await enableReplayPayloads();
      final releaseServer = Completer<void>();
      handler = (request) async {
        await request.drain<void>();
        request.response.bufferOutput = false;
        request.response.statusCode = 200;
        request.response.headers.set('content-type', 'text/plain');
        request.response.headers.set('x-custom', 'yes');
        request.response.contentLength = 100;
        request.response.write('chunk-1');
        await request.response.flush();
        await releaseServer.future;
        try {
          await request.response.close();
        } catch (_) {}
      };

      await withHook(() async {
        final dio = Dio();
        final cancelToken = CancelToken();
        try {
          await expectLater(
            dio.getUri<String>(
              url('/dio-cancel-mid-body'),
              cancelToken: cancelToken,
              onReceiveProgress: (received, _) {
                if (received > 0 && !cancelToken.isCancelled) {
                  cancelToken.cancel('cancelled mid-body');
                }
              },
            ),
            throwsA(
              isA<DioException>().having(
                (e) => e.type,
                'type',
                DioExceptionType.cancel,
              ),
            ),
          );
        } finally {
          if (!releaseServer.isCompleted) releaseServer.complete();
          dio.close(force: true);
        }
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.responseHeaders?['content-type'], 'text/plain');
      expect(call.responseHeaders?['x-custom'], 'yes');
      expect(call.responseBody, isNull);
      expect(call.transferSize, isNull);
    });

    test(
        'post-headers request.abort() preserves full response body and transferSize when server finishes streaming',
        () async {
      await enableReplayPayloads();
      final aborted = Completer<void>();
      handler = (request) async {
        await request.drain<void>();
        request.response.bufferOutput = false;
        request.response.statusCode = 200;
        request.response.headers.set('content-type', 'text/plain');
        request.response.contentLength = 14;
        request.response.write('chunk-1');
        await request.response.flush();
        await aborted.future;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        request.response.write('chunk-2');
        await request.response.close();
      };

      final receivedChunks = <int>[];
      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/abort-after-headers'));
        request.headers.set('content-type', 'text/plain');
        request.write('req-body');
        final response = await request.close();

        final firstChunk = Completer<void>();
        final streamDone = Completer<void>();
        response.listen(
          (chunk) {
            receivedChunks.addAll(chunk);
            if (!firstChunk.isCompleted) firstChunk.complete();
          },
          onDone: () {
            if (!streamDone.isCompleted) streamDone.complete();
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!streamDone.isCompleted) {
              streamDone.completeError(error, stackTrace);
            }
          },
        );

        await firstChunk.future;
        request.abort();
        await flushMacrotasks();
        expect(platform.calls, isEmpty);

        aborted.complete();
        await streamDone.future;
        client.close();
      });
      await flushMacrotasks();

      expect(utf8.decode(receivedChunks), 'chunk-1chunk-2');
      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.responseBody, 'chunk-1chunk-2');
      expect(call.requestBody, 'req-body');
      expect(call.transferSize, isNotNull);
    });

    test(
        'POST with request.abort() and mid-body stream cancel preserves requestBody, status, and response headers',
        () async {
      await enableReplayPayloads();
      final releaseServer = Completer<void>();
      handler = (request) async {
        await request.drain<void>();
        request.response.bufferOutput = false;
        request.response.statusCode = 201;
        request.response.headers.set('content-type', 'text/plain');
        request.response.headers.set('x-probe', 'ok');
        request.response.contentLength = 14;
        request.response.write('chunk-1');
        await request.response.flush();
        await releaseServer.future;
        try {
          request.response.write('chunk-2');
          await request.response.close();
        } catch (_) {}
      };

      await withHook(() async {
        final client = HttpClient();
        try {
          final request =
              await client.postUrl(url('/abort-and-cancel-mid-body'));
          request.headers.set('content-type', 'text/plain');
          request.write('important-request-body');
          final response = await request.close();

          final firstChunk = Completer<void>();
          final sub = response.listen(
            (_) {
              if (!firstChunk.isCompleted) firstChunk.complete();
            },
            onError: (Object _, StackTrace __) {},
          );

          await firstChunk.future;
          request.abort();
          await sub.cancel();
        } finally {
          if (!releaseServer.isCompleted) releaseServer.complete();
          client.close(force: true);
        }
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 201);
      expect(call.responseHeaders?['x-probe'], 'ok');
      expect(call.requestBody, 'important-request-body');
      expect(call.responseBody, isNull);
      expect(call.transferSize, isNull);
    });

    test('request.abort() on an unread response records it at once', () async {
      await enableReplayPayloads();
      handler = (request) async {
        await request.drain<void>();
        request.response.statusCode = 200;
        request.response.headers.set('content-type', 'text/plain');
        request.response.write('unread-body');
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/abort-unread-response'));
        request.headers.set('content-type', 'text/plain');
        request.write('req-body');
        await request.close();
        request.abort();
        await flushMacrotasks();
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, 200);
      expect(call.responseHeaders?['content-type'], 'text/plain');
      expect(call.requestBody, 'req-body');
      expect(call.responseBody, isNull);
      expect(call.transferSize, isNull);
    });

    test('request.abort() before response omits status and request body',
        () async {
      await enableReplayPayloads();
      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/abort-before-response'));
        request.headers.set('content-type', 'text/plain');
        request.contentLength = 8;
        request.write('req-body');
        request.abort();
        await expectLater(request.done, throwsA(isA<HttpException>()));
        await expectLater(request.close(), throwsA(isA<HttpException>()));
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.statusCode, isNull);
      expect(call.requestBody, isNull);
      expect(call.responseHeaders, isNull);
      expect(call.responseBody, isNull);
      expect(call.transferSize, isNull);
    });

    test('request.abort() before close() omits a request body placeholder',
        () async {
      await enableReplayPayloads();
      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/abort-too-large'));
        request.headers.set('content-type', 'text/plain');
        // Over the size limit, so the record would carry a placeholder.
        request.contentLength = 2000000;
        request.write('req-body');
        request.abort();
        await expectLater(request.done, throwsA(isA<HttpException>()));
        client.close(force: true);
      });
      await flushMacrotasks();

      expect(platform.calls.single.requestBody, isNull);
    });

    test('request.abort() after close() keeps the complete request body',
        () async {
      await enableReplayPayloads();
      final release = Completer<void>();
      handler = (request) => release.future;

      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/abort-after-close'));
        request.headers.set('content-type', 'text/plain');
        request.contentLength = 8;
        request.write('req-body');
        final failed = expectLater(request.close(), throwsA(anything));
        request.abort();
        await failed;
        client.close(force: true);
      });
      release.complete();
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.requestBody, 'req-body');
      expect(call.statusCode, isNull);
      expect(call.responseBody, isNull);
      expect(call.transferSize, isNull);
    });

    final failedUploads =
        <String, Future<Object?> Function(HttpClientRequest request)>{
      'flush()': (request) => request.flush(),
      'addStream()': (request) => request.addStream(const Stream.empty()),
    };
    for (final MapEntry(key: name, value: upload) in failedUploads.entries) {
      test('a failed $name omits the request body', () async {
        await enableReplayPayloads();
        final inner = _FakeClient(
          (_) => Future<HttpClientRequest>.value(_FailingUploadRequest()),
        );

        await withHook(
          () async {
            final request = await HttpClient().postUrl(url('/upload'));
            request.write('req-body');
            await expectLater(upload(request), throwsA(isA<StateError>()));
            request.abort();
          },
          previous: _ClientOverrides(inner),
        );
        await flushMacrotasks();

        expect(platform.calls, hasLength(1));
        expect(platform.calls.single.requestBody, isNull);
        expect(platform.calls.single.transferSize, isNull);
      });
    }

    final bodyWriters = <String, void Function(HttpClientRequest, String)>{
      'write()': (request, text) => request.write(text),
      'add()': (request, text) => request.add(utf8.encode(text)),
      'writeAll()': (request, text) => request.writeAll([text]),
    };
    final captureSwitches =
        <String, void Function(PostHogSessionReplayConfig, bool)>{
      'captureNetworkBodies': (config, value) =>
          config.captureNetworkBodies = value,
      'captureNetworkTelemetry': (config, value) =>
          config.captureNetworkTelemetry = value,
    };

    // Turns [setCapture] off for the first write only. Returns the sent body.
    Future<String> postWithSkippedStart(
      void Function(HttpClientRequest, String) writeBody,
      void Function(PostHogSessionReplayConfig, bool) setCapture, {
      int? contentLength,
    }) async {
      final config = (await enableReplayPayloads()).sessionReplayConfig;
      final received = Completer<String>();
      handler = (request) async {
        received.complete(await utf8.decodeStream(request));
        await request.response.close();
      };

      await withHook(() async {
        final client = HttpClient();
        final request = await client.postUrl(url('/skipped-start'));
        request.headers.set('content-type', 'application/json');
        if (contentLength != null) request.contentLength = contentLength;
        setCapture(config, false);
        writeBody(request, '{"password":');
        setCapture(config, true);
        writeBody(request, '"hunter2"}'.padRight((contentLength ?? 0) - 12));
        await readBody(await request.close());
        client.close();
      });
      await flushMacrotasks();
      return received.future;
    }

    for (final MapEntry(key: writer, value: writeBody) in bodyWriters.entries) {
      for (final MapEntry(key: option, value: setCapture)
          in captureSwitches.entries) {
        test(
            'omits the request body when $option was off for the first $writer',
            () async {
          final received = await postWithSkippedStart(writeBody, setCapture);

          expect(received, '{"password":"hunter2"}');
          expect(platform.calls, hasLength(1));
          expect(platform.calls.single.statusCode, 200);
          expect(platform.calls.single.requestBody, isNull);
        });
      }

      test('keeps the size placeholder when the first $writer was skipped',
          () async {
        const length = maxNetworkBodyBytes + 1;
        final received = await postWithSkippedStart(
          writeBody,
          captureSwitches['captureNetworkBodies']!,
          contentLength: length,
        );

        expect(received, hasLength(length));
        expect(platform.calls.single.requestBody, bodyTooLargeMarker);
      });
    }

    test(
        'write, writeln, and writeAll do not stringify objects when body capture is disabled',
        () async {
      await enableReplayPayloads(captureHeaders: false, captureBodies: false);
      handler = (request) async {
        await request.drain<void>();
        request.response.headers.set('content-type', 'text/plain');
        request.response.write('ok');
        await request.response.close();
      };

      final writeObj = _CountingString('hello');
      final writelnObj = _CountingString('world');
      final allObj1 = _CountingString('one');
      final allObj2 = _CountingString('two');

      await withHook(() async {
        final client = HttpClient();
        final req = await client.postUrl(url('/no-stringify'));
        req.headers.set('content-type', 'text/plain');
        req.write(writeObj);
        req.writeln(writelnObj);
        req.writeAll([allObj1, allObj2], ',');
        req.writeCharCode(0x21);
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(writeObj.toStringCalls, 1);
      expect(writelnObj.toStringCalls, 1);
      expect(allObj1.toStringCalls, 1);
      expect(allObj2.toStringCalls, 1);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, isNull);

      platform.calls.clear();
      await enableReplayPayloads(captureHeaders: true, captureBodies: true);

      final capturedWrite = _CountingString('hello');
      final capturedWriteln = _CountingString('world');
      final capturedAll1 = _CountingString('one');
      final capturedAll2 = _CountingString('two');

      await withHook(() async {
        final client = HttpClient();
        final req = await client.postUrl(url('/with-stringify'));
        req.headers.set('content-type', 'text/plain');
        req.write(capturedWrite);
        req.writeln(capturedWriteln);
        req.writeAll([capturedAll1, capturedAll2], ',');
        req.writeCharCode(0x21);
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, 'helloworld\none,two!');
    });

    test(
        'write and writeln stop stringifying after Step 1 skip or body overflow',
        () async {
      await enableReplayPayloads(captureHeaders: true, captureBodies: true);
      handler = (request) async {
        await request.drain<void>();
        request.response.headers.set('content-type', 'text/plain');
        request.response.write('ok');
        await request.response.close();
      };

      final firstSkipped = _CountingString('first');
      final afterSkipWrite = _CountingString('second');
      final afterSkipWriteln = _CountingString('third');

      await withHook(() async {
        final client = HttpClient();
        final req = await client.postUrl(url('/skip-no-restringify'));
        req.headers.set('content-type', 'application/octet-stream');
        req.write(firstSkipped);
        req.write(afterSkipWrite);
        req.writeln(afterSkipWriteln);
        req.writeCharCode(0x21);
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(afterSkipWrite.toStringCalls, 1);
      expect(afterSkipWriteln.toStringCalls, 1);
      expect(platform.calls, hasLength(1));

      platform.calls.clear();
      final afterDirectOverflowWrite = _CountingString('after-direct-write');
      final afterDirectOverflowWriteln =
          _CountingString('after-direct-writeln');

      await withHook(() async {
        final client = HttpClient();
        final req =
            await client.postUrl(url('/overflow-direct-no-restringify'));
        req.headers.set('content-type', 'text/plain');
        req.write('a' * (maxNetworkBodyBytes + 1));
        req.write(afterDirectOverflowWrite);
        req.writeln(afterDirectOverflowWriteln);
        req.writeCharCode(0x21);
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(afterDirectOverflowWrite.toStringCalls, 1);
      expect(afterDirectOverflowWriteln.toStringCalls, 1);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, bodyTooLargeMarker);

      platform.calls.clear();
      final afterCollectorOverflowWrite =
          _CountingString('after-collector-write');
      final afterCollectorOverflowWriteln =
          _CountingString('after-collector-writeln');

      await withHook(() async {
        final client = HttpClient();
        final req =
            await client.postUrl(url('/overflow-collector-no-restringify'));
        req.headers.set('content-type', 'text/plain');
        req.write('a' * 600000);
        req.write('b' * 600000);
        req.write(afterCollectorOverflowWrite);
        req.writeln(afterCollectorOverflowWriteln);
        req.writeCharCode(0x21);
        final res = await req.close();
        await readBody(res);
        client.close();
      });
      await flushMacrotasks();

      expect(afterCollectorOverflowWrite.toStringCalls, 1);
      expect(afterCollectorOverflowWriteln.toStringCalls, 1);
      expect(platform.calls, hasLength(1));
      expect(platform.calls.single.requestBody, bodyTooLargeMarker);
    });
  });
}

class _CountingString {
  _CountingString(this.value);

  final String value;
  int toStringCalls = 0;

  @override
  String toString() {
    toStringCalls++;
    return value;
  }
}

class _WriteAllCaptureRequest implements HttpClientRequest {
  _WriteAllCaptureRequest(this.uri, {required this.onWriteAll});

  @override
  final Uri uri;
  final void Function(Iterable<Object?> objects, String separator) onWriteAll;
  @override
  String get method => 'POST';
  @override
  int contentLength = -1;
  @override
  Encoding encoding = utf8;
  @override
  final HttpHeaders headers = _MemoryHttpHeaders();

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    onWriteAll(objects, separator);
  }

  @override
  Future<HttpClientResponse> close() async => _DenyHostResponse();

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemoryHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = {};

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _map.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = [value.toString()];
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _map.forEach(action);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DenyHostRequest implements HttpClientRequest {
  _DenyHostRequest(this.uri);

  @override
  final Uri uri;
  @override
  String get method => 'POST';
  @override
  int contentLength = -1;
  @override
  Encoding encoding = utf8;
  @override
  final HttpHeaders headers = _MemoryHttpHeaders();

  @override
  void write(Object? object) {}

  @override
  Future<HttpClientResponse> close() async => _DenyHostResponse();

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControlledRequest extends _DenyHostRequest {
  _ControlledRequest(super.uri);

  final source = StreamController<List<int>>();
  late final response = _ControlledResponse(source.stream);

  @override
  Future<HttpClientResponse> close() => Future.value(response);

  @override
  Future<HttpClientResponse> get done => Future.value(response);

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}
}

class _ControlledResponse extends _DenyHostResponse {
  _ControlledResponse(this._stream);

  final Stream<List<int>> _stream;

  // The getters throw when these are null.
  List<String>? locations = [];
  HttpClientResponseCompressionState? state =
      HttpClientResponseCompressionState.notCompressed;

  @override
  List<RedirectInfo> get redirects => [
        for (final location in locations ?? (throw StateError('redirects')))
          _FakeRedirect(Uri.parse(location)),
      ];

  @override
  HttpClientResponseCompressionState get compressionState =>
      state ?? (throw StateError('compressionState'));

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Future<Socket> detachSocket() => Completer<Socket>().future;

  @override
  Future<HttpClientResponse> redirect([
    String? method,
    Uri? url,
    bool? followLoops,
  ]) =>
      Completer<HttpClientResponse>().future;
}

class _FakeRedirect implements RedirectInfo {
  _FakeRedirect(this.location);

  @override
  final Uri location;
  @override
  int get statusCode => 302;
  @override
  String get method => 'GET';
}

class _DenyHostResponse extends Stream<List<int>>
    implements HttpClientResponse {
  @override
  int get statusCode => 200;
  @override
  int get contentLength => 2;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  final HttpHeaders headers = _MemoryHttpHeaders()
    ..set('content-type', 'text/plain');

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.value(utf8.encode('ok')).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
