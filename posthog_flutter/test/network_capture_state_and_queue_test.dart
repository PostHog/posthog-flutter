import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/posthog.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/replay/network_capture_queue.dart';
import 'package:posthog_flutter/src/replay/network_capture_session.dart';
import 'package:posthog_flutter/src/replay/network_capture_state.dart';
import 'package:posthog_flutter/src/replay/network_payload_cleaner.dart';
import 'package:posthog_flutter/src/replay/posthog_captured_network_request.dart';

void main() {
  final startTime = DateTime.fromMillisecondsSinceEpoch(1700000000000);

  PostHogConfig makeConfig({
    bool timing = true,
    bool headers = true,
    bool bodies = true,
    PostHogCapturedNetworkRequest? Function(PostHogCapturedNetworkRequest)?
        maskCallback,
  }) {
    final config = PostHogConfig('test_project_token')
      ..sessionReplayConfig.captureNetworkTelemetry = timing
      ..sessionReplayConfig.captureNetworkHeaders = headers
      ..sessionReplayConfig.captureNetworkBodies = bodies
      ..sessionReplayConfig.maskCapturedNetworkRequest = maskCallback;
    return config;
  }

  void activateMirror(
    PostHogNetworkCaptureState state, {
    int activationGen = 1,
    int stopGen = 0,
    int lifecycleGen = 1,
    bool remoteTiming = true,
    bool remoteHeaders = true,
    bool remoteBodies = true,
  }) {
    state.applyNativeState(
      isActive: true,
      explicitlyStopped: false,
      optedOut: false,
      replayActivationGeneration: activationGen,
      stopGeneration: stopGen,
      lifecycleGeneration: lifecycleGen,
      remoteNetworkTiming: remoteTiming,
      remoteNetworkHeaders: remoteHeaders,
      remoteNetworkBodies: remoteBodies,
    );
  }

  PendingNetworkCaptureItem makeItem({
    required NetworkCaptureStartSnapshot snapshot,
    required PostHogConfig? Function() configProvider,
    required NetworkRecordEmitter emitter,
    String url = 'https://example.com/api',
    String method = 'POST',
    int? statusCode = 200,
    Map<String, List<String>>? rawRequestHeaders,
    Map<String, List<String>>? rawResponseHeaders,
    CapturedBodyPayload? requestBody,
    CapturedBodyPayload? responseBody,
  }) {
    return PendingNetworkCaptureItem(
      url: Uri.parse(url),
      method: method,
      statusCode: statusCode,
      startTime: startTime,
      duration: const Duration(milliseconds: 25),
      transferSize: 128,
      startSnapshot: snapshot,
      configProvider: configProvider,
      emitter: emitter,
      rawRequestHeaders: rawRequestHeaders,
      rawResponseHeaders: rawResponseHeaders,
      requestBody: requestBody,
      responseBody: responseBody,
    );
  }

  group('PostHogNetworkCaptureState', () {
    late PostHogNetworkCaptureState state;

    setUp(() {
      state = PostHogNetworkCaptureState.instance;
      state.resetForTesting();
    });

    tearDown(() {
      state.resetForTesting();
    });

    test('tracks 3-state mirror: unknown -> knownInactive -> active', () {
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);
      final unknownSnap = state.snapshotAtStart();
      expect(unknownSnap.mirrorStateWireValue, 'unknown');
      expect(unknownSnap.replayActivationGeneration, isNull);
      expect(unknownSnap.stopGeneration, isNull);
      expect(unknownSnap.nativeLifecycleGeneration, isNull);

      state.applyNativeState(
        isActive: false,
        explicitlyStopped: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: false,
        remoteNetworkBodies: false,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.snapshotAtStart().mirrorStateWireValue, 'knownInactive');

      activateMirror(state, activationGen: 2, stopGen: 1, lifecycleGen: 1);
      final activeSnap = state.snapshotAtStart();
      expect(activeSnap.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(activeSnap.mirrorStateWireValue, 'active');
      expect(activeSnap.replayActivationGeneration, 2);
      expect(activeSnap.stopGeneration, 1);
      expect(activeSnap.nativeLifecycleGeneration, 1);
    });

    test('ignores stale pre-stop active push during pending managed stop', () {
      activateMirror(state, activationGen: 2, stopGen: 3, lifecycleGen: 1);

      state.onManagedStopSessionRecording();
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);

      // Stale pre-stop active push with old stopGeneration=3 must be ignored.
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        replayActivationGeneration: 2,
        stopGeneration: 3,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);

      // Even stopGeneration=4 without explicitlyStopped=true is ignored while
      // the managed stop is still pending.
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        replayActivationGeneration: 3,
        stopGeneration: 4,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);

      // Once native acknowledges the stop at stopGeneration=4, updates resume.
      state.applyNativeState(
        isActive: false,
        explicitlyStopped: true,
        replayActivationGeneration: 2,
        stopGeneration: 4,
        lifecycleGeneration: 1,
      );
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        replayActivationGeneration: 3,
        stopGeneration: 4,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);
      expect(state.stopGeneration, 4);
      expect(state.replayActivationGeneration, 3);
    });

    test(
        'does not regress monotonic generation counters on out-of-order pushes',
        () {
      activateMirror(state, activationGen: 5, stopGen: 4, lifecycleGen: 3);

      // Lower lifecycleGeneration ignored.
      state.applyNativeState(
        isActive: false,
        replayActivationGeneration: 6,
        stopGeneration: 5,
        lifecycleGeneration: 2,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.nativeLifecycleGeneration, 3);
      expect(state.stopGeneration, 4);
      expect(state.replayActivationGeneration, 5);

      // Lower stopGeneration ignored.
      state.applyNativeState(
        isActive: false,
        replayActivationGeneration: 6,
        stopGeneration: 3,
        lifecycleGeneration: 3,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.stopGeneration, 4);

      // Lower replayActivationGeneration ignored.
      state.applyNativeState(
        isActive: false,
        replayActivationGeneration: 4,
        stopGeneration: 4,
        lifecycleGeneration: 3,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.replayActivationGeneration, 5);
    });

    test('reset preserves remote flags and bumps dartLifecycleGeneration', () {
      activateMirror(
        state,
        remoteTiming: true,
        remoteHeaders: true,
        remoteBodies: true,
      );
      final beforeGen = state.dartLifecycleGeneration;

      state.onReset();
      expect(state.dartLifecycleGeneration, beforeGen + 1);
      expect(state.remoteNetworkTiming, isTrue);
      expect(state.remoteNetworkHeaders, isTrue);
      expect(state.remoteNetworkBodies, isTrue);
    });

    test(
        'stopSessionRecording from unknown ignores stale pre-stop active push with stopGeneration 1',
        () {
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);
      state.onManagedStopSessionRecording();

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 1,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);
    });

    test(
        'stopSessionRecording from active ignores stale pre-stop inactive push without clearing explicitlyStopped',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      state.onManagedStopSessionRecording();

      state.applyNativeState(
        isActive: false,
        explicitlyStopped: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);

      state.applyNativeState(
        isActive: false,
        explicitlyStopped: false,
        replayActivationGeneration: 1,
        stopGeneration: 1,
        lifecycleGeneration: 1,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      expect(state.explicitlyStopped, isTrue);
    });

    test(
        'onManagedStopSessionRecordingSettled reconciles state when native stop did not take effect',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      state.onManagedStopSessionRecording();
      expect(state.explicitlyStopped, isTrue);

      state.onManagedStopSessionRecordingSettled(
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 1,
          'stopGeneration': 0,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);
    });

    test(
        'optOut ignores stale pre-optOut active push while opt-out is in flight',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      state.onOptOut();

      state.applyNativeState(
        isActive: true,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 1,
        lifecycleGeneration: 1,
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
    });

    test(
        'close resets mirror and remote flags while keeping generations monotonic',
        () {
      activateMirror(
        state,
        activationGen: 3,
        stopGen: 2,
        lifecycleGen: 4,
        remoteTiming: true,
        remoteHeaders: true,
        remoteBodies: true,
      );
      final beforeGen = state.dartLifecycleGeneration;

      state.onClose();
      expect(state.dartLifecycleGeneration, beforeGen + 1);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);
      expect(state.explicitlyStopped, isFalse);
      expect(state.optedOut, isFalse);
      expect(state.replayActivationGeneration, 3);
      expect(state.stopGeneration, 2);
      expect(state.nativeLifecycleGeneration, 4);
      expect(state.remoteNetworkTiming, isFalse);
      expect(state.remoteNetworkHeaders, isFalse);
      expect(state.remoteNetworkBodies, isFalse);

      // Stale pre-close push is ignored both while closed and after re-setup.
      state.applyNativeState(
        isActive: true,
        lifecycleGeneration: 1,
        replayActivationGeneration: 1,
        stopGeneration: 0,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);

      state.onSetup(optOut: false);
      state.applyNativeState(
        isActive: true,
        lifecycleGeneration: 1,
        replayActivationGeneration: 1,
        stopGeneration: 0,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);

      state.applyNativeState(
        isActive: true,
        lifecycleGeneration: 5,
        replayActivationGeneration: 1,
        stopGeneration: 0,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.nativeLifecycleGeneration, 5);
    });

    test(
        'Posthog().stopSessionRecording() with PosthogFlutterIO increments localStopGeneration once',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('posthog_flutter');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      PosthogFlutterPlatformInterface.instance = PosthogFlutterIO();

      try {
        final before = state.localStopGeneration;
        await Posthog().stopSessionRecording();
        expect(state.localStopGeneration, before + 1);
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      }
    });
  });

  Future<void> drainQueue(PostHogNetworkCaptureQueue queue) async {
    while (queue.pendingRecordCount > 0) {
      await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(Duration.zero);
  }

  group('PostHogNetworkCaptureQueue', () {
    late PostHogNetworkCaptureState state;
    late PostHogNetworkCaptureQueue queue;

    setUp(() {
      state = PostHogNetworkCaptureState.instance;
      state.resetForTesting();
      activateMirror(state);
      queue = PostHogNetworkCaptureQueue(state: state);
    });

    tearDown(() {
      queue.clear();
      state.resetForTesting();
    });

    test(
        'runs maskCapturedNetworkRequest on a macrotask after read-eof, close, and await-resume',
        () async {
      final order = <String>[];
      final config = makeConfig(
        maskCallback: (request) {
          order.add('callback');
          return request;
        },
      );
      final snapshot = state.snapshotAtStart();

      queue.enqueue(
        makeItem(
          snapshot: snapshot,
          configProvider: () => config,
          emitter: (_, __) {},
        ),
      );
      order.add('read-eof');
      order.add('close');
      scheduleMicrotask(() => order.add('await-resume'));

      await Future<void>.delayed(Duration.zero);

      expect(order, ['read-eof', 'close', 'await-resume', 'callback']);
    });

    test('caps pending records at 32 and drops newest', () async {
      final emitted = <String>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();

      var accepted = 0;
      var rejected = 0;
      for (var i = 0; i < 33; i++) {
        final ok = queue.enqueue(
          makeItem(
            url: 'https://example.com/item/$i',
            snapshot: snapshot,
            configProvider: () => config,
            emitter: (record, _) => emitted.add(record.url),
          ),
        );
        if (ok) {
          accepted++;
        } else {
          rejected++;
        }
      }

      expect(accepted, 32);
      expect(rejected, 1);

      await drainQueue(queue);
      expect(emitted, hasLength(32));
      expect(emitted.last, 'https://example.com/item/31');
    });

    test('caps pending body bytes at 16,000,000 and drops newest', () async {
      final emitted = <String>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();
      final oneMb = Uint8List(1000000)..fillRange(0, 1000000, 0x61);

      var accepted = 0;
      var rejected = 0;
      for (var i = 0; i < 17; i++) {
        final ok = queue.enqueue(
          makeItem(
            url: 'https://example.com/blob/$i',
            snapshot: snapshot,
            configProvider: () => config,
            responseBody: CapturedBodyPayload.bytes(oneMb),
            emitter: (record, _) => emitted.add(record.url),
          ),
        );
        if (ok) {
          accepted++;
        } else {
          rejected++;
        }
      }

      expect(accepted, 16);
      expect(rejected, 1);

      await drainQueue(queue);
      expect(emitted, hasLength(16));
      expect(emitted.last, 'https://example.com/blob/15');
    });

    test(
        're-entrant enqueue counts currently executing record and bytes toward caps',
        () async {
      final snapshot = state.snapshotAtStart();

      // Part 1: 32-record cap.
      final emittedRecords = <String>[];
      var reentrantRecordAccepted = 0;
      var reentrantRecordRejected = 0;
      late PostHogConfig recordConfig;
      recordConfig = makeConfig(
        maskCallback: (request) {
          if (request.url.endsWith('/seed')) {
            for (var i = 0; i < 32; i++) {
              final ok = queue.enqueue(
                makeItem(
                  url: 'https://example.com/reentrant/$i',
                  snapshot: snapshot,
                  configProvider: () => recordConfig,
                  emitter: (r, _) => emittedRecords.add(r.url),
                ),
              );
              if (ok) {
                reentrantRecordAccepted++;
              } else {
                reentrantRecordRejected++;
              }
            }
          }
          return request;
        },
      );

      expect(
        queue.enqueue(
          makeItem(
            url: 'https://example.com/seed',
            snapshot: snapshot,
            configProvider: () => recordConfig,
            emitter: (r, _) => emittedRecords.add(r.url),
          ),
        ),
        isTrue,
      );
      await drainQueue(queue);

      expect(reentrantRecordAccepted, 31);
      expect(reentrantRecordRejected, 1);
      expect(emittedRecords, hasLength(32));

      // Part 2: 16,000,000-byte cap.
      final oneMb = Uint8List(1000000)..fillRange(0, 1000000, 0x62);
      final emittedBlobs = <String>[];
      var reentrantBlobAccepted = 0;
      var reentrantBlobRejected = 0;
      late PostHogConfig blobConfig;
      blobConfig = makeConfig(
        maskCallback: (request) {
          if (request.url.endsWith('/blob-seed')) {
            for (var i = 0; i < 16; i++) {
              final ok = queue.enqueue(
                makeItem(
                  url: 'https://example.com/blob-reentrant/$i',
                  snapshot: snapshot,
                  configProvider: () => blobConfig,
                  responseBody: CapturedBodyPayload.bytes(oneMb),
                  emitter: (r, _) => emittedBlobs.add(r.url),
                ),
              );
              if (ok) {
                reentrantBlobAccepted++;
              } else {
                reentrantBlobRejected++;
              }
            }
          }
          return request;
        },
      );

      expect(
        queue.enqueue(
          makeItem(
            url: 'https://example.com/blob-seed',
            snapshot: snapshot,
            configProvider: () => blobConfig,
            responseBody: CapturedBodyPayload.bytes(oneMb),
            emitter: (r, _) => emittedBlobs.add(r.url),
          ),
        ),
        isTrue,
      );
      await drainQueue(queue);

      expect(reentrantBlobAccepted, 15);
      expect(reentrantBlobRejected, 1);
      expect(emittedBlobs, hasLength(16));
    });

    test(
        'maskCapturedNetworkRequest replaces default scrubber and receives cleaned url, redacted headers, and placeholder markers',
        () async {
      String? seenResponseBodyBeforeMutation;
      PostHogCapturedNetworkRequest? seenInCallback;
      final emitted = <PostHogCapturedNetworkRequest>[];
      final config = makeConfig(
        maskCallback: (request) {
          seenInCallback = request;
          seenResponseBodyBeforeMutation = request.responseBody;
          request.responseBody = '{"author":"Ada"}';
          return request;
        },
      );
      final snapshot = state.snapshotAtStart();

      queue.enqueue(
        makeItem(
          url: 'https://user:pass@example.com/profile?ok=1#frag',
          snapshot: snapshot,
          configProvider: () => config,
          rawRequestHeaders: {
            'Authorization': ['Bearer secret'],
            'Accept': ['application/json'],
          },
          rawResponseHeaders: {
            'Set-Cookie': ['s=1'],
          },
          requestBody:
              const CapturedBodyPayload.placeholder(bodyTooLargeMarker),
          responseBody: const CapturedBodyPayload.text(
              '{"author":"Ada","password":"secret"}'),
          emitter: (record, _) => emitted.add(record),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(seenInCallback, isNotNull);
      expect(seenInCallback!.url, 'https://example.com/profile?ok=1');
      expect(seenInCallback!.requestHeaders, {
        'authorization': 'redacted',
        'accept': 'application/json',
      });
      expect(seenInCallback!.responseHeaders, {'set-cookie': 'redacted'});
      expect(seenInCallback!.requestBody, bodyTooLargeMarker);
      expect(
        seenResponseBodyBeforeMutation,
        '{"author":"Ada","password":"secret"}',
      );
      expect(emitted, hasLength(1));
      expect(emitted.single.responseBody, '{"author":"Ada"}');
    });

    test(
        'returning null drops record; throwing drops record, logs once, and keeps processing',
        () async {
      final logs = <String>[];
      final emitted = <String>[];
      var callCount = 0;
      final config = makeConfig(
        maskCallback: (request) {
          callCount++;
          if (request.url.endsWith('/drop')) return null;
          if (request.url.endsWith('/throw1') ||
              request.url.endsWith('/throw2')) {
            throw StateError('secret-body-must-not-appear');
          }
          return request;
        },
      );
      final snapshot = state.snapshotAtStart();

      await runZoned(
        () async {
          queue.enqueue(
            makeItem(
              url: 'https://example.com/drop',
              snapshot: snapshot,
              configProvider: () => config,
              emitter: (r, _) => emitted.add(r.url),
            ),
          );
          queue.enqueue(
            makeItem(
              url: 'https://example.com/throw1',
              snapshot: snapshot,
              configProvider: () => config,
              emitter: (r, _) => emitted.add(r.url),
            ),
          );
          queue.enqueue(
            makeItem(
              url: 'https://example.com/throw2',
              snapshot: snapshot,
              configProvider: () => config,
              emitter: (r, _) => emitted.add(r.url),
            ),
          );
          queue.enqueue(
            makeItem(
              url: 'https://example.com/keep',
              snapshot: snapshot,
              configProvider: () => config,
              emitter: (r, _) => emitted.add(r.url),
            ),
          );
          await drainQueue(queue);
        },
        zoneSpecification: ZoneSpecification(
          print: (_, __, ___, line) => logs.add(line),
        ),
      );

      expect(callCount, 4);
      expect(emitted, ['https://example.com/keep']);
      expect(logs, hasLength(1));
      expect(logs.single, isNot(contains('secret-body-must-not-appear')));
    });

    test(
        'pre-callback and post-callback recordBody=false strips bodies while keeping timing',
        () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      PostHogCapturedNetworkRequest? seenInPreDisabled;
      final snapshot = state.snapshotAtStart();

      // Case 1: recordBody turned off BEFORE callback runs.
      final preConfig = makeConfig(
        maskCallback: (request) {
          seenInPreDisabled = request;
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/pre',
          snapshot: snapshot,
          configProvider: () => preConfig,
          requestBody: const CapturedBodyPayload.text('req-secret'),
          responseBody: const CapturedBodyPayload.text('res-secret'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      state.applyNativeState(
        isActive: true,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: false,
      );
      await Future<void>.delayed(Duration.zero);

      expect(seenInPreDisabled, isNotNull);
      expect(seenInPreDisabled!.requestBody, isNull);
      expect(seenInPreDisabled!.responseBody, isNull);
      expect(emitted, hasLength(1));
      expect(emitted.single.url, 'https://example.com/pre');
      expect(emitted.single.requestBody, isNull);
      expect(emitted.single.responseBody, isNull);

      // Case 2: recordBody turned off DURING callback.
      state.applyNativeState(
        isActive: true,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: true,
      );
      emitted.clear();
      PostHogCapturedNetworkRequest? seenInDuringDisabled;
      final duringConfig = makeConfig(
        maskCallback: (request) {
          seenInDuringDisabled = PostHogCapturedNetworkRequest(
            url: request.url,
            method: request.method,
            requestBody: request.requestBody,
            responseBody: request.responseBody,
            startTime: request.startTime,
            duration: request.duration,
          );
          state.applyNativeState(
            isActive: true,
            replayActivationGeneration: 1,
            stopGeneration: 0,
            lifecycleGeneration: 1,
            remoteNetworkTiming: true,
            remoteNetworkHeaders: true,
            remoteNetworkBodies: false,
          );
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/during',
          snapshot: snapshot,
          configProvider: () => duringConfig,
          requestBody: const CapturedBodyPayload.text('req-body'),
          responseBody: const CapturedBodyPayload.text('res-body'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(seenInDuringDisabled?.requestBody, 'req-body');
      expect(seenInDuringDisabled?.responseBody, 'res-body');
      expect(emitted, hasLength(1));
      expect(emitted.single.url, 'https://example.com/during');
      expect(emitted.single.requestBody, isNull);
      expect(emitted.single.responseBody, isNull);
    });

    test('stop or stop+restart before or during callback drops entire record',
        () async {
      final emitted = <PostHogCapturedNetworkRequest>[];

      // Before callback: stop + restart.
      final snap1 = state.snapshotAtStart();
      var callbackRan = false;
      final config1 = makeConfig(
        maskCallback: (request) {
          callbackRan = true;
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/stop-before',
          snapshot: snap1,
          configProvider: () => config1,
          emitter: (r, _) => emitted.add(r),
        ),
      );
      state.onManagedStopSessionRecording();
      state.onManagedStopSessionRecordingSettled();
      state.onManagedStartSessionRecordingSettled();
      activateMirror(state, activationGen: 2, stopGen: 1, lifecycleGen: 1);
      await Future<void>.delayed(Duration.zero);

      expect(callbackRan, isFalse);
      expect(emitted, isEmpty);

      // During callback: stop + restart.
      final snap2 = state.snapshotAtStart();
      var duringCallbackRan = false;
      final config2 = makeConfig(
        maskCallback: (request) {
          duringCallbackRan = true;
          state.onManagedStopSessionRecording();
          state.onManagedStopSessionRecordingSettled();
          state.onManagedStartSessionRecordingSettled();
          activateMirror(state, activationGen: 3, stopGen: 2, lifecycleGen: 1);
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/stop-during',
          snapshot: snap2,
          configProvider: () => config2,
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await drainQueue(queue);

      expect(duringCallbackRan, isTrue);
      expect(emitted, isEmpty);
    });

    test(
        'drops record without invoking maskCapturedNetworkRequest while mirror is unknown',
        () async {
      state.resetForTesting();
      final emitted = <PostHogCapturedNetworkRequest>[];
      var callbackCalls = 0;
      final config = makeConfig(
        maskCallback: (request) {
          callbackCalls++;
          return request;
        },
      );
      final snapshot = state.snapshotAtStart();

      expect(
        state
            .evaluateGates(
              start: snapshot,
              localTimingEnabled: true,
              localHeadersEnabled: true,
              localBodiesEnabled: true,
              hasMaskCallback: true,
            )
            .allowRecord,
        isFalse,
      );
      expect(
        state
            .evaluateGates(
              start: snapshot,
              localTimingEnabled: true,
              localHeadersEnabled: true,
              localBodiesEnabled: true,
              hasMaskCallback: false,
            )
            .allowRecord,
        isTrue,
      );

      queue.enqueue(
        makeItem(
          url: 'https://example.com/unknown-with-callback',
          snapshot: snapshot,
          configProvider: () => config,
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await drainQueue(queue);

      expect(callbackCalls, 0);
      expect(emitted, isEmpty);
    });

    test(
        'drops request started while mirror was unknown once mirror populates with lifecycleGeneration 1 and stopGeneration 0',
        () async {
      state.resetForTesting();
      final emitted = <PostHogCapturedNetworkRequest>[];
      var callbackCalls = 0;
      final plainConfig = makeConfig();
      final callbackConfig = makeConfig(
        maskCallback: (request) {
          callbackCalls++;
          return request;
        },
      );
      final startSnapshot = state.snapshotAtStart();

      queue.enqueue(
        makeItem(
          url: 'https://example.com/unknown-to-active-plain',
          snapshot: startSnapshot,
          configProvider: () => plainConfig,
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/unknown-to-active-callback',
          snapshot: startSnapshot,
          configProvider: () => callbackConfig,
          emitter: (r, _) => emitted.add(r),
        ),
      );

      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      expect(
        state
            .evaluateGates(
              start: startSnapshot,
              localTimingEnabled: true,
              localHeadersEnabled: true,
              localBodiesEnabled: true,
              hasMaskCallback: false,
            )
            .allowRecord,
        isFalse,
      );

      await drainQueue(queue);

      expect(callbackCalls, 0);
      expect(emitted, isEmpty);
    });

    test(
        'captureInMemoryRequestBody JSON-encodes List<int> and only treats Uint8List as raw bytes',
        () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      addTearDown(() async {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      });
      PosthogFlutterPlatformInterface.instance = _NoopReplayPlatform();
      await Posthog().setup(makeConfig());
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final session = PostHogNetworkCaptureSession.start(
        url: Uri.parse('https://example.com/items'),
        method: 'POST',
      );

      final intListPayload = session.captureInMemoryRequestBody(
        data: <int>[1, 2, 3],
        requestHeaders: const {
          'content-type': ['application/json']
        },
      );
      expect(intListPayload?.text, '[1,2,3]');
      expect(intListPayload?.bytes, isNull);

      final asciiIntListPayload = session.captureInMemoryRequestBody(
        data: <int>[65, 66, 67],
        requestHeaders: const {
          'content-type': ['application/json']
        },
      );
      expect(asciiIntListPayload?.text, '[65,66,67]');

      final largeIntListPayload = session.captureInMemoryRequestBody(
        data: <int>[321, 322, 323],
        requestHeaders: const {
          'content-type': ['application/json']
        },
      );
      expect(largeIntListPayload?.text, '[321,322,323]');

      final rawBytesPayload = session.captureInMemoryRequestBody(
        data: Uint8List.fromList([65, 66, 67]),
        requestHeaders: const {
          'content-type': ['text/plain']
        },
      );
      expect(rawBytesPayload?.bytes, Uint8List.fromList([65, 66, 67]));
      expect(rawBytesPayload?.text, isNull);
    });
  });
}

class _NoopReplayPlatform extends PosthogFlutterPlatformInterface {
  @override
  Future<void> setup(PostHogConfig config) async {}

  @override
  Future<void> close() async {}
}
