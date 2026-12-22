import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/core/file_storage.dart';
import 'package:posthog_flutter/src/core/logger.dart';
import 'package:posthog_flutter/src/core/persistence.dart';
import 'package:posthog_flutter/src/core/posthog_core.dart';
import 'package:posthog_flutter/src/core/queue_worker.dart';
import 'package:posthog_flutter/src/posthog_desktop_client.dart';

import '../posthog_api_fake.dart';

import 'test_client.dart';

void main() {
  late Directory dir;
  late QueueWorker worker;

  setUp(() {
    dir = tempDirectory();
    worker = QueueWorker.isolate();
  });

  String pathOf(String name) => '${dir.path}${Platform.pathSeparator}$name';

  group('QueueWorker.isolate', () {
    test('writes an event on a background isolate and reports its size',
        () async {
      final event = {'event': 'é', 'n': 1};

      final result = await worker.write(pathOf('a.json'), event);

      expect(worker.runsInBackground, isTrue);
      expect(result.bytes, utf8.encode(jsonEncode(event)).length);
      expect(result.tooLarge, isFalse);
      expect(result.error, isNull);
      expect(jsonDecode(File(pathOf('a.json')).readAsStringSync()), event);
    });

    test('measures an event without writing it when it has no path', () async {
      final result = await worker.write(null, {'event': 'x'});

      expect(result.bytes, '{"event":"x"}'.length);
      expect(dir.listSync(), isEmpty);
    });

    test('does not write an event over maxBytes', () async {
      final result =
          await worker.write(pathOf('a.json'), {'p': 'x' * 100}, maxBytes: 50);

      expect(result.tooLarge, isTrue);
      expect(result.bytes, greaterThan(50));
      expect(File(pathOf('a.json')).existsSync(), isFalse);
    });

    test('reports an event that cannot be encoded', () async {
      final result = await worker.write(pathOf('a.json'), {'p': double.nan});

      expect(result.bytes, isNull);
      expect(result.error, isNotNull);
      expect(File(pathOf('a.json')).existsSync(), isFalse);
    });

    test('reports a write that fails', () async {
      final blocker = File(pathOf('blocker'))..writeAsStringSync('');

      final result =
          await worker.write('${blocker.path}/a.json', {'event': 'x'});

      expect(result.error, isNotNull);
      expect(result.bytes, isNotNull);
    });

    test('runs jobs in the order they were submitted', () async {
      // Not awaited one by one: the deletes must still come after the writes.
      final jobs = <Future<Object?>>[];
      for (var i = 0; i < 20; i++) {
        jobs.add(worker.write(pathOf('$i.json'), {'i': i}));
      }
      jobs.add(worker.delete([for (var i = 0; i < 10; i++) pathOf('$i.json')]));
      jobs.add(worker.write(pathOf('0.json'), {'i': 'again'}));
      await Future.wait(jobs);

      final names = [
        for (final file in dir.listSync()) file.uri.pathSegments.last,
      ]..sort();
      expect(
          names,
          [
            '0.json',
            for (var i = 10; i < 20; i++) '$i.json',
          ]..sort());
      expect(jsonDecode(File(pathOf('0.json')).readAsStringSync()),
          {'i': 'again'});
    });

    test('reads events, and deletes the ones that cannot be decoded', () async {
      File(pathOf('good.json')).writeAsStringSync('{"event":"good"}');
      File(pathOf('bad.json')).writeAsStringSync('not json');
      File(pathOf('list.json')).writeAsStringSync('[1]');

      final results = await worker.read([
        pathOf('good.json'),
        pathOf('bad.json'),
        pathOf('list.json'),
        pathOf('missing.json'),
      ]);

      expect(results[0].event, {'event': 'good'});
      expect([for (final r in results.skip(1)) r.gone], [true, true, true]);
      expect(results[1].error, isNotNull);
      expect(results[3].error, isNull);
      expect(File(pathOf('bad.json')).existsSync(), isFalse);
      expect(File(pathOf('list.json')).existsSync(), isFalse);
    });

    test('ignores a file that is already deleted', () async {
      expect(await worker.delete([pathOf('missing.json')]), isEmpty);
    });

    test('logs when the work moves back to the calling isolate', () async {
      final lines = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
      addTearDown(() => debugPrint = previous);
      worker.logger = CoreLogger((log) => log());
      await worker.write(pathOf('before.json'), {'i': 0});

      worker.kill();
      await worker.write(pathOf('after.json'), {'i': 1});

      expect(lines, contains(contains('background isolate stopped')));
    });

    test('encodes and gzips a request body', () async {
      final body = {
        'batch': [
          {'p': 'é' * 1000},
        ],
      };
      final json = utf8.encode(jsonEncode(body));

      final gzipped = await worker.encodeBody(body, gzip: true);
      final plain = await worker.encodeBody(body, gzip: false);

      expect(gzipped.gzipped, isTrue);
      expect(plain.gzipped, isFalse);
      expect(gzipped.length, json.length);
      expect(gzip.decode(gzipped.payload), json);
      expect(plain.payload, json);
      expect(plain.length, json.length);
    });

    test(
        'runs the jobs it had not answered on the calling isolate when it '
        'stops', () async {
      await worker.write(pathOf('before.json'), {'i': 0});

      worker.kill();
      final results = await Future.wait([
        for (var i = 0; i < 5; i++) worker.write(pathOf('$i.json'), {'i': i}),
      ]);

      expect(worker.runsInBackground, isFalse);
      expect([for (final r in results) r.error], everyElement(isNull));
      for (var i = 0; i < 5; i++) {
        expect(File(pathOf('$i.json')).existsSync(), isTrue);
      }
      await worker.delete([pathOf('0.json')]);
      expect(File(pathOf('0.json')).existsSync(), isFalse);
    });
  });

  group('FileEventQueue with a background worker', () {
    FileStorage storage() {
      final storage = FileStorage(dir.path, worker: worker);
      addTearDown(storage.close);
      return storage;
    }

    List<File> queueFiles() => Directory(pathOf('posthog_queue')).existsSync()
        ? Directory(pathOf('posthog_queue'))
            .listSync()
            .whereType<File>()
            .toList()
        : [];

    test('takes the event in the queue at once and counts it once written',
        () async {
      final queue = storage().queue;

      final added = queue.add({'event': 'a'});

      expect(queue.length, 1);
      expect((await added).bytes, '{"event":"a"}'.length);
      expect(queue.byteCount, '{"event":"a"}'.length);
      expect(queueFiles(), hasLength(1));
    });

    test('a peek waits for the events being written', () async {
      final queue = storage().queue;
      for (var i = 0; i < 10; i++) {
        queue.add({'i': i});
      }

      final events = await queue.peek(100);

      expect([for (final queued in events) queued.event['i']],
          List.generate(10, (i) => i));
      expect(queueFiles(), hasLength(10));
    });

    test('a peek does not wait for events added after it', () async {
      final queue = storage().queue;
      queue.add({'i': 0});
      var peeked = false;
      var next = 1;
      void keepAdding() {
        if (!peeked) queue.add({'i': next++}).then((_) => keepAdding());
      }

      keepAdding();
      final events = await queue.peek(1);
      peeked = true;
      await queue.settled;

      expect(events.single.event['i'], 0);
    });

    test('a peek leaves an event that can still be dropped for its size',
        () async {
      final queue = storage().queue;
      queue.add({'i': 0});

      final peek = queue.peek(100);
      queue.add({'i': 'x' * 100}, maxBytes: 10);

      expect([for (final queued in await peek) queued.event['i']], [0]);
    });

    test('a peek goes on past events it cannot read', () async {
      final queue = storage().queue;
      await queue.add({'i': 0});
      await queue.add({'i': 1});
      await queue.add({'i': 2});
      final files = queueFiles()..sort((a, b) => a.path.compareTo(b.path));
      files[0].writeAsStringSync('{"i":');
      files[1].deleteSync();
      Directory(files[1].path).createSync();

      final events = await queue.peek(1);

      expect(events.single.event['i'], 2);
      expect(files[0].existsSync(), isFalse);
      expect(queue.length, 2);
    });

    test('reads events written by an earlier storage', () async {
      final first = storage();
      for (var i = 0; i < 3; i++) {
        first.queue.add({'i': i});
      }
      await first.settled;
      first.close();

      final next = FileStorage(dir.path, worker: worker);
      addTearDown(next.close);
      final events = await next.queue.peek(10);

      expect([for (final queued in events) queued.event['i']], [0, 1, 2]);
    });

    test('an event removed while it is written leaves no file', () async {
      final queue = storage().queue;
      queue.add({'event': 'a'});

      queue.removeOldest(1);
      await queue.settled;

      expect(queue.length, 0);
      expect(queue.byteCount, 0);
      expect(queueFiles(), isEmpty);
    });

    test('drops an event over maxBytes without writing it', () async {
      final queue = storage().queue;

      final result = await queue.add({'p': 'x' * 100}, maxBytes: 50);

      expect(result.tooLarge, isTrue);
      expect(queue.length, 0);
      expect(queueFiles(), isEmpty);
    });

    test('keeps an event it cannot write in memory', () async {
      // A file where the queue directory should be fails every write.
      File(pathOf('posthog_queue')).writeAsStringSync('');
      final queue = storage().queue;

      final result = await queue.add({'event': 'a'});

      expect(result.error, isNotNull);
      expect(queue.byteCount, '{"event":"a"}'.length);
      expect([for (final queued in await queue.peek(10)) queued.event['event']],
          ['a']);
    });

    test('close keeps the directory locked until the file work is done',
        () async {
      String? stored() => FileStorage(dir.path)
          .getProperty<String>(PostHogPersistedProperty.distinctId);
      final first = FileStorage(dir.path, worker: worker);
      first.queue.add({'event': 'a'});

      first.close();
      final during = storage()
        ..setProperty(PostHogPersistedProperty.distinctId, 'during');
      expect(stored(), isNull);

      await first.settled;
      during.close();
      storage().setProperty(PostHogPersistedProperty.distinctId, 'after');
      expect(stored(), 'after');
    });

    group('while the worker is behind', () {
      const inFlight = FileEventQueue.maxWritesInFlight;
      const burst = inFlight + 12;
      late GatedWorker gated;
      late FileStorage gatedStorage;

      setUp(() {
        gated = GatedWorker()..writeGate = Completer();
        gatedStorage = FileStorage(dir.path, worker: gated);
        addTearDown(gatedStorage.close);
        addTearDown(() async {
          if (!gated.writeGate!.isCompleted) gated.writeGate!.complete();
          await gatedStorage.settled;
        });
        for (var i = 0; i < burst; i++) {
          gatedStorage.queue.add({'i': i});
        }
      });

      test('gives it a bounded number of writes', () {
        expect(gated.writes, inFlight);
        expect(gatedStorage.queue.length, burst);
      });

      test('never writes an evicted event that was not sent', () async {
        gatedStorage.queue.removeOldest(inFlight + 7);
        gated.writeGate!.complete();
        await gatedStorage.settled;

        expect(gated.writes, inFlight + 5);
        expect(queueFiles(), hasLength(5));
        expect(gatedStorage.queue.length, 5);
      });

      test('removes the oldest unsent events over an estimated size', () async {
        final queue = gatedStorage.queue;
        queue.removeOldestUnsentOver(0);
        for (var i = 0; i < 3; i++) {
          queue.add({'p': 'x' * 100});
        }

        expect(queue.removeOldestUnsentOver(100, maxBytes: 250), 1);
        expect(queue.removeOldestUnsentOver(100, maxBytes: 1), 1);
        expect(queue.removeOldestUnsentOver(100, maxBytes: 1), 0);
      });

      test('keeps the estimated size of unsent events as they leave', () async {
        final queue = gatedStorage.queue;
        void addTwo() {
          for (var i = 0; i < 2; i++) {
            queue.add({'p': 'x' * 100});
          }
        }

        // Evicted ones leave the total.
        addTwo();
        queue.removeOldestUnsentOver(2);
        expect(queue.removeOldestUnsentOver(100, maxBytes: 250), 0);

        // So do the ones sent to the worker.
        gated.writeGate!.complete();
        await gatedStorage.settled;
        gated.writeGate = Completer<void>();
        for (var i = 0; i < inFlight; i++) {
          queue.add({'i': i});
        }
        addTwo();
        expect(queue.removeOldestUnsentOver(100, maxBytes: 250), 0);
        gated.writeGate!.complete();
      });

      test('counts the containers of unsent events in their estimated size',
          () async {
        final queue = gatedStorage.queue;
        queue.removeOldestUnsentOver(0);
        for (var i = 0; i < 2; i++) {
          queue.add({'p': List.filled(100, '')});
        }

        expect(queue.removeOldestUnsentOver(100, maxBytes: 500), 1);
      });

      test('removes the oldest unsent events over a count', () async {
        expect(gatedStorage.queue.removeOldestUnsentOver(3), 9);
        gated.writeGate!.complete();

        final events = await gatedStorage.queue.peek(burst);

        expect([
          for (final queued in events) queued.event['i']
        ], [
          ...List.generate(inFlight, (i) => i),
          burst - 3,
          burst - 2,
          burst - 1
        ]);
      });

      test('writes the unsent events after close', () async {
        gatedStorage.close();
        gated.writeGate!.complete();
        await gatedStorage.settled;

        expect(queueFiles(), hasLength(burst));
      });
    });

    test('removes events over maxBytes past an event that is being shrunk',
        () async {
      final queue = storage().aiQueue;
      final shrinkGate = Completer<Map<String, Object?>?>();
      final shrinking = queue.add(
        {
          'event': r'$ai_generation',
          'properties': {r'$ai_input': 'x' * 2000},
        },
        maxBytes: 1000,
        shrink: (_) => shrinkGate.future,
      );
      await queue.add({
        'event': r'$ai_span',
        'properties': {'p': 'a' * 600},
      });
      await queue.add({
        'event': r'$ai_span',
        'properties': {'p': 'b' * 600},
      });

      queue.removeOldestOver(1000);
      shrinkGate.complete(null);
      await shrinking;
      await queue.settled;

      expect(queue.byteCount, lessThanOrEqualTo(1000));
      expect(queue.length, 1);
    });

    test('an event removed while it is measured for a shrink stays counted out',
        () async {
      final gated = GatedWorker()..writeGate = Completer();
      final gatedStorage = FileStorage(dir.path, worker: gated);
      addTearDown(gatedStorage.close);
      final queue = gatedStorage.aiQueue;
      final added = queue.add({'p': 'x' * 100},
          maxBytes: 50, shrink: (_) => SynchronousFuture({'p': ''}));

      queue.removeOldest(1);
      gated.writeGate!.complete();
      await added;
      await queue.settled;

      expect(queue.length, 0);
      expect(queue.measuredLength, 0);
    });

    test('an event whose shrink fails leaves the queue', () async {
      final queue = storage().aiQueue;

      await expectLater(
        queue.add({'p': 'x' * 100},
            maxBytes: 50, shrink: (_) => Future.error(StateError('shrink'))),
        throwsStateError,
      );
      queue.add({'event': 'next'});

      expect(queue.length, 1);
      expect([for (final queued in await queue.peek(10)) queued.event['event']],
          ['next']);
    });

    test('removes the file of an event whose rewrite failed', () async {
      final failing = _FailingWrites();
      final failingStorage = FileStorage(dir.path, worker: failing);
      addTearDown(failingStorage.close);
      final queue = failingStorage.aiQueue;
      await queue.add({'event': 'a'});
      final id = (await queue.peek(1)).single.id;

      failing.failing = true;
      await queue.replace(id, {'event': 'b'});
      failing.failing = false;
      expect([for (final queued in await queue.peek(1)) queued.event['event']],
          ['b']);
      queue.remove([id]);
      await queue.settled;

      expect(Directory(pathOf('posthog_ai_queue')).listSync().whereType<File>(),
          isEmpty);
    });

    test('removes the file of an unwritten event evicted during replace',
        () async {
      final worker = _FailOnceThenGateWrite();
      final gatedStorage = FileStorage(dir.path, worker: worker);
      addTearDown(gatedStorage.close);
      final queue = gatedStorage.aiQueue;

      await queue.add({'event': 'a'});
      final id = (await queue.peek(1)).single.id;

      worker.writeGate = Completer<void>();
      final replaced = queue.replace(id, {'event': 'b'}, maxBytes: 1000);
      await worker.writeReached.future;
      queue.remove([id]);
      worker.writeGate!.complete();

      expect(await replaced, isFalse);
      await queue.settled;
      expect(Directory(pathOf('posthog_ai_queue')).listSync().whereType<File>(),
          isEmpty);
    });

    test('settled waits for one queue while the other is idle', () async {
      final both = storage();
      both.aiQueue;
      both.queue.add({'event': 'a'});

      await both.settled;

      expect(queueFiles(), hasLength(1));
    });

    test('settled waits for the deletions', () async {
      final queue = storage().queue;
      for (var i = 0; i < 5; i++) {
        queue.add({'i': i});
      }
      await queue.settled;

      queue.remove([for (final queued in await queue.peek(5)) queued.id]);
      await queue.settled;

      expect(queueFiles(), isEmpty);
    });
  });

  group('PostHogCore with a background worker', () {
    test('a closed client leaves the logger of a newer client on the worker',
        () async {
      final server = await LocalPostHogServer.start();
      final older = testClient(server,
          storage: FileStorage(pathOf('older'), worker: worker));
      final newer = testClient(server,
          storage: FileStorage(pathOf('newer'), worker: worker));

      older.close();
      expect(worker.logger, isNotNull);

      newer.close();
      expect(worker.logger, isNull);
    });

    test('sends and deletes the events it queued', () async {
      final server = await LocalPostHogServer.start();
      final storage = FileStorage(dir.path, worker: worker);
      final client = testClient(server, storage: storage);

      client.capture('a');
      client.capture('b');
      await client.flush();
      await client.settled;

      expect(server.batchRequests.single.eventNames, ['a', 'b']);
      expect(storage.queue.length, 0);
      expect(Directory(pathOf('posthog_queue')).listSync().whereType<File>(),
          isEmpty);
    });

    test('an event a flush ran into while it was written is still sent',
        () async {
      final server = await LocalPostHogServer.start();
      final gated = GatedWorker()..deleteGate = Completer();
      final client = testClient(server,
          config: testConfig(flushAt: 1, flushInterval: Duration.zero),
          storage: FileStorage(dir.path, worker: gated));

      client.capture('a');
      await server.waitForEvent('a');
      while (gated.deletes == 0) {
        await pumpEventQueue();
      }
      gated.writeGate = Completer();
      client.capture('b');
      gated.deleteGate!.complete();
      await pumpEventQueue();
      gated.writeGate!.complete();

      await server.waitForEvent('b');
    });

    test('AI captures outpacing the worker keep the newest events', () async {
      final server = await LocalPostHogServer.start();
      final gated = GatedWorker()..writeGate = Completer();
      final storage = FileStorage(dir.path, worker: gated);
      final client = testClient(server,
          config: testConfig()..captureAiMaxQueueSize = 2, storage: storage);

      const burst = FileEventQueue.maxWritesInFlight + 20;
      for (var i = 0; i < burst; i++) {
        client.captureAiPrepared(r'$ai_span',
            client.prepareEvent(r'$ai_span', properties: {'i': i})!);
      }
      expect(gated.writes, FileEventQueue.maxWritesInFlight);
      gated.writeGate!.complete();
      await storage.settled;

      final events = await storage.aiQueue.peek(burst);
      expect([
        for (final queued in events) (queued.event['properties']! as Map)['i']
      ], [
        burst - 2,
        burst - 1
      ]);
    });

    test('an AI event that loses its content keeps its place in the queue',
        () async {
      final server = await LocalPostHogServer.start();
      final gated = GatedWorker()..writeGate = Completer();
      final storage = FileStorage(dir.path, worker: gated);
      final client = testClient(server,
          config: testConfig()
            ..captureAiMaxQueueSize = 2
            ..captureAiMaxEventBytes = 1000,
          storage: storage);

      for (final properties in [
        {'i': 0, r'$ai_input': 'x' * 70000},
        {'i': 1},
        {'i': 2},
      ]) {
        client.captureAiPrepared(r'$ai_generation',
            client.prepareEvent(r'$ai_generation', properties: properties)!);
      }
      gated.writeGate!.complete();
      await storage.settled;

      final events = await storage.aiQueue.peek(3);
      expect([
        for (final queued in events) (queued.event['properties']! as Map)['i']
      ], [
        1,
        2
      ]);
    });

    test('keeps captureAiMaxQueueSize AI events while one is shrunk', () async {
      final server = await LocalPostHogServer.start();
      final storage = FileStorage(dir.path, worker: worker);
      final client = testClient(server,
          config: testConfig()
            ..captureAiMaxQueueSize = 2
            ..captureAiMaxEventBytes = 1000,
          storage: storage);

      for (final properties in [
        {'i': 0, r'$ai_input': 'x' * 70000},
        {'i': 1},
        {'i': 2},
        {'i': 3},
      ]) {
        client.captureAiPrepared(r'$ai_generation',
            client.prepareEvent(r'$ai_generation', properties: properties)!);
      }
      await storage.settled;

      final events = await storage.aiQueue.peek(4);
      expect(storage.aiQueue.length, 2);
      expect([
        for (final queued in events) (queued.event['properties']! as Map)['i']
      ], [
        2,
        3
      ]);
    });

    test('an AI event evicted while it loses its content is not sent',
        () async {
      final server = await LocalPostHogServer.start();
      server.respond = (request) => PostHogResponse.results(
          request, (_) => 'ok',
          headers: {'PostHog-Max-Event-Bytes': '1000000'});
      final gated = _GatedPropertiesBytes();
      final storage = FileStorage(dir.path, worker: gated);
      final client = testClient(server,
          config: testConfig(maxBatchSize: 1), storage: storage);
      await client.captureAiPrepared(
          r'$ai_span', client.prepareEvent(r'$ai_span')!);
      await client.captureAiPrepared(
          r'$ai_generation',
          client.prepareEvent(r'$ai_generation',
              properties: {r'$ai_input': 'x' * 1200000})!);

      gated.propertiesGate = Completer();
      final flush = client.flush();
      await gated.propertiesReached.future;
      storage.aiQueue.removeOldest(storage.aiQueue.length);
      gated.propertiesGate!.complete();
      await flush;

      expect(
          [for (final event in server.aiEvents) event['event']], [r'$ai_span']);
    });

    test('an AI event evicted while its content is removed is not sent',
        () async {
      final server = await LocalPostHogServer.start();
      server.respond = (request) => PostHogResponse.results(
          request, (_) => 'ok',
          headers: {'PostHog-Max-Event-Bytes': '1000000'});
      final gated = _GatedFileWrites();
      final storage = FileStorage(dir.path, worker: gated);
      addTearDown(storage.close);
      final client = testClient(server,
          config: testConfig(maxBatchSize: 1), storage: storage);
      await client.captureAiPrepared(
          r'$ai_span', client.prepareEvent(r'$ai_span')!);
      await client.captureAiPrepared(
          r'$ai_generation',
          client.prepareEvent(r'$ai_generation',
              properties: {r'$ai_input': 'x' * 1200000})!);

      gated.fileWriteGate = Completer();
      final flush = client.flush();
      await gated.fileWriteReached.future;
      storage.aiQueue.removeOldest(storage.aiQueue.length);
      gated.fileWriteGate!.complete();
      await flush;

      expect(
          [for (final event in server.aiEvents) event['event']], [r'$ai_span']);
    });

    test(
        'closing while an AI event loses its content writes nothing after '
        'settled', () async {
      final server = await LocalPostHogServer.start();
      server.respond = (request) => PostHogResponse.results(
          request, (_) => 'ok',
          headers: {'PostHog-Max-Event-Bytes': '1000000'});
      final gated = _GatedPropertiesBytes();
      final storage = FileStorage(dir.path, worker: gated);
      addTearDown(storage.close);
      final client = testClient(server,
          config: testConfig(maxBatchSize: 1), storage: storage);
      await client.captureAiPrepared(
          r'$ai_span', client.prepareEvent(r'$ai_span')!);
      await client.captureAiPrepared(
          r'$ai_generation',
          client.prepareEvent(r'$ai_generation',
              properties: {r'$ai_input': 'x' * 1200000})!);

      gated.propertiesGate = Completer();
      final flush = client.flush();
      await gated.propertiesReached.future;

      client.close();
      await client.settled;

      final queueDir = Directory(pathOf('posthog_ai_queue'));
      for (final file in queueDir.listSync().whereType<File>()) {
        file.deleteSync();
      }
      expect(queueDir.listSync().whereType<File>(), isEmpty);

      gated.propertiesGate!.complete();
      await flush;
      await storage.settled;

      expect(queueDir.listSync().whereType<File>(), isEmpty);
    });

    test('a flush waits for an event still being written', () async {
      final server = await LocalPostHogServer.start();
      final gated = GatedWorker()..deleteGate = Completer();
      final client = testClient(server,
          config: testConfig(flushInterval: Duration.zero),
          storage: FileStorage(dir.path, worker: gated));

      client.capture('a');
      final first = client.flush();
      await server.waitForEvent('a');
      while (gated.deletes == 0) {
        await pumpEventQueue();
      }
      gated.writeGate = Completer();
      client.capture('b');
      final joined = client.flush();
      gated.deleteGate!.complete();
      await pumpEventQueue();
      gated.writeGate!.complete();
      await first;
      await joined;

      expect(server.eventNames, ['a', 'b']);
    });

    test('a write job that fails keeps the event and the queue going',
        () async {
      final server = await LocalPostHogServer.start();
      final client = testClient(server,
          storage: FileStorage(dir.path, worker: _FailingFirstWrite()));

      client.capture('a');
      client.capture('b');
      await client.flush();

      expect(server.eventNames, ['a', 'b']);
    });

    test('an AI event still being measured does not evict a kept one',
        () async {
      final server = await LocalPostHogServer.start();
      final storage = FileStorage(dir.path, worker: worker);
      final client = testClient(server,
          config: testConfig()
            ..captureAiMaxQueueSize = 1
            ..captureAiMaxEventBytes = 1000,
          storage: storage);

      final kept = client.captureAiPrepared(
          r'$ai_span', client.prepareEvent(r'$ai_span')!);
      final oversized = client.captureAiPrepared(
          r'$ai_span',
          client
              .prepareEvent(r'$ai_span', properties: {'input': 'x' * 70000})!);

      final uuid = await kept;
      expect(uuid, isNotNull);
      expect(await oversized, isNull);
      expect(storage.aiQueue.length, 1);
      expect((await storage.aiQueue.peek(1)).single.event['uuid'], uuid);
    });

    test('AI events waiting for a write stay within the byte limit', () async {
      final gated = GatedWorker()..writeGate = Completer<void>();
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: gated));
      final input = 'x' * (6 * 1024 * 1024);

      final uuids = [
        for (var i = 0; i < FileEventQueue.maxWritesInFlight + 12; i++)
          client.captureAiPrepared(
              r'$ai_generation',
              client.prepareEvent(r'$ai_generation',
                  properties: {'input': input})!),
      ];
      gated.writeGate!.complete();
      final results = await Future.wait(uuids);
      await client.settled;

      // 6 MiB each: eight fit in 50 MiB, so four of the twelve waiting go.
      expect(gated.writes, FileEventQueue.maxWritesInFlight + 8);
      expect(
          results.sublist(FileEventQueue.maxWritesInFlight,
              FileEventQueue.maxWritesInFlight + 4),
          everyElement(isNull));
    });

    test('an AI event does not overwrite person properties set after it',
        () async {
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: worker));
      client.identify('user');
      final prepared = client.prepareEvent(r'$ai_generation', properties: {
        r'$set': {'plan': 'old', 'coins': 1},
      })!;

      // The worker measures the event only after the newer value is set.
      final uuid = client.captureAiPrepared(r'$ai_generation', prepared);
      client.setPersonProperties(userPropertiesToSet: {'plan': 'new'});
      expect(await uuid, isNotNull);

      await client.reloadFeatureFlagsAsync();
      await client.settled;

      expect(server.flagsRequests.last.body['person_properties'],
          allOf(containsPair('plan', 'new'), containsPair('coins', 1)));
    });

    test('an AI event without person properties does not rewrite the snapshot',
        () async {
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: worker));
      final prepared = client.prepareEvent(r'$ai_generation')!;
      final snapshot = File(pathOf('posthog_data.json'))..deleteSync();

      expect(await client.captureAiPrepared(r'$ai_generation', prepared),
          isNotNull);

      expect(snapshot.existsSync(), isFalse);
    });

    test('an AI event applies its person properties only to its own user',
        () async {
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: worker));
      final prepared = client.prepareEvent(r'$ai_generation', properties: {
        r'$set': {'email': 'user@example.com'},
      })!;

      // The worker measures the event only after reset() has run.
      final uuid = client.captureAiPrepared(r'$ai_generation', prepared);
      client.reset();
      expect(await uuid, isNotNull);
      client.capture('next');
      await client.flush();

      final next = server.batchRequests.single.events.single;
      expect((next['options']! as Map)['process_person_profile'], isFalse);
    });

    test('an AI event keeps its person properties when identify follows it',
        () async {
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: worker));
      final prepared = client.prepareEvent(r'$ai_generation', properties: {
        r'$set': {'plan': 'pro'},
      })!;

      // The worker measures the event only after identify() has run.
      final uuid = client.captureAiPrepared(r'$ai_generation', prepared);
      client.identify('user');
      expect(await uuid, isNotNull);

      await client.reloadFeatureFlagsAsync();
      await client.settled;

      expect(server.flagsRequests.last.body['person_properties'],
          containsPair('plan', 'pro'));
    });

    test('an AI event from before reset does not apply to the same id again',
        () async {
      final server = await LocalPostHogServer.start();
      final client =
          testClient(server, storage: FileStorage(dir.path, worker: worker));
      client.identify('user');
      final prepared = client.prepareEvent(r'$ai_generation', properties: {
        r'$set': {'email': 'user@example.com'},
      })!;

      // The worker measures the event only after the same id is back.
      final uuid = client.captureAiPrepared(r'$ai_generation', prepared);
      client.reset();
      client.identify('user');
      expect(await uuid, isNotNull);

      await client.reloadFeatureFlagsAsync();
      await client.settled;

      expect((server.flagsRequests.last.body['person_properties'] ?? {}) as Map,
          isNot(contains('email')));
    });

    group('an event captured while an AI event with \$set is measured', () {
      late LocalPostHogServer server;
      late FileStorage storage;
      late DesktopPostHog client;

      setUp(() async {
        server = await LocalPostHogServer.start();
        storage = FileStorage(dir.path, worker: worker);
        client = testClient(server, storage: storage);
      });

      PostHogPreparedEvent aiEvent() =>
          client.prepareEvent(r'$ai_generation', properties: {
            r'$set': {'plan': 'pro'},
          })!;

      Future<Map<String, Object?>> sentOptions(String event) async {
        await client.flush();
        await client.settled;
        final sent =
            server.events.singleWhere((sent) => sent['event'] == event);
        return Map<String, Object?>.from((sent['options'] ?? const {}) as Map);
      }

      test('is person-processed', () async {
        final uuid = client.captureAiPrepared(r'$ai_generation', aiEvent());
        client.capture('next');
        expect(await uuid, isNotNull);

        expect(await sentOptions('next'),
            isNot(contains('process_person_profile')));
      });

      test('is personless again after reset', () async {
        final uuid = client.captureAiPrepared(r'$ai_generation', aiEvent());
        client.reset();
        client.capture('next');
        expect(await uuid, isNotNull);

        expect(await sentOptions('next'),
            containsPair('process_person_profile', false));
      });
    });
  });

  group('PostHogCore while the worker holds its reply', () {
    late LocalPostHogServer server;
    late GatedWorker gated;

    setUp(() async {
      server = await LocalPostHogServer.start();
      gated = GatedWorker();
    });

    DesktopPostHog client({int maxQueueSize = 1000, int? aiMaxEventBytes}) =>
        testClient(server,
            config: testConfig(
                maxQueueSize: maxQueueSize, flushInterval: Duration.zero)
              ..captureAiMaxEventBytes = aiMaxEventBytes,
            storage: FileStorage(dir.path, worker: gated));

    test('an event captured while a batch is encoded goes out with that flush',
        () async {
      final posthog = client();
      posthog.capture('a');
      gated.encodeGate = Completer();
      final flush = posthog.flush();
      await pumpEventQueue();

      posthog.capture('b');
      gated.encodeGate!.complete();
      await flush;

      expect(server.batchRequests, hasLength(2));
      expect(server.eventNames, ['a', 'b']);
    });

    test('an event evicted while its batch is encoded is sent once', () async {
      final posthog = client(maxQueueSize: 1);
      posthog.capture('a');
      gated.encodeGate = Completer();
      final flush = posthog.flush();
      await pumpEventQueue();

      posthog.capture('b');
      gated.encodeGate!.complete();
      await flush;
      await posthog.settled;

      expect(server.eventNames, ['a', 'b']);
      expect(Directory(pathOf('posthog_queue')).listSync().whereType<File>(),
          isEmpty);
    });

    test('an event evicted while its batch is read is not sent', () async {
      final posthog = client(maxQueueSize: 1);
      posthog.capture('a');
      gated.readGate = Completer();
      final flush = posthog.flush();
      await pumpEventQueue();

      posthog.capture('b');
      gated.readGate!.complete();
      await flush;

      expect(server.eventNames, ['b']);
    });

    test('an event captured before reset keeps its distinct id', () async {
      final posthog = client();
      final distinctId = posthog.getDistinctId();
      gated.writeGate = Completer();
      posthog.capture('a');

      posthog.reset();
      gated.writeGate!.complete();
      await posthog.flush();

      expect(server.events.single['distinct_id'], distinctId);
    });

    test('close while a batch is encoded leaves it for the next client',
        () async {
      final posthog = client();
      posthog.capture('a');
      gated.encodeGate = Completer();
      final flush = posthog.flush();
      await pumpEventQueue();

      posthog.close();
      gated.encodeGate!.complete();
      await flush.catchError((Object _) {});
      await posthog.settled;
      expect(server.batchRequests, isEmpty);

      await client().flush();
      expect(server.eventNames, ['a']);
    });

    test('an AI event measured after close is sent by the next client',
        () async {
      final posthog = client();
      gated.writeGate = Completer();
      final uuid = posthog.captureAiPrepared(
          r'$ai_span', posthog.prepareEvent(r'$ai_span')!);

      posthog.close();
      gated.writeGate!.complete();
      expect(await uuid, isNotNull);
      await posthog.settled;
      await client().flush();
      expect(
          [for (final event in server.aiEvents) event['event']], [r'$ai_span']);
    });

    test('a flush sends the AI events kept, not one dropped for its size',
        () async {
      final posthog = client(aiMaxEventBytes: 1000);
      gated.writeGate = Completer();
      final dropped = posthog.captureAiPrepared(
          r'$ai_span',
          posthog
              .prepareEvent(r'$ai_span', properties: {'input': 'x' * 70000})!);
      final kept = posthog.captureAiPrepared(
          r'$ai_trace', posthog.prepareEvent(r'$ai_trace')!);
      final flush = posthog.flush();

      gated.writeGate!.complete();
      await flush;

      expect(await dropped, isNull);
      expect(await kept, isNotNull);
      expect([for (final event in server.aiEvents) event['event']],
          [r'$ai_trace']);
    });
  });
}

