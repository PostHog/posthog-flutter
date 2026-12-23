import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/replay/bounded_body_capture.dart';
import 'package:posthog_flutter/src/replay/network_payload_cleaner.dart';

void main() {
  group('BoundedByteCollector', () {
    test('captures exact 1,000,000 bytes', () {
      final collector = BoundedByteCollector();
      collector.add(Uint8List(600000));
      collector.add(Uint8List(400000));

      expect(collector.totalBytes, 1000000);
      expect(collector.bufferedBytes, 1000000);
      expect(collector.overflowed, isFalse);

      final payload = collector.toPayload(charset: 'utf-8');
      expect(payload, isNotNull);
      expect(payload!.isPlaceholder, isFalse);
      expect(payload.bytes, hasLength(1000000));
      expect(payload.charset, 'utf-8');
      expect(collector.bufferedBytes, 0);
    });

    test('immediately clears buffer on byte 1,000,001 and emits size marker',
        () {
      final collector = BoundedByteCollector();
      collector.add(Uint8List(1000000));
      expect(collector.bufferedBytes, 1000000);
      expect(collector.overflowed, isFalse);

      collector.add(Uint8List(1));
      expect(collector.totalBytes, 1000001);
      expect(collector.bufferedBytes, 0);
      expect(collector.overflowed, isTrue);

      final payload = collector.toPayload();
      expect(payload, isNotNull);
      expect(payload!.isPlaceholder, isTrue);
      expect(payload.text, bodyTooLargeMarker);
    });

    test('discard clears retained bytes and suppresses toPayload', () {
      final collector = BoundedByteCollector();
      collector.add([1, 2, 3, 4]);
      expect(collector.bufferedBytes, 4);

      collector.discard();
      expect(collector.discarded, isTrue);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
    });

    test(
        'sniffUndecodedGzip discards [0x1f, 0x8b, ...] and produces null even if >1,000,000 bytes follow',
        () {
      final collector = BoundedByteCollector(sniffUndecodedGzip: true);
      collector.add([0x1F, 0x8B, 0x08, 0x00]);
      collector.add(Uint8List(maxNetworkBodyBytes + 1));

      expect(collector.discarded, isTrue);
      expect(collector.overflowed, isFalse);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
    });

    test(
        'sniffUndecodedGzip discards gzip magic split across two 1-byte chunks',
        () {
      final collector = BoundedByteCollector(sniffUndecodedGzip: true);
      collector.add([0x1F]);
      expect(collector.discarded, isFalse);
      collector.add([0x8B]);
      collector.add(Uint8List(maxNetworkBodyBytes + 1));

      expect(collector.discarded, isTrue);
      expect(collector.overflowed, isFalse);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
    });

    test('sniffUndecodedGzip captures non-gzip UTF-8 bytes normally', () {
      final collector = BoundedByteCollector(sniffUndecodedGzip: true);
      final bytes = utf8.encode('{"ok":true}');
      collector.add(bytes);

      expect(collector.discarded, isFalse);
      expect(collector.toPayload()?.bytes, bytes);
    });
  });

  group('teeNetworkByteStream / teeNetworkUint8ListStream', () {
    test(
        'passes chunks through, preserves pause/resume, and fires onDone(true)',
        () async {
      final source = StreamController<List<int>>();
      final collector = BoundedByteCollector();
      final doneResults = <bool>[];
      final received = <List<int>>[];

      var paused = false;
      var resumed = false;
      source.onPause = () => paused = true;
      source.onResume = () => resumed = true;

      final teed = teeNetworkByteStream(
        source.stream,
        collector: collector,
        isCopyAllowed: () => true,
        onDone: doneResults.add,
      );

      final sub = teed.listen(received.add);
      final done = sub.asFuture<void>();
      source.add([1, 2]);
      await Future<void>.delayed(Duration.zero);

      sub.pause();
      expect(paused, isTrue);
      sub.resume();
      expect(resumed, isTrue);

      source.add([3, 4, 5]);
      await source.close();
      await done;

      expect(received, [
        [1, 2],
        [3, 4, 5],
      ]);
      expect(doneResults, [true]);
      expect(collector.toPayload()?.bytes, [1, 2, 3, 4, 5]);
    });

    test('early cancel discards buffer and fires onDone(false)', () async {
      final source = StreamController<Uint8List>();
      final collector = BoundedByteCollector();
      final doneResults = <bool>[];
      final received = <Uint8List>[];

      final teed = teeNetworkUint8ListStream(
        source.stream,
        collector: collector,
        isCopyAllowed: () => true,
        onDone: doneResults.add,
      );

      final sub = teed.listen(received.add);
      source.add(Uint8List.fromList([10, 20]));
      await Future<void>.delayed(Duration.zero);
      expect(collector.bufferedBytes, 2);

      await sub.cancel();
      await source.close();

      expect(collector.discarded, isTrue);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
      expect(doneResults, [false]);
    });

    test(
        'stream error forwards original error unchanged and fires onDone(false)',
        () async {
      final source = StreamController<List<int>>();
      final collector = BoundedByteCollector();
      final doneResults = <bool>[];
      final originalError = StateError('transport failed');
      final errors = <Object>[];

      final teed = teeNetworkByteStream(
        source.stream,
        collector: collector,
        isCopyAllowed: () => true,
        onDone: doneResults.add,
      );

      final completer = Completer<void>();
      teed.listen(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          errors.add(error);
        },
        onDone: completer.complete,
      );

      source.add([1, 2, 3]);
      source.addError(originalError);
      await source.close();
      await completer.future;

      expect(errors, hasLength(1));
      expect(errors.single, same(originalError));
      expect(collector.discarded, isTrue);
      expect(collector.bufferedBytes, 0);
      expect(doneResults, [false]);
    });

    test(
        'isCopyAllowed returning false mid-stream discards buffer while delivering all chunks',
        () async {
      final source = StreamController<Uint8List>();
      final collector = BoundedByteCollector();
      final doneResults = <bool>[];
      final received = <Uint8List>[];
      var allowCopy = true;

      final teed = teeNetworkUint8ListStream(
        source.stream,
        collector: collector,
        isCopyAllowed: () => allowCopy,
        onDone: doneResults.add,
      );

      final sub = teed.listen(received.add);
      final done = sub.asFuture<void>();
      source.add(Uint8List.fromList([1, 2]));
      await Future<void>.delayed(Duration.zero);
      expect(collector.bufferedBytes, 2);

      allowCopy = false;
      source.add(Uint8List.fromList([3, 4]));
      source.add(Uint8List.fromList([5]));
      await source.close();
      await done;

      expect(received, [
        Uint8List.fromList([1, 2]),
        Uint8List.fromList([3, 4]),
        Uint8List.fromList([5]),
      ]);
      expect(collector.discarded, isTrue);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
      expect(doneResults, [true]);
    });

    test(
        'throwing copyHook never reaches app and marks collector failed while delivering all chunks',
        () async {
      final source = StreamController<List<int>>();
      final collector = BoundedByteCollector();
      final doneResults = <bool>[];
      final received = <List<int>>[];
      final errors = <Object>[];

      final teed = teeNetworkByteStream(
        source.stream,
        collector: collector,
        isCopyAllowed: () => true,
        onDone: doneResults.add,
        copyHook: (chunk) {
          if (chunk.first == 3) {
            throw StateError('copy bug');
          }
        },
      );

      final completer = Completer<void>();
      teed.listen(
        received.add,
        onError: (Object error) => errors.add(error),
        onDone: completer.complete,
      );

      source.add([1, 2]);
      source.add([3, 4]);
      source.add([5]);
      await source.close();
      await completer.future;

      expect(errors, isEmpty);
      expect(received, [
        [1, 2],
        [3, 4],
        [5],
      ]);
      expect(collector.failed, isTrue);
      expect(collector.bufferedBytes, 0);
      expect(collector.toPayload(), isNull);
      expect(doneResults, [true]);
    });
  });
}
