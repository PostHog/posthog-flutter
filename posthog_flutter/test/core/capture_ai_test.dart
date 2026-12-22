import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/core/file_storage.dart';
import 'package:posthog_flutter/src/core/posthog_core_stateless.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_desktop_client.dart';

import '../posthog_api_fake.dart';
import 'test_client.dart';

/// Captures an AI event the way the desktop platform does, without
/// beforeSend callbacks.
String? captureAi(
  DesktopPostHog client,
  String event, {
  Map<String, Object?>? properties,
}) {
  final prepared = client.prepareEvent(event, properties: properties);
  return prepared == null
      ? null
      : now(client.captureAiPrepared(event, prepared));
}

/// The queued AI events, oldest first.
List<Map<String, Object?>> aiQueue(FileStorage storage) => [
      for (final queued in now(storage.aiQueue.peek(storage.aiQueue.length)))
        queued.event,
    ];

/// A string property that makes an event about [bytes] bytes long.
String filler(int bytes) => 'x' * bytes;

void main() {
  group('captureAi', () {
    late LocalPostHogServer server;

    setUp(() async {
      server = await LocalPostHogServer.start();
    });

    test('sends to the AI endpoint only, and returns the event uuid', () async {
      final client = testClient(server);

      final uuid = captureAi(client, r'$ai_generation',
          properties: {r'$ai_model': 'gpt-5'});
      client.capture(r'$ai_generation');
      await client.flush();

      final request = server.aiRequests.single;
      final event = request.events.single;
      expect(event['uuid'], uuid);
      expect(event['event'], r'$ai_generation');
      expect((event['properties']! as Map)[r'$ai_model'], 'gpt-5');
      expect(event['session_id'], isA<String>());
      expect(request.body['created_at'], isA<String>());
      expect(request.headers['authorization'], 'Bearer k');
      expect(
          request.headers['posthog-sdk-info'], startsWith('posthog-flutter/'));
      expect(request.headers['posthog-attempt'], '1');
      expect(request.headers['content-encoding'], 'gzip');
      expect(server.batchRequests.single.eventNames, [r'$ai_generation'],
          reason: 'capture never sends to the AI endpoint');
    });

    test('compresses with captureAiCompression, apart from compression',
        () async {
      final client = testClient(server,
          config: testConfig()..captureAiCompression = PostHogCompression.none);

      captureAi(client, r'$ai_generation');
      client.capture('event');
      await client.flush();

      expect(server.aiRequests.single.headers,
          isNot(contains('content-encoding')));
      expect(server.batchRequests.single.headers['content-encoding'], 'gzip');
    });

    test('returns null and queues nothing while opted out', () {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(optOut: true), storage: storage);

      expect(captureAi(client, r'$ai_generation'), isNull);
      expect(aiQueue(storage), isEmpty);
    });

    test('drops a serialized event over the limit, logging name and size only',
        () {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(debug: true)..captureAiMaxEventBytes = 10000,
          storage: storage);

      late String? fits;
      final lines = printedLines(() {
        fits =
            captureAi(client, r'$ai_span', properties: {'input': filler(1000)});
      });
      expect(fits, isNotNull);
      final size = utf8.encode(jsonEncode(aiQueue(storage).single)).length;

      final secret = 'secret-${filler(80000)}';
      String? oversized = 'not called';
      final dropLines = printedLines(() {
        oversized =
            captureAi(client, r'$ai_generation', properties: {'input': secret});
      });

      expect(oversized, isNull);
      expect(aiQueue(storage), hasLength(1));
      expect(size, lessThan(10000 + 64 * 1024));
      expect(lines, isNot(contains(contains('Dropping'))));
      final drop = dropLines.singleWhere((line) => line.contains('Dropping'));
      expect(drop, contains(r'$ai_generation'));
      expect(drop, contains('over the 75536 byte limit'));
      expect(dropLines.join(), isNot(contains('secret')));
    });

    test(
        'drops an event still over the limit without its content, without '
        'saying its content is removed', () {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(debug: true)..captureAiMaxEventBytes = 1000,
          storage: storage);

      String? uuid = 'not called';
      final lines = printedLines(() {
        uuid = captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': 'prompt', 'other': filler(70000)});
      });

      expect(uuid, isNull);
      expect(aiQueue(storage), isEmpty);
      expect(lines, contains(contains('Dropping AI event')));
      expect(lines, isNot(contains(contains('Removing the content'))));
    });

    test('caps captureAiMaxEventBytes at 48 MB, with a warning', () {
      final storage = tempStorage();
      late DesktopPostHog client;
      final lines = printedLines(() {
        client = testClient(server,
            config: testConfig(debug: true)
              ..captureAiMaxEventBytes = 100 * 1024 * 1024,
            storage: storage);
      });

      expect(
          lines.where((line) => line.contains('byte ceiling')), hasLength(1));

      expect(
        captureAi(client, r'$ai_generation',
            properties: {'input': filler(48100000)}),
        isNull,
      );
      expect(
        captureAi(client, r'$ai_generation',
            properties: {'input': filler(47000000)}),
        isNotNull,
      );
    });

    test('an oversized AI event does not displace a queued one', () {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig()
            ..captureAiMaxQueueSize = 1
            ..captureAiMaxEventBytes = 1000,
          storage: storage);

      captureAi(client, r'$ai_span', properties: {'i': 0});
      captureAi(client, r'$ai_span', properties: {'input': filler(70000)});

      expect([
        for (final event in aiQueue(storage)) (event['properties']! as Map)['i']
      ], [
        0
      ]);
    });

    test('keeps captureAiMaxQueueSize AI events, apart from maxQueueSize', () {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(maxQueueSize: 1)..captureAiMaxQueueSize = 3,
          storage: storage);

      for (var i = 0; i < 5; i++) {
        captureAi(client, r'$ai_span', properties: {'i': i});
      }
      client.capture('a');
      client.capture('b');

      expect([
        for (final event in aiQueue(storage)) (event['properties']! as Map)['i']
      ], [
        2,
        3,
        4
      ]);
      expect(queuedEvents(storage), ['b']);
    });

    test('keeps at most 50 MiB of AI events, always the newest', () {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);

      for (var i = 0; i < 7; i++) {
        captureAi(client, r'$ai_span',
            properties: {'i': i, 'input': filler(8 * 1024 * 1024)});
      }

      expect([
        for (final event in aiQueue(storage)) (event['properties']! as Map)['i']
      ], [
        1,
        2,
        3,
        4,
        5,
        6
      ]);
      expect(storage.aiQueue.byteCount, lessThanOrEqualTo(50 * 1024 * 1024));
    });

    test('flushes once 5 MiB of AI events are queued, below flushAt', () async {
      final client = testClient(server);

      captureAi(client, r'$ai_span', properties: {'input': filler(3 << 20)});
      expect(server.aiRequests, isEmpty);
      captureAi(client, r'$ai_span', properties: {'input': filler(3 << 20)});

      await server.waitForAiEvent(r'$ai_span');
    });

    test('AI events of a previous run are sent by the next client', () async {
      final dir = tempDirectory();
      final first = testClient(server, storage: FileStorage(dir.path));
      final uuid = captureAi(first, r'$ai_trace');
      first.close();
      final next = testClient(server, storage: FileStorage(dir.path));

      await next.flush();

      expect(server.aiEvents.single['uuid'], uuid);
      expect(Directory('${dir.path}/posthog_ai_queue').listSync(), isEmpty);
    });

    test('a 400 drops the AI batch without a retry', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      server.respond = (request) => request.isAi
          ? const PostHogResponse(HttpStatus.badRequest)
          : const PostHogResponse(HttpStatus.ok);

      captureAi(client, r'$ai_generation');
      client.capture('event');
      await expectLater(client.flush(), throwsA(isA<PostHogFetchHttpError>()));

      expect(server.aiRequests, hasLength(1));
      expect(aiQueue(storage), isEmpty);
      expect(server.eventNames, ['event'],
          reason: 'an AI failure does not hold back the other events');
    });

    test('a per-event retry keeps only that AI event queued', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      server.respond = (request) => request.isAi
          ? PostHogResponse.results(
              request, (name) => name == r'$ai_span' ? 'retry' : null)
          : const PostHogResponse(HttpStatus.ok);

      captureAi(client, r'$ai_generation');
      captureAi(client, r'$ai_span');
      await client.flush();

      expect([for (final event in aiQueue(storage)) event['event']],
          [r'$ai_span']);
    });

    test(
        'a transient failure keeps the AI batch queued, retried under its own '
        'request identity', () {
      final api = InProcessPostHogApi()
        ..respond = (request) => request.isAi
            ? const PostHogResponse(HttpStatus.serviceUnavailable)
            : const PostHogResponse(HttpStatus.ok);
      final storage = tempStorage();
      fakeAsync((async) {
        final client = testClient(api, storage: storage);

        captureAi(client, r'$ai_generation');
        client.flush().catchError((Object _) {});
        async.elapse(const Duration(seconds: 1));
        client.capture('event');
        client.flush().catchError((Object _) {});
        async.elapse(const Duration(seconds: 9));

        expect(aiQueue(storage), hasLength(1));
        final attempts = [
          for (final request in api.aiRequests)
            request.headers['posthog-attempt'],
        ];
        expect(attempts, ['1', '2', '3', '4']);
        expect(
            {for (final r in api.aiRequests) r.headers['posthog-request-id']},
            hasLength(1));
        expect(api.batchRequests.single.headers['posthog-attempt'], '1');
      });
    });

    test('the AI and analytics endpoints back off independently', () {
      var batchStatus = HttpStatus.serviceUnavailable;
      final api = InProcessPostHogApi()
        ..respond = (request) => PostHogResponse(
            request.isAi ? HttpStatus.serviceUnavailable : batchStatus);
      final storage = tempStorage();
      fakeAsync((async) {
        final client = testClient(api, storage: storage);

        // AI fails at 0, 1 and 3 s: its next retry is 4 s later, at 7 s.
        captureAi(client, r'$ai_generation');
        client.flush().catchError((Object _) {});
        async.elapse(const Duration(milliseconds: 3500));
        expect(api.aiRequests, hasLength(3));

        // Analytics starts its own backoff at 1 s, not at AI's 8 s.
        client.capture('event');
        client.flush().catchError((Object _) {});
        async.flushMicrotasks();
        expect(api.batchRequests, hasLength(1));
        batchStatus = HttpStatus.ok;
        async.elapse(const Duration(milliseconds: 900));
        expect(api.batchRequests, hasLength(1));
        async.elapse(const Duration(milliseconds: 200));
        expect(api.batchRequests, hasLength(2));
        expect(storage.queue.length, 0);

        // The delivered analytics batch leaves AI's backoff where it was.
        async.elapse(const Duration(milliseconds: 2300)); // 6.9 s
        expect(api.aiRequests, hasLength(3));
        async.elapse(const Duration(milliseconds: 200)); // 7.1 s
        expect(api.aiRequests, hasLength(4));
        expect(aiQueue(storage), hasLength(1));
      });
    });
  });

  group('the learned AI event cap', () {
    late LocalPostHogServer server;

    setUp(() async {
      server = await LocalPostHogServer.start();
    });

    /// Makes [client] learn [header] as the cap, with a small event.
    Future<void> learn(DesktopPostHog client, String header) async {
      server.respond = (request) => PostHogResponse.results(
          request, (_) => 'ok',
          headers: {'PostHog-Max-Event-Bytes': header});
      captureAi(client, r'$ai_span');
      await client.flush();
      server.respond = (_) => const PostHogResponse(HttpStatus.ok);
    }

    Map<String, Object?> properties(Map<String, Object?> event) =>
        Map<String, Object?>.from(event['properties']! as Map);

    bool hasContent(Map<String, Object?> event) =>
        properties(event).containsKey(r'$ai_input');

    /// Captures an event with [bytes] of content, and returns what the queue
    /// holds of it: null when the SDK dropped it.
    Map<String, Object?>? captureLarge(
      DesktopPostHog client,
      FileStorage storage,
      int bytes,
    ) {
      final uuid = captureAi(client, r'$ai_generation', properties: {
        r'$ai_input': filler(bytes),
      });
      if (uuid == null) return null;
      return aiQueue(storage).singleWhere((event) => event['uuid'] == uuid);
    }

    test('a header raises the limit', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      await learn(client, '13000000');

      expect(hasContent(captureLarge(client, storage, 12500000)!), isTrue);
    });

    test('a header lowers the limit, and the event loses its content',
        () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      await learn(client, '1000000');

      final event = captureLarge(client, storage, 1200000)!;

      expect(hasContent(event), isFalse);
      expect(
          properties(event)[r'$ai_content_removal_reason'], 'event_too_large');
      expect(properties(event)[r'$ai_event_bytes_before_removal'],
          greaterThan(1200000));
    });

    for (final status in [400, 402, 503]) {
      test('a header on a $status updates the cap', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        server.respond = (_) => PostHogResponse(status,
            headers: {'PostHog-Max-Event-Bytes': '1000000'});
        captureAi(client, r'$ai_span');
        await expectLater(
            client.flush(), throwsA(isA<PostHogFetchHttpError>()));

        final event = captureLarge(client, storage, 1200000)!;

        expect(hasContent(event), isFalse);
      });
    }

    for (final malformed in [
      '',
      '12MB',
      '-1',
      '0',
      '999999',
      '48000001',
      '1e7'
    ]) {
      test('the header "$malformed" is ignored', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        await learn(client, '13000000');
        await learn(client, malformed);

        expect(hasContent(captureLarge(client, storage, 12500000)!), isTrue);
        storage.aiQueue.removeOldest(storage.aiQueue.length);
        expect(hasContent(captureLarge(client, storage, 14000000)!), isFalse);
      });
    }

    test('a response without the header keeps the cap', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      await learn(client, '13000000');
      captureAi(client, r'$ai_span');
      await client.flush();

      expect(hasContent(captureLarge(client, storage, 12500000)!), isTrue);
    });

    test('the option wins over a larger cap', () async {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig()..captureAiMaxEventBytes = 1000000,
          storage: storage);
      await learn(client, '1300000');

      expect(hasContent(captureLarge(client, storage, 1200000)!), isFalse);
    });

    test(
        'an option above the cap is used until the cap is learned, with one '
        'warning', () async {
      final lines = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
      addTearDown(() => debugPrint = previous);
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(debug: true)..captureAiMaxEventBytes = 30000000,
          storage: storage);

      expect(hasContent(captureLarge(client, storage, 20000000)!), isTrue);
      storage.aiQueue.removeOldest(1);
      await learn(client, '12000000');
      await learn(client, '12000000');
      await learn(client, '11000000');

      final warnings =
          lines.where((line) => line.contains('captureAiMaxEventBytes is'));
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('30000000'));
      expect(warnings.single, contains('12000000'));
    });

    test('a queued event is sized against a cap learned meanwhile', () async {
      final storage = tempStorage();
      final client = testClient(server,
          config: testConfig(maxBatchSize: 1), storage: storage);
      server.respond = (request) => PostHogResponse.results(
          request, (_) => 'ok',
          headers: {'PostHog-Max-Event-Bytes': '1000000'});
      captureAi(client, r'$ai_span');
      final queued = captureLarge(client, storage, 1200000)!;
      expect(hasContent(queued), isTrue);

      await client.flush();

      final sent = server.aiEvents.last;
      expect(sent['uuid'], queued['uuid']);
      expect(hasContent(sent), isFalse);
      expect(aiQueue(storage), isEmpty);
    });

    group('an event refused for its size', () {
      PostHogResponse tooBig(PostHogRequest request,
              {int limit = 1000000, Set<String> only = const {}}) =>
          PostHogResponse.json({
            'results': {
              for (final event in request.events)
                '${event['uuid']}':
                    only.isEmpty || only.contains(event['event'])
                        ? {
                            'result': 'drop',
                            'details': 'ai_event_too_big',
                            'limit': limit,
                            'size': 1200000,
                          }
                        : {'result': 'ok'},
            },
          });

      test('is sent again once without its content, and counts as delivered',
          () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        final errors = <Object?>[];
        final flushed = <Object?>[];
        // ignore: invalid_use_of_protected_member
        client.events.on('error', errors.add);
        // ignore: invalid_use_of_protected_member
        client.events.on('flush', flushed.add);
        server.respond = (request) => server.aiRequests.length == 1
            ? tooBig(request)
            : const PostHogResponse(HttpStatus.ok);
        final uuid = captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': filler(1000), r'$ai_tools': 'tools'});

        await client.flush();

        expect(server.aiRequests, hasLength(2));
        final first = server.aiEvents.first;
        final second = server.aiEvents.last;
        expect(second['uuid'], uuid);
        expect(first['uuid'], uuid);
        expect(hasContent(first), isTrue);
        expect(properties(second), isNot(contains(r'$ai_tools')));
        expect(properties(second)[r'$ai_content_removal_reason'],
            'event_too_large');
        expect(properties(second)[r'$ai_event_bytes_before_removal'],
            utf8.encode(jsonEncode(first['properties'])).length);
        expect(errors, isEmpty);
        expect([for (final batch in flushed) (batch! as List).length], [1]);
        expect(aiQueue(storage), isEmpty);
        expect(hasContent(captureLarge(client, storage, 1200000)!), isFalse,
            reason: 'the limit of the entry is learned');
      });

      test('refused again is dropped, after exactly two sends', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        server.respond = (request) => tooBig(request);
        captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': filler(1000)});

        await client.flush();

        expect(server.aiRequests, hasLength(2));
        expect(aiQueue(storage), isEmpty);
      });

      test('without content is dropped, not sent again', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        server.respond = (request) => tooBig(request);
        captureAi(client, r'$ai_generation', properties: {'other': 1});

        await client.flush();

        expect(server.aiRequests, hasLength(1));
        expect(aiQueue(storage), isEmpty);
      });

      test(
          'still over the limit without its content is not sent again, and '
          'is reported as refused', () async {
        final lines = <String>[];
        final previous = debugPrint;
        debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
        addTearDown(() => debugPrint = previous);
        final storage = tempStorage();
        final client = testClient(server,
            config: testConfig(debug: true), storage: storage);
        server.respond = (request) => tooBig(request);
        captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': 'prompt', 'other': filler(1100000)});

        await client.flush();

        expect(server.aiRequests, hasLength(1));
        expect(aiQueue(storage), isEmpty);
        expect(
            lines.where((line) =>
                line.contains('dropped 1 of 1 events for good') &&
                line.contains('ai_event_too_big: 1')),
            hasLength(1));
        expect(lines, isNot(contains(contains('Removing the content'))));
      });

      test(
          'a 413 for one AI event still over the limit without its content '
          'is reported as a 413', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        final errors = <Object?>[];
        // ignore: invalid_use_of_protected_member
        client.events.on('error', errors.add);
        server.respond = (_) => const PostHogResponse(
              HttpStatus.requestEntityTooLarge,
              headers: {'PostHog-Max-Event-Bytes': '1000000'},
            );
        captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': 'prompt', 'other': filler(1100000)});

        await expectLater(
          client.flush(),
          throwsA(isA<PostHogFetchHttpError>().having(
              (e) => e.status, 'status', HttpStatus.requestEntityTooLarge)),
        );
        expect(server.aiRequests, hasLength(1));
        expect(errors, hasLength(1));
        expect(aiQueue(storage), isEmpty);
      });

      test('a 413 for one AI event is sent again without its content',
          () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        final errors = <Object?>[];
        // ignore: invalid_use_of_protected_member
        client.events.on('error', errors.add);
        server.respond = (request) => server.aiRequests.length == 1
            ? const PostHogResponse(HttpStatus.requestEntityTooLarge)
            : const PostHogResponse(HttpStatus.ok);
        captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': filler(1000)});

        await client.flush();

        expect(server.aiRequests, hasLength(2));
        expect(hasContent(server.aiEvents.last), isFalse);
        expect(errors, isEmpty);
        expect(aiQueue(storage), isEmpty);
      });

      test('a 413 for several events is handled as before', () async {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        server.respond =
            (_) => const PostHogResponse(HttpStatus.requestEntityTooLarge);
        for (var i = 0; i < 2; i++) {
          captureAi(client, r'$ai_generation',
              properties: {r'$ai_input': filler(1000)});
        }

        await client.flush();

        expect(server.aiRequests, hasLength(1));
        expect([for (final event in aiQueue(storage)) hasContent(event)],
            [true, true]);
      });

      test('goes out with the events the server asked to retry', () {
        final api = InProcessPostHogApi();
        api.respond = (request) => request.isAi && api.aiRequests.length == 1
            ? PostHogResponse.json({
                'results': {
                  for (final event in request.events)
                    '${event['uuid']}': event['event'] == 'retried'
                        ? {'result': 'retry'}
                        : {
                            'result': 'drop',
                            'details': 'ai_event_too_big',
                            'limit': 1000000,
                          },
                },
              })
            : const PostHogResponse(HttpStatus.ok);
        final storage = tempStorage();
        fakeAsync((async) {
          final client = testClient(api, storage: storage);
          captureAi(client, 'retried');
          captureAi(client, r'$ai_generation',
              properties: {r'$ai_input': filler(1000)});
          client.flush().catchError((Object _) {});
          async.elapse(const Duration(milliseconds: 900));
          expect(api.aiRequests, hasLength(1));
          async.elapse(const Duration(milliseconds: 200));

          expect(api.aiRequests, hasLength(2));
          final second = api.aiRequests.last;
          expect(second.headers['posthog-attempt'], '2');
          expect(second.eventNames, ['retried', r'$ai_generation']);
          expect(hasContent(second.events.last), isFalse);
          expect(aiQueue(storage), isEmpty);
        });
      });
    });

    test(
        'a retry keeps its request identity when another event of its batch '
        'is still too large without its content', () {
      final api = InProcessPostHogApi();
      api.respond = (request) => request.isAi && api.aiRequests.length == 1
          ? PostHogResponse.json({
              'results': {
                for (final event in request.events)
                  '${event['uuid']}': event['event'] == 'retried'
                      ? {'result': 'retry'}
                      : {
                          'result': 'drop',
                          'details': 'ai_event_too_big',
                          'limit': 1000000,
                        },
              },
            })
          : const PostHogResponse(HttpStatus.ok);
      final storage = tempStorage();
      fakeAsync((async) {
        final client = testClient(api, storage: storage);
        captureAi(client, 'retried');
        captureAi(client, r'$ai_generation',
            properties: {r'$ai_input': 'prompt', 'other': filler(1100000)});
        client.flush().catchError((Object _) {});
        async.elapse(const Duration(milliseconds: 1100));

        expect(api.aiRequests, hasLength(2));
        final first = api.aiRequests.first;
        final second = api.aiRequests.last;
        expect(second.eventNames, ['retried']);
        expect(second.headers['posthog-attempt'], '2');
        expect(second.headers['posthog-request-id'],
            first.headers['posthog-request-id']);
        expect(second.body['created_at'], first.body['created_at']);
      });
    });

    test('the cap is kept for the next run of the same project only', () async {
      final dir = tempDirectory();
      final first = testClient(server, storage: FileStorage(dir.path));
      await learn(first, '1000000');
      first.close();

      final sameStorage = FileStorage(dir.path);
      final sameProject = testClient(server, storage: sameStorage);
      expect(hasContent(captureLarge(sameProject, sameStorage, 1200000)!),
          isFalse);
      sameProject.close();

      final otherStorage = FileStorage(dir.path);
      final otherProject = testClient(server,
          config: testConfig(token: 'other'), storage: otherStorage);
      expect(hasContent(captureLarge(otherProject, otherStorage, 1200000)!),
          isTrue);
    });

    test('a stored cap of an unexpected shape is ignored', () async {
      for (final stored in [
        '{"k": "1000000"}',
        '{"k": 1000000.5}',
        '{"k": 999999}',
        '{"k": 99999999999}',
        '"1000000"',
        '[1000000]',
      ]) {
        final dir = tempDirectory();
        File('${dir.path}/posthog_data.json')
            .writeAsStringSync('{"capture_ai_event_caps": $stored}');
        final storage = FileStorage(dir.path);
        final client = testClient(server, storage: storage);

        expect(hasContent(captureLarge(client, storage, 1200000)!), isTrue,
            reason: stored);
        client.close();
      }
    });

    test('a stored cap is read back from the file', () async {
      final dir = tempDirectory();
      File('${dir.path}/posthog_data.json').writeAsStringSync(
          '{"capture_ai_event_caps": {"k": 1000000, "other": 1}}');
      final storage = FileStorage(dir.path);
      final client = testClient(server, storage: storage);

      expect(hasContent(captureLarge(client, storage, 1200000)!), isFalse);
    });

    test('reset keeps the cap, which belongs to the project', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      await learn(client, '1000000');

      client.reset();

      expect(hasContent(captureLarge(client, storage, 1200000)!), isFalse);
    });

    test('a retried event that no longer fits does not stop the queue', () {
      final api = InProcessPostHogApi();
      api.respond = (request) => api.aiRequests.length == 1
          ? PostHogResponse.json({
              'results': {
                for (final event in request.events)
                  '${event['uuid']}': {'result': 'retry'},
              },
            }, headers: {
              'PostHog-Max-Event-Bytes': '1000000'
            })
          : const PostHogResponse(HttpStatus.ok);
      final storage = tempStorage();
      fakeAsync((async) {
        final client = testClient(api,
            config: testConfig(maxBatchSize: 1), storage: storage);
        captureAi(client, 'retried', properties: {'blob': filler(1100000)});
        captureAi(client, 'next');
        client.flush().catchError((Object _) {});
        async.elapse(const Duration(milliseconds: 1100));

        expect(api.aiRequests, hasLength(2));
        expect(api.aiRequests.last.eventNames, ['next']);
        expect(aiQueue(storage), isEmpty);
      });
    });
  });
}