class _FailingFirstWrite extends GatedWorker {
  var failed = false;

  @override
  Future<QueueWriteResult> write(
    String? path,
    Map<String, Object?> event, {
    int? maxBytes,
  }) {
    if (failed) return super.write(path, event, maxBytes: maxBytes);
    failed = true;
    return Future.error(StateError('job failed'));
  }
}

class _FailingWrites extends GatedWorker {
  var failing = false;

  @override
  Future<QueueWriteResult> write(
    String? path,
    Map<String, Object?> event, {
    int? maxBytes,
  }) =>
      failing
          ? Future.error(StateError('job failed'))
          : super.write(path, event, maxBytes: maxBytes);
}

/// Fails the first write as a full disk does, then holds the later ones
/// while [writeGate] is set, completing [writeReached] when one waits.
class _FailOnceThenGateWrite extends GatedWorker {
  var _failed = false;
  final writeReached = Completer<void>();

  @override
  Future<QueueWriteResult> write(
    String? path,
    Map<String, Object?> event, {
    int? maxBytes,
  }) {
    if (!_failed) {
      _failed = true;
      return Future.value((bytes: null, tooLarge: false, error: 'disk full'));
    }
    if (writeGate != null && !writeReached.isCompleted) {
      writeReached.complete();
    }
    return super.write(path, event, maxBytes: maxBytes);
  }
}

