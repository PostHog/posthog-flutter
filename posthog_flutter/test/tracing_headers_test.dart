import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';

import 'posthog_flutter_platform_interface_fake.dart';

class _IdentityPlatform extends PosthogFlutterPlatformFake {
  String distinctId = 'user-123';
  String? sessionId = 'session-123';
  int lookups = 0;
  bool throwOnLookup = false;
  bool optedOut = false;
  bool platformSendsHeaders = false;
  Completer<String>? pendingDistinctId;

  @override
  Future<({String distinctId, String? sessionId})> getTracingIds() async {
    lookups++;
    if (throwOnLookup) throw StateError('lookup failure');
    if (optedOut) return (distinctId: '', sessionId: null);
    final id = await (pendingDistinctId?.future ?? Future.value(distinctId));
    return (distinctId: id, sessionId: sessionId);
  }

  @override
  bool sendsTracingHeaders(Uri url) => platformSendsHeaders;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _IdentityPlatform platform;
  final url = Uri.parse('https://api.example.com/v1/work');

  Future<void> setupWith(List<String>? hosts) async {
    final config = PostHogConfig('test_project_token')..tracingHeaders = hosts;
    await Posthog().setup(config);
  }

  setUp(() async {
    platform = _IdentityPlatform();
    PosthogFlutterPlatformInterface.instance = platform;
    await Posthog().close();
  });

  tearDown(() => Posthog().close());

  test('returns both headers for a listed host', () async {
    await setupWith(['api.example.com']);

    expect(await Posthog().getTracingHeaders(url), {
      'X-POSTHOG-DISTINCT-ID': 'user-123',
      'X-POSTHOG-SESSION-ID': 'session-123',
    });
  });

  test('matches the host after trimming and ignoring case', () async {
    await setupWith([' API.Example.com ']);

    expect(
      await Posthog()
          .getTracingHeaders(Uri.parse('https://Api.EXAMPLE.com:8443/x')),
      hasLength(2),
    );
  });

  test('returns nothing for an unlisted host without reading identity',
      () async {
    await setupWith(['api.example.com']);

    for (final other in [
      'https://other.example/v1/work',
      'https://sub.api.example.com/v1/work',
      'https://example.com/v1/work',
    ]) {
      expect(await Posthog().getTracingHeaders(Uri.parse(other)), isEmpty);
    }
    expect(platform.lookups, 0);
  });

  test('returns nothing when the option is unset, empty, or before setup',
      () async {
    expect(await Posthog().getTracingHeaders(url), isEmpty);

    await setupWith(null);
    expect(await Posthog().getTracingHeaders(url), isEmpty);

    await setupWith([]);
    expect(await Posthog().getTracingHeaders(url), isEmpty);
    expect(platform.lookups, 0);
  });

  test('omits the session header when no session is active', () async {
    platform.sessionId = null;
    await setupWith(['api.example.com']);

    expect(await Posthog().getTracingHeaders(url), {
      'X-POSTHOG-DISTINCT-ID': 'user-123',
    });
  });

  test('omits the distinct id header when the distinct id is empty', () async {
    platform.distinctId = '';
    await setupWith(['api.example.com']);

    expect(await Posthog().getTracingHeaders(url), {
      'X-POSTHOG-SESSION-ID': 'session-123',
    });
  });

  test('reads both IDs in one platform call', () async {
    await setupWith(['api.example.com']);

    await Posthog().getTracingHeaders(url);

    expect(platform.lookups, 1);
  });

  test('reads the identity on every call', () async {
    await setupWith(['api.example.com']);
    platform.distinctId = 'anonymous-1';
    await Posthog().getTracingHeaders(url);

    platform.distinctId = 'user-123';

    expect(
      (await Posthog().getTracingHeaders(url))['X-POSTHOG-DISTINCT-ID'],
      'user-123',
    );
  });

  for (final distinctId in ['user\n123', 'ユーザー', 'café', 'user\t123']) {
    test(
        'sends no header when the distinct id is ${Uri.encodeFull(distinctId)}',
        () async {
      platform.distinctId = distinctId;
      await setupWith(['api.example.com']);

      expect(await Posthog().getTracingHeaders(url), isEmpty);
    });
  }

  test('returns nothing when the identity lookup throws', () async {
    platform.throwOnLookup = true;
    await setupWith(['api.example.com']);

    expect(await Posthog().getTracingHeaders(url), isEmpty);
  });

  test('returns nothing while opted out', () async {
    await setupWith(['api.example.com']);
    platform.optedOut = true;
    expect(await Posthog().getTracingHeaders(url), isEmpty);

    platform.optedOut = false;
    expect(await Posthog().getTracingHeaders(url), hasLength(2));
  });

  test('leaves the headers to a platform that sends them itself', () async {
    platform.platformSendsHeaders = true;
    await setupWith(['api.example.com']);

    expect(await Posthog().getTracingHeaders(url), isEmpty);
    expect(platform.lookups, 0);
  });

  group('when the IDs are slow to read', () {
    late Completer<String> reply;
    Map<String, String>? headers;

    /// Runs [body] with a request waiting on [reply].
    Future<void> withPendingRead(void Function(FakeAsync async) body) async {
      await setupWith(['api.example.com']);
      fakeAsync((async) {
        headers = null;
        reply = platform.pendingDistinctId = Completer<String>();
        Posthog().getTracingHeaders(url).then((result) => headers = result);
        async.elapse(const Duration(milliseconds: 99));
        expect(headers, isNull);
        body(async);
      });
    }

    test('returns both headers for a reply after 99 ms', () async {
      await withPendingRead((async) {
        reply.complete('user-123');
        async.flushMicrotasks();

        expect(headers, hasLength(2));
      });
    });

    test('returns nothing at 100 ms and ignores a later reply', () async {
      await withPendingRead((async) {
        async.elapse(const Duration(milliseconds: 1));
        expect(headers, isEmpty);

        reply.complete('user-123');
        async.flushMicrotasks();
        expect(headers, isEmpty);
      });
    });

    test('a later error is not left unhandled', () async {
      final errors = <Object>[];
      await runZonedGuarded(
        () => withPendingRead((async) {
          async.elapse(const Duration(milliseconds: 1));
          expect(headers, isEmpty);

          reply.completeError(StateError('late failure'));
          async.flushMicrotasks();
        }),
        (error, _) => errors.add(error),
      );

      expect(errors, isEmpty);
    });
  });

  test('returns nothing after close', () async {
    await setupWith(['api.example.com']);
    await Posthog().close();

    expect(await Posthog().getTracingHeaders(url), isEmpty);
  });
}