/// Holds the measuring of event properties while [propertiesGate] is set,
/// and completes [propertiesReached] when a measuring waits for it.
class _GatedPropertiesBytes extends GatedWorker {
  Completer<void>? propertiesGate;
  final propertiesReached = Completer<void>();

  @override
  Future<int> propertiesBytes(Map<String, Object?> event) {
    final gate = propertiesGate;
    if (gate == null) return super.propertiesBytes(event);
    if (!propertiesReached.isCompleted) propertiesReached.complete();
    return gate.future.then((_) => super.propertiesBytes(event));
  }
}

/// Holds the writes of queue files, not the measuring of events, while
/// [fileWriteGate] is set, and completes [fileWriteReached] when a write
/// waits for it. Like the real worker, a deletion submitted after a held
/// write waits for it.
class _GatedFileWrites extends GatedWorker {
  Completer<void>? fileWriteGate;
  final fileWriteReached = Completer<void>();

  @override
  Future<QueueWriteResult> write(
    String? path,
    Map<String, Object?> event, {
    int? maxBytes,
  }) {
    final gate = fileWriteGate;
    if (gate == null || path == null) {
      return super.write(path, event, maxBytes: maxBytes);
    }
    if (!fileWriteReached.isCompleted) fileWriteReached.complete();
    return gate.future
        .then((_) => super.write(path, event, maxBytes: maxBytes));
  }

  @override
  Future<List<String>> delete(List<String> paths) {
    final gate = fileWriteGate;
    return gate == null || !fileWriteReached.isCompleted
        ? super.delete(paths)
        : gate.future.then((_) => super.delete(paths));
  }
}
