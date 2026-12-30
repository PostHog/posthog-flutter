import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/posthog.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/replay/network_body_worker_stub.dart'
    if (dart.library.io) 'package:posthog_flutter/src/replay/network_body_worker_io.dart';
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
    required FutureOr<void> Function(
      PostHogCapturedNetworkRequest request,
      NetworkCaptureStartSnapshot startSnapshot,
    ) emitter,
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
      emitter: (request, snapshot, _) => emitter(request, snapshot),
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

    for (final (name, activationGen, stopGen, lifecycleGen, allowed) in [
      ('the same state', 1, 0, 1, true),
      ('a new activation generation', 2, 0, 1, false),
      ('a new stop generation', 1, 1, 1, false),
      ('a new lifecycle generation', 1, 0, 2, false),
    ]) {
      test(
          'a request started while active is ${allowed ? 'kept' : 'dropped'} when native pushes $name',
          () {
        activateMirror(state);
        final start = state.snapshotAtStart();
        activateMirror(
          state,
          activationGen: activationGen,
          stopGen: stopGen,
          lifecycleGen: lifecycleGen,
        );

        final gates = state.evaluateGates(
          start: start,
          localTimingEnabled: true,
          localHeadersEnabled: true,
          localBodiesEnabled: true,
        );
        expect(gates.allowRecord, allowed, reason: 'evaluateGates');
        expect(gates.allowHeaders, allowed);
        expect(gates.allowBodies, allowed);
        expect(
          state.isBodyCopyStillAllowed(
            start: start,
            localTimingEnabled: true,
            localBodiesEnabled: true,
          ),
          allowed,
          reason: 'isBodyCopyStillAllowed',
        );
      });
    }

    for (final (stopGen, allowed) in [(0, true), (1, false)]) {
      test(
          'a request started while inactive is ${allowed ? 'timing only' : 'dropped'} once active at stopGeneration $stopGen',
          () {
        state.applyNativeState(
          isActive: false,
          explicitlyStopped: false,
          optedOut: false,
          replayActivationGeneration: 0,
          stopGeneration: 0,
          lifecycleGeneration: 1,
          remoteNetworkTiming: true,
          remoteNetworkHeaders: true,
          remoteNetworkBodies: true,
        );
        final start = state.snapshotAtStart();
        activateMirror(state, stopGen: stopGen);

        final gates = state.evaluateGates(
          start: start,
          localTimingEnabled: true,
          localHeadersEnabled: true,
          localBodiesEnabled: true,
        );
        expect(gates.allowRecord, allowed);
        expect(gates.allowHeaders, isFalse);
        expect(gates.allowBodies, isFalse);
        expect(
          state.isBodyCopyStillAllowed(
            start: start,
            localTimingEnabled: true,
            localBodiesEnabled: true,
          ),
          isFalse,
        );
      });
    }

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

    for (final flag in ['headers', 'bodies']) {
      test('remote $flag off then on revokes an in-flight request payload', () {
        final whileUnknown = state.snapshotAtStart();
        activateMirror(state);
        // The first push is not a disable.
        expect(
          state.snapshotAtStart().headersDisableGeneration,
          whileUnknown.headersDisableGeneration,
        );
        final start = state.snapshotAtStart();
        activateMirror(
          state,
          remoteHeaders: flag != 'headers',
          remoteBodies: flag != 'bodies',
        );
        activateMirror(state);

        final gates = state.evaluateGates(
          start: start,
          localTimingEnabled: true,
          localHeadersEnabled: true,
          localBodiesEnabled: true,
        );
        expect(gates.allowRecord, isTrue);
        expect(gates.allowHeaders, flag != 'headers');
        expect(gates.allowBodies, flag != 'bodies');
        expect(
          state.isBodyCopyStillAllowed(
            start: start,
            localTimingEnabled: true,
            localBodiesEnabled: true,
          ),
          flag != 'bodies',
        );
      });
    }

    test('an ignored out-of-order push does not revoke payloads', () {
      activateMirror(state, activationGen: 2, stopGen: 1, lifecycleGen: 2);
      final start = state.snapshotAtStart();
      activateMirror(state, lifecycleGen: 1, remoteBodies: false);
      activateMirror(state, lifecycleGen: 2, remoteBodies: false);

      expect(
        state.isBodyCopyStillAllowed(
          start: start,
          localTimingEnabled: true,
          localBodiesEnabled: true,
        ),
        isTrue,
      );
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
      final stopSeq = state.onManagedStopSessionRecording();
      expect(state.explicitlyStopped, isTrue);

      state.onManagedStopSessionRecordingSettled(
        opSeq: stopSeq,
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
        'stale startSessionRecording settlement after stopSessionRecording keeps replay stopped',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final startSeq = state.onManagedStartSessionRecording();
      final stopSeq = state.onManagedStopSessionRecording();

      state.onManagedStopSessionRecordingSettled(
        opSeq: stopSeq,
        reconciledState: {
          'isActive': false,
          'explicitlyStopped': true,
          'optedOut': false,
          'replayActivationGeneration': 1,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      state.onManagedStartSessionRecordingSettled(
        opSeq: startSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );

      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
      final eval = state.evaluateGates(
        start: state.snapshotAtStart(),
        localTimingEnabled: true,
        localHeadersEnabled: true,
        localBodiesEnabled: true,
      );
      expect(eval.allowRecord, isFalse);
    });

    test(
        'stale stopSessionRecording settlement after optOut keeps optedOut and decrements pending stop counters',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final stopSeq = state.onManagedStopSessionRecording();
      final optOutSeq = state.onOptOut();

      // Stale stop settles with optedOut: false after optOut started.
      state.onManagedStopSessionRecordingSettled(
        opSeq: stopSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 1,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      // No-op stop/start while opted out must not invalidate optOut's opSeq.
      expect(state.onManagedStopSessionRecording(), isNull);
      expect(state.onManagedStartSessionRecording(), isNull);
      state.onManagedStopSessionRecordingSettled(
        opSeq: null,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 1,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
        },
      );

      state.onOptOutSettled(
        opSeq: optOutSeq,
        reconciledState: {
          'isActive': false,
          'explicitlyStopped': false,
          'optedOut': true,
          'replayActivationGeneration': 1,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isTrue);

      // Subsequent optIn and push must not be stalled by pending counters.
      final optInSeq = state.onOptIn();
      state.onOptInSettled(
        opSeq: optInSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
    });

    test(
        'startSessionRecording settling before stale stop keeps active state and drains pending stop ops',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final stopSeq = state.onManagedStopSessionRecording();
      final startSeq = state.onManagedStartSessionRecording();

      state.onManagedStartSessionRecordingSettled(
        opSeq: startSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);

      // Stale stop settles second: must not overwrite active state.
      state.onManagedStopSessionRecordingSettled(
        opSeq: stopSeq,
        reconciledState: {
          'isActive': false,
          'explicitlyStopped': true,
          'optedOut': false,
          'replayActivationGeneration': 1,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);

      // Overlapping stops: stale stop1 must not leak _pendingStopOps or block
      // pushes after stop2 settles.
      final stop1 = state.onManagedStopSessionRecording();
      final stop2 = state.onManagedStopSessionRecording();
      state.onManagedStopSessionRecordingSettled(
        opSeq: stop1,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 1,
          'lifecycleGeneration': 1,
        },
      );
      expect(state.explicitlyStopped, isTrue);
      state.onManagedStopSessionRecordingSettled(opSeq: stop2);
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 3,
        stopGeneration: 2,
        lifecycleGeneration: 1,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: true,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);
    });

    test(
        'close blocks fromReconcile pushes, stale optIn settlement, and isBodyCopyStillAllowed',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final activeSnapshot = state.snapshotAtStart();
      expect(
        state.isBodyCopyStillAllowed(
          start: activeSnapshot,
          localTimingEnabled: true,
          localBodiesEnabled: true,
        ),
        isTrue,
      );

      final optInSeq = state.onOptIn();
      state.onClose();

      // Stale optIn settlement must not resurrect the mirror.
      state.onOptInSettled(
        opSeq: optInSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 0,
          'lifecycleGeneration': 2,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);

      // Direct fromReconcile push must also be blocked unconditionally.
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 0,
        lifecycleGeneration: 2,
        remoteNetworkTiming: true,
        remoteNetworkHeaders: true,
        remoteNetworkBodies: true,
        fromReconcile: true,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);
      expect(
        state.isBodyCopyStillAllowed(
          start: activeSnapshot,
          localTimingEnabled: true,
          localBodiesEnabled: true,
        ),
        isFalse,
      );
    });

    test(
        'stale reset settlement after optOut and stale optIn settlement after setup are ignored',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final resetSeq = state.onReset();
      state.onOptOut();

      state.onResetSettled(
        opSeq: resetSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 0,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      final staleOptOutSeq = state.onOptOut();
      final optInSeq = state.onOptIn();
      state.onOptOutSettled(
        opSeq: staleOptOutSeq,
        reconciledState: {
          'isActive': false,
          'explicitlyStopped': false,
          'optedOut': true,
          'replayActivationGeneration': 2,
          'stopGeneration': 0,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isFalse);

      state.onSetup(optOut: true);
      state.onOptInSettled(
        opSeq: optInSeq,
        reconciledState: {
          'isActive': true,
          'explicitlyStopped': false,
          'optedOut': false,
          'replayActivationGeneration': 3,
          'stopGeneration': 0,
          'lifecycleGeneration': 2,
          'remoteNetworkTiming': true,
          'remoteNetworkHeaders': true,
          'remoteNetworkBodies': true,
        },
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);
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

    test(
        'M1-P1: stale optOut settlement after optIn and new optOut preserves pending hold',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final optOut1 = state.onOptOut();
      state.onOptIn();
      final optOut2 = state.onOptOut();

      // Superseded optOut1 settles while optOut2 is still in flight.
      state.onOptOutSettled(opSeq: optOut1);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 0,
        lifecycleGeneration: 1,
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onOptOutSettled(opSeq: optOut2);
      state.onOptIn();
      activateMirror(state, activationGen: 2, stopGen: 0, lifecycleGen: 1);
      expect(state.optedOut, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
    });

    test(
        'M1-P2: stale stop settlement after intervening lifecycle preserves pending stop hold and floor',
        () {
      // Floor case: stop1 -> optOut -> optIn -> stop2 -> stop1 settles.
      activateMirror(state, activationGen: 1, stopGen: 2, lifecycleGen: 1);
      final stop1 = state.onManagedStopSessionRecording();
      state.onOptOut();
      state.onOptIn();
      final stop2 = state.onManagedStopSessionRecording();

      state.onManagedStopSessionRecordingSettled(opSeq: stop1);

      // Push at current stopGeneration (2) must be ignored.
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 2,
        lifecycleGeneration: 1,
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      // Push at floor stopGeneration (3) without explicitlyStopped=true must
      // also be ignored, proving _pendingNativeStopFloor was preserved.
      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 2,
        stopGeneration: 3,
        lifecycleGeneration: 1,
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onManagedStopSessionRecordingSettled(opSeq: stop2);
      activateMirror(state, activationGen: 2, stopGen: 3, lifecycleGen: 1);
      expect(state.explicitlyStopped, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);

      // Unknown case: stop1 -> close -> setup -> stop2 (from unknown) -> stop1
      // settles preserves _pendingStopFromUnknown.
      state.resetForTesting();
      final unknownStop1 = state.onManagedStopSessionRecording();
      state.onClose();
      state.onSetup(optOut: false);
      final unknownStop2 = state.onManagedStopSessionRecording();

      state.onManagedStopSessionRecordingSettled(opSeq: unknownStop1);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: true,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 1,
        lifecycleGeneration: 1,
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onManagedStopSessionRecordingSettled(opSeq: unknownStop2);
      activateMirror(state, activationGen: 1, stopGen: 1, lifecycleGen: 1);
      expect(state.explicitlyStopped, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
    });

    test(
        'M1-P3: stale optOut settlement after close, setup, and new optOut preserves pending hold',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final optOut1 = state.onOptOut();
      state.onClose();
      state.onSetup(optOut: false);
      final optOut2 = state.onOptOut();

      state.onOptOutSettled(opSeq: optOut1);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 2,
      );
      expect(state.optedOut, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onOptOutSettled(opSeq: optOut2);
      state.onOptIn();
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 2);
      expect(state.optedOut, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
    });

    test(
        'M1-P4: stale reset settlement after close, setup, and new reset preserves pending hold',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final reset1 = state.onReset();
      state.onClose();
      state.onSetup(optOut: false);
      final reset2 = state.onReset();

      state.onResetSettled(opSeq: reset1);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 0,
        lifecycleGeneration: 2,
      );
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);

      state.onResetSettled(opSeq: reset2);
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 2);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
    });

    test(
        'start settlement clears superseded stop hold without letting late stop1 break stop2',
        () {
      // stop1 -> start1 (settles) -> immediate native push accepted ->
      // stop2 -> stop1 settles -> stop2 hold stays intact.
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final stop1 = state.onManagedStopSessionRecording();
      final start1 = state.onManagedStartSessionRecording();
      state.onManagedStartSessionRecordingSettled(opSeq: start1);

      state.applyNativeState(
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
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.explicitlyStopped, isFalse);

      final stop2 = state.onManagedStopSessionRecording();
      state.onManagedStopSessionRecordingSettled(opSeq: stop1);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 3,
        stopGeneration: 2,
        lifecycleGeneration: 1,
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onManagedStopSessionRecordingSettled(opSeq: stop2);
      activateMirror(state, activationGen: 3, stopGen: 2, lifecycleGen: 1);
      expect(state.explicitlyStopped, isFalse);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);

      // stop3 -> start2 -> stop4: stale start2 settling must not clear stop4.
      state.onManagedStopSessionRecording();
      final start2 = state.onManagedStartSessionRecording();
      final stop4 = state.onManagedStopSessionRecording();
      state.onManagedStartSessionRecordingSettled(opSeq: start2);

      state.applyNativeState(
        isActive: true,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 4,
        stopGeneration: 3,
        lifecycleGeneration: 1,
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onManagedStopSessionRecordingSettled(opSeq: stop4);
    });

    test(
        'overlapping stop -> start -> stop advances pending stop floor past stop1',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final stop1 = state.onManagedStopSessionRecording();
      final start1 = state.onManagedStartSessionRecording();
      final stop2 = state.onManagedStopSessionRecording();

      // FIFO native push for stop1 (stopGeneration 1) must not clear the
      // pending floor while stop2 (expected stopGeneration 2) is in flight.
      state.applyNativeState(
        isActive: false,
        explicitlyStopped: true,
        optedOut: false,
        replayActivationGeneration: 1,
        stopGeneration: 1,
        lifecycleGeneration: 1,
      );
      // FIFO native push for start1 immediately after stop1 must be ignored.
      state.applyNativeState(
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
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onManagedStopSessionRecordingSettled(opSeq: stop1);
      state.onManagedStartSessionRecordingSettled(opSeq: start1);
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      // Once stop2 settles with reconciled state, mirror stays stopped cleanly.
      state.onManagedStopSessionRecordingSettled(
        opSeq: stop2,
        reconciledState: {
          'isActive': false,
          'explicitlyStopped': true,
          'optedOut': false,
          'replayActivationGeneration': 2,
          'stopGeneration': 2,
          'lifecycleGeneration': 1,
        },
      );
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
    });

    test(
        'stop -> optOut -> optIn keeps in-flight stop hold against queued pre-stop active push',
        () {
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final stop1 = state.onManagedStopSessionRecording();
      final optOut1 = state.onOptOut();
      state.onOptIn();

      // Pre-stop active push arriving before stop1 executes on native must be
      // ignored even after optOut -> optIn.
      state.applyNativeState(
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
      expect(state.explicitlyStopped, isTrue);
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);

      state.onOptOutSettled(opSeq: optOut1);
      state.onManagedStopSessionRecordingSettled(opSeq: stop1);
    });

    test('manual start times stay allowed until the first real invalidation',
        () {
      var nowMs = 1000;
      state.clockForTesting = () => nowMs;
      bool allowed(int ms) => state
          .isManualStartTimeAllowed(DateTime.fromMillisecondsSinceEpoch(ms));

      state.onSetup(optOut: false);
      nowMs = 2000;
      state.applyNativeState(
        isActive: false,
        explicitlyStopped: false,
        optedOut: false,
        replayActivationGeneration: 0,
        stopGeneration: 0,
        lifecycleGeneration: 0,
      );
      expect(allowed(500), isTrue);

      nowMs = 3000;
      state.onManagedStopSessionRecording();
      expect(allowed(500), isFalse);
      expect(allowed(3000), isFalse);

      nowMs = 4000;
      state.onSetup(optOut: false);
      expect(allowed(3999), isFalse);
      expect(allowed(4000), isTrue);

      nowMs = 5000;
      state.onReset();
      expect(allowed(5000), isFalse);

      state.onClose();
      expect(allowed(5000), isFalse);
    });

    test('reset() restarts the manual payload window once replay is confirmed',
        () {
      var nowMs = 1000;
      state.clockForTesting = () => nowMs;
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);
      final beforeReset = DateTime.fromMillisecondsSinceEpoch(nowMs);
      expect(state.isManualHeaderCaptureAllowed(beforeReset), isTrue);

      nowMs = 2000;
      state.onResetSettled(opSeq: state.onReset());
      activateMirror(state, activationGen: 1, stopGen: 0, lifecycleGen: 1);

      expect(state.isManualHeaderCaptureAllowed(beforeReset), isFalse);
      expect(state.isManualBodyCaptureAllowed(beforeReset), isFalse);
      expect(state.isManualStartTimeAllowed(beforeReset), isFalse);
      expect(
        state.isManualHeaderCaptureAllowed(
            DateTime.fromMillisecondsSinceEpoch(nowMs)),
        isTrue,
      );
    });

    group('a request in flight when setup() is called', () {
      // Lifecycle generation 0 is native's first setup, and a repeated setup()
      // changes no native counter, so only the Dart guards can drop here.
      void activate() => activateMirror(state, lifecycleGen: 0);

      NetworkGateEvaluation gates(NetworkCaptureStartSnapshot start) =>
          state.evaluateGates(
            start: start,
            localTimingEnabled: true,
            localHeadersEnabled: true,
            localBodiesEnabled: true,
          );

      void expectTimingOnly(NetworkCaptureStartSnapshot start) {
        final result = gates(start);
        expect(result.allowRecord, isTrue);
        expect(result.allowHeaders, isFalse);
        expect(result.allowBodies, isFalse);
        expect(
          state.isBodyCopyStillAllowed(
            start: start,
            localTimingEnabled: true,
            localBodiesEnabled: true,
          ),
          isFalse,
        );
      }

      test('keeps its timing across the first setup()', () {
        final start = state.snapshotAtStart();
        state.onSetup(optOut: false, holdAfterClose: true);
        expectTimingOnly(start);
        activate();
        expectTimingOnly(start);
      });

      test('keeps its timing but not its payloads when native was set up first',
          () {
        activate();
        final start = state.snapshotAtStart();
        expect(gates(start).allowBodies, isTrue);

        state.onSetup(optOut: false, holdAfterClose: true);
        expectTimingOnly(start);
        activate();
        expectTimingOnly(start);
      });

      late int lastSetup;
      int setup({bool optOut = false}) =>
          lastSetup = state.onSetup(optOut: optOut, holdAfterClose: true);

      for (final (name, invalidate) in <(String, void Function())>[
        (
          'close() and setup()',
          () {
            state.onClose();
            setup();
          }
        ),
        (
          'close() and two setup() calls before the first settles',
          () {
            state.onClose();
            setup();
            setup();
          }
        ),
        (
          'close() and two setup() calls after the first settled',
          () {
            state.onClose();
            state.onSetupSettled(opSeq: setup());
            setup();
          }
        ),
        (
          'setup() with optOut, then setup() without',
          () {
            setup(optOut: true);
            setup();
          }
        ),
        (
          'setup() with optOut, then optIn()',
          () {
            setup(optOut: true);
            state.onOptIn();
          }
        ),
        (
          'a stored opt-out that native reports after setup(), then optIn()',
          () {
            setup();
            state.applyNativeState(isActive: false, optedOut: true);
            state.onOptIn();
          }
        ),
        (
          'a pending stopSessionRecording()',
          () {
            state.onManagedStopSessionRecording();
            setup();
          }
        ),
        (
          'a pending reset()',
          () {
            state.onReset();
            setup();
          }
        ),
        (
          'a pending optOut()',
          () {
            state.onOptOut();
            setup();
          }
        ),
        (
          'a pending optOut() and optIn()',
          () {
            state.onOptOut();
            state.onOptIn();
            setup();
          }
        ),
        (
          'setup() with optOut, then a native state that is not opted out',
          () {
            setup(optOut: true);
            state.applyNativeState(isActive: false, optedOut: false);
          }
        ),
        (
          'a repeated setup()',
          () {
            setup();
            setup();
          }
        ),
      ]) {
        for (final startedActive in [false, true]) {
          test(
              'is dropped after $name when it started '
              '${startedActive ? 'active' : 'before the first native state'}',
              () {
            if (startedActive) activate();
            final start = state.snapshotAtStart();
            invalidate();
            expect(gates(start).allowRecord, isFalse);
            state.onSetupSettled(opSeq: lastSetup);
            activate();
            expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
            expect(gates(start).allowRecord, isFalse);
          });
        }
      }

      test('is dropped when it started between close() and setup()', () {
        state.onClose();
        final start = state.snapshotAtStart();
        state.onSetupSettled(opSeq: setup());
        activate();
        expect(gates(start).allowRecord, isFalse);
      });

      test('is dropped when it started while opted out', () {
        state.onOptOut();
        final start = state.snapshotAtStart();
        setup();
        activate();
        expect(gates(start).allowRecord, isFalse);
      });
    });

    group('a setup() after close() that native has not settled', () {
      const inactive = PostHogNetworkReplayMirrorState.knownInactive;
      const unknown = PostHogNetworkReplayMirrorState.unknown;
      const active = PostHogNetworkReplayMirrorState.active;

      Map<Object?, Object?> nativeState({
        bool isActive = true,
        bool explicitlyStopped = false,
        bool optedOut = false,
        int lifecycle = 3,
      }) =>
          {
            'isActive': isActive,
            'explicitlyStopped': explicitlyStopped,
            'optedOut': optedOut,
            'replayActivationGeneration': 1,
            'stopGeneration': 1,
            'lifecycleGeneration': lifecycle,
            'remoteNetworkTiming': true,
          };

      int setupAfterClose() {
        activateMirror(state);
        state.onClose();
        return state.onSetup(optOut: false, holdAfterClose: true);
      }

      test('holds pushes until its own settle', () {
        final setup = setupAfterClose();
        state.applyNativeStateMap(nativeState());
        expect(state.mirrorState, unknown);
        expect(state.needsSetupReconcile(setup), isTrue);

        state.onSetupSettled(opSeq: setup, reconciledState: nativeState());
        expect(state.mirrorState, active);
        expect(state.needsSetupReconcile(setup), isFalse);
      });

      test('keeps the hold of a newer setup() when an older one settles', () {
        final first = setupAfterClose();
        final second = state.onSetup(optOut: false, holdAfterClose: true);

        state.onSetupSettled(opSeq: first, reconciledState: nativeState());
        state.applyNativeStateMap(nativeState());
        expect(state.mirrorState, unknown);

        state.onSetupSettled(
          opSeq: second,
          reconciledState: nativeState(lifecycle: 4),
        );
        expect(state.mirrorState, active);
        expect(state.nativeLifecycleGeneration, 4);
      });

      for (final (name, call, settle, whilePending, settled, reconciled) in <(
        String,
        int? Function(),
        void Function(int, Map<Object?, Object?>),
        PostHogNetworkReplayMirrorState,
        PostHogNetworkReplayMirrorState,
        Map<Object?, Object?>,
      )>[
        (
          'stopSessionRecording()',
          () => state.onManagedStopSessionRecording(),
          (seq, native) => state.onManagedStopSessionRecordingSettled(
              opSeq: seq, reconciledState: native),
          inactive,
          inactive,
          nativeState(isActive: false, explicitlyStopped: true),
        ),
        (
          'startSessionRecording()',
          () => state.onManagedStartSessionRecording(),
          (seq, native) => state.onManagedStartSessionRecordingSettled(
              opSeq: seq, reconciledState: native),
          unknown,
          active,
          nativeState(),
        ),
        (
          'optOut()',
          () => state.onOptOut(),
          (seq, native) =>
              state.onOptOutSettled(opSeq: seq, reconciledState: native),
          inactive,
          inactive,
          nativeState(isActive: false, optedOut: true, lifecycle: 4),
        ),
        (
          'reset()',
          () => state.onReset(),
          (seq, native) =>
              state.onResetSettled(opSeq: seq, reconciledState: native),
          unknown,
          active,
          nativeState(lifecycle: 4),
        ),
      ]) {
        test('leaves the state to a later $name', () {
          final setup = setupAfterClose();
          final later = call()!;

          state.onSetupSettled(opSeq: setup, reconciledState: nativeState());
          expect(state.mirrorState, whilePending);

          settle(later, reconciled);
          expect(state.mirrorState, settled);
          expect(state.optedOut, reconciled['optedOut']);
          expect(state.explicitlyStopped, reconciled['explicitlyStopped']);
        });
      }

      test('stays closed after a later close()', () {
        final setup = setupAfterClose();
        state.onClose();
        expect(state.needsSetupReconcile(setup), isFalse);

        state.onSetupSettled(opSeq: setup, reconciledState: nativeState());
        state.applyNativeStateMap(nativeState());
        expect(state.mirrorState, unknown);
      });

      test('does not hold pushes without a settle call or a close()', () {
        activateMirror(state);
        state.onClose();
        state.onSetup(optOut: false);
        state.applyNativeStateMap(nativeState());
        expect(state.mirrorState, active);

        state.onSetup(optOut: false, holdAfterClose: true);
        state.applyNativeStateMap(nativeState());
        expect(state.mirrorState, active);
      });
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

    group('an emitted record that is not handed over yet', () {
      late List<Completer<void>> handovers;
      late PostHogNetworkCaptureQueue testQueue;
      late _FakeNetworkBodyWorker fakeWorker;

      setUp(() {
        handovers = [];
        fakeWorker = _FakeNetworkBodyWorker();
        testQueue = PostHogNetworkCaptureQueue(
          state: state,
          maxPendingRecords: 3,
          maxPendingBodyBytes: 10,
          workerOffloadThresholdBytes: 9,
          bodyWorker: fakeWorker,
        );
        addTearDown(testQueue.clear);
      });

      const headers = {
        'accept': ['*/*'],
      };

      bool enqueue({
        String? body,
        Map<String, List<String>>? requestHeaders,
        Map<String, List<String>>? responseHeaders,
        PostHogConfig? config,
      }) =>
          testQueue.enqueue(
            makeItem(
              snapshot: state.snapshotAtStart(),
              configProvider: () => config ?? makeConfig(),
              rawRequestHeaders: requestHeaders,
              rawResponseHeaders: responseHeaders,
              responseBody:
                  body == null ? null : CapturedBodyPayload.text(body),
              emitter: (_, __) {
                handovers.add(Completer<void>());
                return handovers.last.future;
              },
            ),
          );

      test('keeps its bytes but not its record in the limits', () async {
        expect(enqueue(body: 'a' * 6), isTrue);
        await drainQueue(testQueue);
        expect(handovers, hasLength(1));
        expect(testQueue.pendingRecordCount, 0);
        expect(testQueue.pendingBodyBytes, 0);

        expect(enqueue(body: 'a' * 5), isFalse);
        expect(enqueue(body: 'a' * 4), isTrue);
        await drainQueue(testQueue);
        expect(handovers, hasLength(2));

        handovers.first.complete();
        await pumpEventQueue();
        expect(enqueue(body: 'a' * 7), isFalse);
        expect(enqueue(body: 'a' * 6), isTrue);
      });

      test('leaves the record limit to the records still in the queue',
          () async {
        for (var i = 0; i < 5; i++) {
          expect(enqueue(body: 'a'), isTrue);
          await drainQueue(testQueue);
        }
        expect(handovers, hasLength(5));

        for (var i = 0; i < 3; i++) {
          expect(enqueue(), isTrue);
        }
        expect(enqueue(), isFalse);
      });

      for (final (name, send) in [
        ('request', () => enqueue(requestHeaders: headers)),
        ('response', () => enqueue(responseHeaders: headers)),
      ]) {
        test('counts the names and values of its $name headers', () async {
          expect(send(), isTrue);
          await drainQueue(testQueue);

          expect(enqueue(body: 'aa'), isFalse);
          expect(enqueue(body: 'a'), isTrue);
        });
      }

      test('counts headers in UTF-8 bytes', () async {
        expect(
          enqueue(requestHeaders: {
            'é': ['ééé'],
          }),
          isTrue,
        );
        await drainQueue(testQueue);

        expect(enqueue(body: 'aaa'), isFalse);
        expect(enqueue(body: 'aa'), isTrue);
      });

      test('with only headers is accepted past 32 records at default limits',
          () async {
        testQueue = PostHogNetworkCaptureQueue(state: state);
        addTearDown(testQueue.clear);
        for (var i = 0; i < 40; i++) {
          expect(enqueue(requestHeaders: headers), isTrue);
          await drainQueue(testQueue);
        }
        expect(handovers, hasLength(40));
      });

      test('does not count when the mask removed its headers and body',
          () async {
        final config = makeConfig(
          maskCallback: (request) => request
            ..requestHeaders = {}
            ..responseHeaders = null
            ..responseBody = null,
        );
        for (var i = 0; i < 4; i++) {
          expect(
            enqueue(
              body: 'a' * 8,
              requestHeaders: headers,
              responseHeaders: headers,
              config: config,
            ),
            isTrue,
          );
          await drainQueue(testQueue);
        }
        expect(handovers, hasLength(4));
      });

      group('counts the bytes that it still holds', () {
        setUp(() {
          testQueue = PostHogNetworkCaptureQueue(
            state: state,
            maxPendingBodyBytes: 1000,
            bodyWorker: fakeWorker,
          );
          addTearDown(testQueue.clear);
        });

        test('when the scrubber replaced the body', () async {
          expect(enqueue(body: 'token'.padRight(900)), isTrue);
          await drainQueue(testQueue);

          expect(enqueue(body: 'a' * 200), isTrue);
        });

        test('when the mask removed the body but not the headers', () async {
          final config = makeConfig(
            maskCallback: (request) => request..responseBody = null,
          );
          expect(
            enqueue(body: 'a' * 900, requestHeaders: headers, config: config),
            isTrue,
          );
          await drainQueue(testQueue);

          expect(enqueue(body: 'a' * 992), isFalse);
          expect(enqueue(body: 'a' * 991), isTrue);
        });

        test('when the mask made the bodies larger', () async {
          final config = makeConfig(
            maskCallback: (request) => request
              ..requestBody = 'é' * 200
              ..responseBody = 'é' * 250,
          );
          expect(enqueue(body: 'a', config: config), isTrue);
          await drainQueue(testQueue);

          expect(enqueue(body: 'a' * 101), isFalse);
          expect(enqueue(body: 'a' * 100), isTrue);
          testQueue.clear();
        });

        test('and frees the same number', () async {
          expect(enqueue(body: 'token'.padRight(900)), isTrue);
          await drainQueue(testQueue);
          handovers.single.complete();
          await pumpEventQueue();

          expect(enqueue(body: 'a' * 1000), isTrue);
          expect(enqueue(body: 'a'), isFalse);
        });
      });

      test('frees its place when the handover fails', () async {
        expect(enqueue(body: 'a' * 8), isTrue);
        await drainQueue(testQueue);
        expect(enqueue(body: 'a' * 8), isFalse);

        handovers.single.completeError(StateError('boom'));
        await pumpEventQueue();
        expect(enqueue(body: 'a' * 8), isTrue);
      });

      test('counts after the worker processed its body', () async {
        expect(enqueue(body: 'a' * 9), isTrue);
        await Future<void>.delayed(Duration.zero);
        fakeWorker.requests.single.completer.complete((
          requestText: null,
          requestIsPlaceholder: false,
          responseText: 'a' * 9,
          responseIsPlaceholder: false,
          scrubbed: true,
        ));
        await drainQueue(testQueue);
        expect(handovers, hasLength(1));
        expect(enqueue(body: 'aa'), isFalse);

        handovers.single.complete();
        await pumpEventQueue();
        expect(enqueue(body: 'aa'), isTrue);
      });

      test('is forgotten by clear(), and so is its late completion', () async {
        for (var i = 0; i < 3; i++) {
          enqueue(body: 'aaa');
        }
        await drainQueue(testQueue);
        final old = [...handovers];
        testQueue.clear();
        for (var i = 0; i < 3; i++) {
          expect(enqueue(body: 'aaa'), isTrue);
        }
        await drainQueue(testQueue);

        for (final handover in old) {
          handover.complete();
        }
        await pumpEventQueue();
        expect(enqueue(body: 'aa'), isFalse);

        handovers.last.complete();
        await pumpEventQueue();
        expect(enqueue(body: 'aaaaa'), isFalse);
        expect(enqueue(body: 'aaaa'), isTrue);
      });
    });

    test(
        'logs overflow drop at most once per session without record contents and resets on clear/resetCallbackErrorLog',
        () async {
      final logs = <String>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();
      final oneMb = Uint8List(1000000)..fillRange(0, 1000000, 0x61);

      await runZoned(
        () async {
          for (var i = 0; i < 32; i++) {
            expect(
              queue.enqueue(
                makeItem(
                  url: 'https://example.com/fill/$i',
                  snapshot: snapshot,
                  configProvider: () => config,
                  emitter: (_, __) {},
                ),
              ),
              isTrue,
            );
          }

          // Multiple overflows must emit at most one log line and never leak
          // record contents.
          expect(
            queue.enqueue(
              makeItem(
                url: 'https://example.com/secret-overflow-1',
                snapshot: snapshot,
                configProvider: () => config,
                responseBody:
                    const CapturedBodyPayload.text('secret-overflow-body-1'),
                emitter: (_, __) {},
              ),
            ),
            isFalse,
          );
          expect(
            queue.enqueue(
              makeItem(
                url: 'https://example.com/secret-overflow-2',
                snapshot: snapshot,
                configProvider: () => config,
                responseBody:
                    const CapturedBodyPayload.text('secret-overflow-body-2'),
                emitter: (_, __) {},
              ),
            ),
            isFalse,
          );
          expect(logs, hasLength(1));
          expect(
            logs.single,
            '[PostHog] Network capture queue full; dropping captured network request.',
          );
          expect(logs.single, isNot(contains('secret-overflow')));

          queue.resetCallbackErrorLog();
          expect(
            queue.enqueue(
              makeItem(
                url: 'https://example.com/secret-overflow-3',
                snapshot: snapshot,
                configProvider: () => config,
                emitter: (_, __) {},
              ),
            ),
            isFalse,
          );
          expect(logs, hasLength(2));

          queue.clear();
          for (var i = 0; i < 16; i++) {
            expect(
              queue.enqueue(
                makeItem(
                  url: 'https://example.com/byte-fill/$i',
                  snapshot: snapshot,
                  configProvider: () => config,
                  responseBody: CapturedBodyPayload.bytes(oneMb),
                  emitter: (_, __) {},
                ),
              ),
              isTrue,
            );
          }
          expect(
            queue.enqueue(
              makeItem(
                url: 'https://example.com/secret-byte-overflow',
                snapshot: snapshot,
                configProvider: () => config,
                responseBody: CapturedBodyPayload.bytes(oneMb),
                emitter: (_, __) {},
              ),
            ),
            isFalse,
          );
          expect(logs, hasLength(3));
        },
        zoneSpecification: ZoneSpecification(
          print: (_, __, ___, line) => logs.add(line),
        ),
      );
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
          snapshot: state.snapshotAtStart(),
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

    test('headers turned off during the callback are stripped', () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      Map<String, String>? seenRequestHeaders;
      Map<String, String>? seenResponseHeaders;
      final config = makeConfig(
        maskCallback: (request) {
          seenRequestHeaders = request.requestHeaders;
          seenResponseHeaders = request.responseHeaders;
          activateMirror(state, remoteHeaders: false);
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          snapshot: state.snapshotAtStart(),
          configProvider: () => config,
          rawRequestHeaders: const {
            'Accept': ['application/json'],
          },
          rawResponseHeaders: const {
            'X-Test': ['1'],
          },
          requestBody: const CapturedBodyPayload.text('req-body'),
          responseBody: const CapturedBodyPayload.text('res-body'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await drainQueue(queue);

      expect(seenRequestHeaders, {'accept': 'application/json'});
      expect(seenResponseHeaders, {'x-test': '1'});
      expect(emitted, hasLength(1));
      expect(emitted.single.requestHeaders, isNull);
      expect(emitted.single.responseHeaders, isNull);
      expect(emitted.single.requestBody, 'req-body');
      expect(emitted.single.responseBody, 'res-body');
    });

    test('the callback sees bodies but no headers when only bodies are on',
        () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      final seen = <(Object?, Object?, Object?, Object?)>[];
      final config = makeConfig(
        headers: false,
        maskCallback: (request) {
          seen.add((
            request.requestHeaders,
            request.responseHeaders,
            request.requestBody,
            request.responseBody,
          ));
          return request;
        },
      );
      queue.enqueue(
        makeItem(
          snapshot: state.snapshotAtStart(),
          configProvider: () => config,
          rawRequestHeaders: const {
            'Accept': ['application/json'],
          },
          rawResponseHeaders: const {
            'X-Test': ['1'],
          },
          requestBody: const CapturedBodyPayload.text('req-body'),
          responseBody: const CapturedBodyPayload.text('res-body'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await drainQueue(queue);

      expect(seen, [(null, null, 'req-body', 'res-body')]);
      expect(emitted.single.requestHeaders, isNull);
      expect(emitted.single.responseHeaders, isNull);
      expect(emitted.single.requestBody, 'req-body');
      expect(emitted.single.responseBody, 'res-body');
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
      final stopSeq1 = state.onManagedStopSessionRecording();
      state.onManagedStopSessionRecordingSettled(opSeq: stopSeq1);
      final startSeq1 = state.onManagedStartSessionRecording();
      state.onManagedStartSessionRecordingSettled(opSeq: startSeq1);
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
          final stopSeq2 = state.onManagedStopSessionRecording();
          state.onManagedStopSessionRecordingSettled(opSeq: stopSeq2);
          final startSeq2 = state.onManagedStartSessionRecording();
          state.onManagedStartSessionRecordingSettled(opSeq: startSeq2);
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

    test(
        'offloads >= 16 KB Uint8List decode and default scrub, preserves placeholders, and keeps FIFO order',
        () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();
      final padding = 'x' * defaultWorkerOffloadThresholdBytes;

      final keywordBody = Uint8List.fromList(
        utf8.encode('{"pad":"$padding","password":"secret"}'),
      );
      final cardBody = Uint8List.fromList(
        utf8.encode('{"pad":"$padding","card":"4111-1111-1111-1111"}'),
      );
      final ssnBody = Uint8List.fromList(
        utf8.encode('{"pad":"$padding","ssn":"123-45-6789"}'),
      );
      final badControlBody = Uint8List(defaultWorkerOffloadThresholdBytes)
        ..fillRange(0, defaultWorkerOffloadThresholdBytes, 0x61)
        ..[10] = 0x00;

      queue.enqueue(
        makeItem(
          url: 'https://example.com/1-keyword',
          snapshot: snapshot,
          configProvider: () => config,
          requestBody:
              const CapturedBodyPayload.placeholder(bodyTooLargeMarker),
          responseBody: CapturedBodyPayload.bytes(keywordBody),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/2-small',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: const CapturedBodyPayload.text('{"ok":true}'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/3-card',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(cardBody),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/4-ssn',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(ssnBody),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/5-control',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(badControlBody),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      queue.enqueue(
        makeItem(
          url: 'https://example.com/6-request-keyword',
          snapshot: snapshot,
          configProvider: () => config,
          requestBody: CapturedBodyPayload.bytes(keywordBody),
          emitter: (r, _) => emitted.add(r),
        ),
      );

      await drainQueue(queue);

      expect(emitted.map((r) => r.url).toList(), [
        'https://example.com/1-keyword',
        'https://example.com/2-small',
        'https://example.com/3-card',
        'https://example.com/4-ssn',
        'https://example.com/5-control',
        'https://example.com/6-request-keyword',
      ]);
      expect(emitted[0].requestBody, bodyTooLargeMarker);
      expect(
        emitted[0].responseBody,
        '[SessionRecording] Response body redacted as might contain: password',
      );
      expect(emitted[1].responseBody, '{"ok":true}');
      expect(
        emitted[2].responseBody,
        '[SessionRecording] Response body redacted',
      );
      expect(
        emitted[3].responseBody,
        '[SessionRecording] Response body redacted',
      );
      expect(emitted[4].responseBody, isNull);
      expect(
        emitted[5].requestBody,
        '[SessionRecording] Request body redacted as might contain: password',
      );
    });

    test('the worker does not scrub a marker that holds a keyword', () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      final snapshot = state.snapshotAtStart();
      const marker = CapturedBodyPayload.placeholder(
        'auth.segment.io is in deny list',
      );
      final large = CapturedBodyPayload.bytes(
        Uint8List.fromList(
          utf8.encode('a' * defaultWorkerOffloadThresholdBytes),
        ),
      );

      for (final (request, response) in [(marker, large), (large, marker)]) {
        queue.enqueue(
          makeItem(
            snapshot: snapshot,
            configProvider: makeConfig,
            requestBody: request,
            responseBody: response,
            emitter: (r, _) => emitted.add(r),
          ),
        );
      }
      await drainQueue(queue);

      expect(emitted[0].requestBody, marker.text);
      expect(emitted[1].responseBody, marker.text);
    });

    for (final (name, padding) in [
      ('on the main isolate', ''),
      ('in the worker', 'a' * defaultWorkerOffloadThresholdBytes),
    ]) {
      test('decodes bodies with their declared charset $name', () async {
        final emitted = <PostHogCapturedNetworkRequest>[];
        CapturedBodyPayload latin1Body(String text) =>
            CapturedBodyPayload.bytes(
              Uint8List.fromList(latin1.encode(text)),
              charset: 'iso-8859-1',
            );
        queue.enqueue(
          makeItem(
            snapshot: state.snapshotAtStart(),
            configProvider: makeConfig,
            requestBody: latin1Body('${padding}thé'),
            responseBody: latin1Body('${padding}café'),
            emitter: (r, _) => emitted.add(r),
          ),
        );
        await drainQueue(queue);

        expect(emitted.single.requestBody, '${padding}thé');
        expect(emitted.single.responseBody, '${padding}café');
      });
    }

    test(
        'offloads >= 16 KB body with maskCapturedNetworkRequest without default scrubbing',
        () async {
      final emitted = <PostHogCapturedNetworkRequest>[];
      String? seenBody;
      final padding = 'z' * defaultWorkerOffloadThresholdBytes;
      final rawJson = '{"pad":"$padding","password":"secret"}';
      final config = makeConfig(
        maskCallback: (request) {
          seenBody = request.responseBody;
          request.responseBody = '{"masked":true}';
          return request;
        },
      );
      final snapshot = state.snapshotAtStart();

      queue.enqueue(
        makeItem(
          url: 'https://example.com/large-callback',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(
            Uint8List.fromList(utf8.encode(rawJson)),
          ),
          emitter: (r, _) => emitted.add(r),
        ),
      );

      await drainQueue(queue);

      expect(seenBody, rawJson);
      expect(emitted, hasLength(1));
      expect(emitted.single.responseBody, '{"masked":true}');
    });

    test('counts in-flight offloaded item toward 32-record and 16 MB caps',
        () async {
      final fakeWorker = _FakeNetworkBodyWorker();
      final testQueue = PostHogNetworkCaptureQueue(
        state: state,
        bodyWorker: fakeWorker,
      );
      addTearDown(testQueue.clear);

      final config = makeConfig();
      final snapshot = state.snapshotAtStart();
      final oneMb = Uint8List(1000000)..fillRange(0, 1000000, 0x61);

      // Part 1: 32-record cap while item 0 is awaiting worker.
      expect(
        testQueue.enqueue(
          makeItem(
            url: 'https://example.com/cap-0',
            snapshot: snapshot,
            configProvider: () => config,
            responseBody: CapturedBodyPayload.bytes(oneMb),
            emitter: (_, __) {},
          ),
        ),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(fakeWorker.requests, hasLength(1));
      expect(testQueue.pendingRecordCount, 1);
      expect(testQueue.pendingBodyBytes, 1000000);

      for (var i = 1; i < 16; i++) {
        expect(
          testQueue.enqueue(
            makeItem(
              url: 'https://example.com/cap-byte-$i',
              snapshot: snapshot,
              configProvider: () => config,
              responseBody: CapturedBodyPayload.bytes(oneMb),
              emitter: (_, __) {},
            ),
          ),
          isTrue,
        );
      }
      expect(testQueue.pendingBodyBytes, 16000000);
      expect(
        testQueue.enqueue(
          makeItem(
            url: 'https://example.com/cap-byte-overflow',
            snapshot: snapshot,
            configProvider: () => config,
            responseBody: CapturedBodyPayload.bytes(oneMb),
            emitter: (_, __) {},
          ),
        ),
        isFalse,
      );

      // Fill remaining 16 record slots with empty-body items.
      for (var i = 16; i < 32; i++) {
        expect(
          testQueue.enqueue(
            makeItem(
              url: 'https://example.com/cap-rec-$i',
              snapshot: snapshot,
              configProvider: () => config,
              emitter: (_, __) {},
            ),
          ),
          isTrue,
        );
      }
      expect(testQueue.pendingRecordCount, 32);
      expect(
        testQueue.enqueue(
          makeItem(
            url: 'https://example.com/cap-rec-overflow',
            snapshot: snapshot,
            configProvider: () => config,
            emitter: (_, __) {},
          ),
        ),
        isFalse,
      );

      testQueue.clear();
      expect(testQueue.pendingRecordCount, 0);
      expect(testQueue.pendingBodyBytes, 0);
      expect(fakeWorker.disposeCalls, 1);
    });

    test(
        're-checks lifecycle, consent, remote body flag, and callback changes after worker returns',
        () async {
      final largeBytes = Uint8List.fromList(
        utf8.encode(
            '{"pad":"${'a' * defaultWorkerOffloadThresholdBytes}","password":"secret"}'),
      );

      Future<
          ({
            List<PostHogCapturedNetworkRequest> emitted,
            int callbackCalls,
            String? seenInCallback,
          })> runCase({
        required bool initialCallback,
        required void Function(PostHogConfig config) mutateMidFlight,
        bool workerScrubbedResult = true,
        String? workerResponseText,
      }) async {
        state.resetForTesting();
        activateMirror(state);
        final fakeWorker = _FakeNetworkBodyWorker();
        final testQueue = PostHogNetworkCaptureQueue(
          state: state,
          bodyWorker: fakeWorker,
        );
        final emitted = <PostHogCapturedNetworkRequest>[];
        var callbackCalls = 0;
        String? seenInCallback;
        final config = makeConfig(
          maskCallback: initialCallback
              ? (req) {
                  callbackCalls++;
                  seenInCallback = req.responseBody;
                  return req;
                }
              : null,
        );
        final snapshot = state.snapshotAtStart();

        testQueue.enqueue(
          makeItem(
            url: 'https://example.com/midflight',
            snapshot: snapshot,
            configProvider: () => config,
            requestBody: CapturedBodyPayload.bytes(largeBytes),
            responseBody: CapturedBodyPayload.bytes(largeBytes),
            emitter: (r, _) => emitted.add(r),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(fakeWorker.requests, hasLength(1));
        expect(fakeWorker.requests.single.scrub, !initialCallback);

        mutateMidFlight(config);
        fakeWorker.requests.single.completer.complete((
          requestText: workerScrubbedResult
              ? '[SessionRecording] Request body redacted as might contain: password'
              : utf8.decode(largeBytes),
          requestIsPlaceholder: false,
          responseText: workerResponseText ??
              (workerScrubbedResult
                  ? '[SessionRecording] Response body redacted as might contain: password'
                  : utf8.decode(largeBytes)),
          responseIsPlaceholder: false,
          scrubbed: workerScrubbedResult,
        ));
        await drainQueue(testQueue);
        testQueue.clear();
        return (
          emitted: emitted,
          callbackCalls: callbackCalls,
          seenInCallback: seenInCallback,
        );
      }

      // stopSessionRecording() while worker in flight.
      final stopRes = await runCase(
        initialCallback: true,
        workerScrubbedResult: false,
        mutateMidFlight: (_) => state.onManagedStopSessionRecording(),
      );
      expect(stopRes.callbackCalls, 0);
      expect(stopRes.emitted, isEmpty);

      // optOut() while worker in flight.
      final optOutRes = await runCase(
        initialCallback: true,
        workerScrubbedResult: false,
        mutateMidFlight: (_) => state.onOptOut(),
      );
      expect(optOutRes.callbackCalls, 0);
      expect(optOutRes.emitted, isEmpty);

      // reset() while worker in flight.
      final resetRes = await runCase(
        initialCallback: true,
        workerScrubbedResult: false,
        mutateMidFlight: (_) => state.onReset(),
      );
      expect(resetRes.callbackCalls, 0);
      expect(resetRes.emitted, isEmpty);

      // remoteNetworkBodies = false while worker in flight.
      final remoteBodyOffRes = await runCase(
        initialCallback: true,
        workerScrubbedResult: false,
        mutateMidFlight: (_) => state.applyNativeState(
          isActive: true,
          replayActivationGeneration: 1,
          stopGeneration: 0,
          lifecycleGeneration: 1,
          remoteNetworkTiming: true,
          remoteNetworkHeaders: true,
          remoteNetworkBodies: false,
        ),
      );
      expect(remoteBodyOffRes.callbackCalls, 1);
      expect(remoteBodyOffRes.seenInCallback, isNull);
      expect(remoteBodyOffRes.emitted, hasLength(1));
      expect(remoteBodyOffRes.emitted.single.requestBody, isNull);
      expect(remoteBodyOffRes.emitted.single.responseBody, isNull);

      // Callback removed while worker in flight: must still default-scrub.
      final callbackRemovedRes = await runCase(
        initialCallback: true,
        workerScrubbedResult: false,
        mutateMidFlight: (config) {
          config.sessionReplayConfig.maskCapturedNetworkRequest = null;
        },
      );
      expect(callbackRemovedRes.callbackCalls, 0);
      expect(callbackRemovedRes.emitted, hasLength(1));
      expect(
        callbackRemovedRes.emitted.single.requestBody,
        '[SessionRecording] Request body redacted as might contain: password',
      );
      expect(
        callbackRemovedRes.emitted.single.responseBody,
        '[SessionRecording] Response body redacted as might contain: password',
      );

      // Callback attached while worker in flight: must receive un-scrubbed body.
      String? attachedSeen;
      String? attachedSeenRequest;
      final callbackAddedRes = await runCase(
        initialCallback: false,
        workerScrubbedResult: true,
        mutateMidFlight: (config) {
          config.sessionReplayConfig.maskCapturedNetworkRequest = (req) {
            attachedSeen = req.responseBody;
            attachedSeenRequest = req.requestBody;
            return req;
          };
        },
      );
      expect(attachedSeen, utf8.decode(largeBytes));
      expect(attachedSeenRequest, utf8.decode(largeBytes));
      expect(callbackAddedRes.emitted, hasLength(1));

      // clear() while worker in flight drops stale item and does not clobber a
      // newly enqueued item.
      state.resetForTesting();
      activateMirror(state);
      final fakeWorker = _FakeNetworkBodyWorker();
      final testQueue = PostHogNetworkCaptureQueue(
        state: state,
        bodyWorker: fakeWorker,
      );
      addTearDown(testQueue.clear);
      final emitted = <String>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();

      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/stale',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(largeBytes),
          emitter: (r, _) => emitted.add(r.url),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final staleCompleter = fakeWorker.requests.single.completer;

      testQueue.clear();
      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/fresh',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: CapturedBodyPayload.bytes(largeBytes),
          emitter: (r, _) => emitted.add(r.url),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(fakeWorker.requests, hasLength(2));

      staleCompleter.complete((
        requestText: null,
        requestIsPlaceholder: false,
        responseText: 'stale',
        responseIsPlaceholder: false,
        scrubbed: true,
      ));
      await Future<void>.delayed(Duration.zero);
      expect(testQueue.pendingRecordCount, 1);

      fakeWorker.requests[1].completer.complete((
        requestText: null,
        requestIsPlaceholder: false,
        responseText: 'fresh',
        responseIsPlaceholder: false,
        scrubbed: true,
      ));
      await drainQueue(testQueue);
      expect(emitted, ['https://example.com/fresh']);
    });

    test(
        'worker failure does not hang queue and continues draining subsequent items',
        () async {
      final fakeWorker = _FakeNetworkBodyWorker();
      final testQueue = PostHogNetworkCaptureQueue(
        state: state,
        bodyWorker: fakeWorker,
      );
      addTearDown(testQueue.clear);

      final emitted = <PostHogCapturedNetworkRequest>[];
      final config = makeConfig();
      final snapshot = state.snapshotAtStart();
      final largeBytes = Uint8List(defaultWorkerOffloadThresholdBytes)
        ..fillRange(0, defaultWorkerOffloadThresholdBytes, 0x61);

      // Item 1: async worker failure.
      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/fail-async',
          statusCode: 201,
          snapshot: snapshot,
          configProvider: () => config,
          rawRequestHeaders: {
            'Authorization': ['Bearer secret'],
            'X-Trace': ['async-1'],
          },
          rawResponseHeaders: {
            'Set-Cookie': ['sid=1'],
            'Content-Type': ['application/json'],
          },
          requestBody: const CapturedBodyPayload.placeholder(
            bodyTooLargeMarker,
          ),
          responseBody: CapturedBodyPayload.bytes(largeBytes),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      // Item 2: small item right after.
      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/after-async-fail',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: const CapturedBodyPayload.text('ok'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      fakeWorker.requests.single.completer.completeError(StateError('boom'));
      await drainQueue(testQueue);

      expect(testQueue.pendingRecordCount, 0);
      expect(testQueue.pendingBodyBytes, 0);
      expect(
        emitted.map((r) => r.url).toList(),
        [
          'https://example.com/fail-async',
          'https://example.com/after-async-fail',
        ],
      );
      final asyncFailed = emitted[0];
      expect(asyncFailed.statusCode, 201);
      expect(asyncFailed.requestHeaders, {
        'authorization': 'redacted',
        'x-trace': 'async-1',
      });
      expect(asyncFailed.responseHeaders, {
        'set-cookie': 'redacted',
        'content-type': 'application/json',
      });
      expect(asyncFailed.requestBody, bodyTooLargeMarker);
      expect(asyncFailed.responseBody, isNull);

      // Item 3: synchronous worker throw.
      fakeWorker.throwSync = true;
      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/fail-sync',
          statusCode: 502,
          snapshot: snapshot,
          configProvider: () => config,
          rawRequestHeaders: {
            'Authorization': ['Bearer secret-2'],
            'X-Trace': ['sync-1'],
          },
          rawResponseHeaders: {
            'Set-Cookie': ['sid=2'],
            'Content-Type': ['application/json'],
          },
          requestBody: const CapturedBodyPayload.placeholder(
            bodyTooLargeMarker,
          ),
          responseBody: CapturedBodyPayload.bytes(largeBytes),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      testQueue.enqueue(
        makeItem(
          url: 'https://example.com/after-sync-fail',
          snapshot: snapshot,
          configProvider: () => config,
          responseBody: const CapturedBodyPayload.text('ok2'),
          emitter: (r, _) => emitted.add(r),
        ),
      );
      await drainQueue(testQueue);

      expect(testQueue.pendingRecordCount, 0);
      expect(testQueue.pendingBodyBytes, 0);
      expect(
        emitted.map((r) => r.url).toList(),
        [
          'https://example.com/fail-async',
          'https://example.com/after-async-fail',
          'https://example.com/fail-sync',
          'https://example.com/after-sync-fail',
        ],
      );
      final syncFailed = emitted[2];
      expect(syncFailed.statusCode, 502);
      expect(syncFailed.requestHeaders, {
        'authorization': 'redacted',
        'x-trace': 'sync-1',
      });
      expect(syncFailed.responseHeaders, {
        'set-cookie': 'redacted',
        'content-type': 'application/json',
      });
      expect(syncFailed.requestBody, bodyTooLargeMarker);
      expect(syncFailed.responseBody, isNull);
    });

    test('real NetworkBodyWorker can be disposed mid-flight and reused',
        () async {
      final worker = NetworkBodyWorker();
      addTearDown(worker.dispose);

      final bytes = Uint8List.fromList(
        utf8.encode('hello ${'w' * defaultWorkerOffloadThresholdBytes}'),
      );
      final cancelled = worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(bytes),
        scrub: true,
      );
      worker.dispose();
      await expectLater(cancelled, throwsA(isA<StateError>()));

      final result = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(bytes),
        scrub: true,
      );
      expect(result.scrubbed, isTrue);
      expect(result.responseText, utf8.decode(bytes));
    });

    test(
        'NetworkBodyWorker shuts down after idleTimeout and respawns cleanly on next process',
        () async {
      final worker = NetworkBodyWorker(
        idleTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(worker.dispose);

      final firstBytes = Uint8List.fromList(
        utf8.encode('{"password":"secret","pad":"${'a' * 1024}"}'),
      );
      final firstResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(firstBytes),
        scrub: true,
      );
      expect(firstResult.scrubbed, isTrue);
      expect(
        firstResult.responseText,
        '[SessionRecording] Response body redacted as might contain: password',
      );
      expect(worker.isActiveForTesting, isTrue);

      for (var i = 0; i < 100 && worker.isActiveForTesting; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(worker.isActiveForTesting, isFalse);

      final secondBytes = Uint8List.fromList(
        utf8.encode('respawned ${'b' * 1024}'),
      );
      final secondResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(secondBytes),
        scrub: true,
      );
      expect(worker.isActiveForTesting, isTrue);
      expect(secondResult.scrubbed, isTrue);
      expect(secondResult.responseText, utf8.decode(secondBytes));
    });

    test(
        'NetworkBodyWorker recovers from unexpected isolate exit and respawns cleanly',
        () async {
      final worker = NetworkBodyWorker();
      addTearDown(worker.dispose);

      final firstBytes = Uint8List.fromList(
        utf8.encode('first ${'a' * 1024}'),
      );
      final firstResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(firstBytes),
        scrub: true,
      );
      expect(firstResult.scrubbed, isTrue);
      expect(firstResult.responseText, utf8.decode(firstBytes));
      expect(worker.isActiveForTesting, isTrue);

      worker.killIsolateForTesting();
      for (var i = 0; i < 100 && worker.isActiveForTesting; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(worker.isActiveForTesting, isFalse);

      final secondBytes = Uint8List.fromList(
        utf8.encode('recovered ${'b' * 1024}'),
      );
      final secondResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(secondBytes),
        scrub: true,
      );
      expect(worker.isActiveForTesting, isTrue);
      expect(secondResult.scrubbed, isTrue);
      expect(secondResult.responseText, utf8.decode(secondBytes));
    });

    test('NetworkBodyWorker keeps running across a slow frame past idleTimeout',
        () async {
      final worker = NetworkBodyWorker(
        idleTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(worker.dispose);

      final firstBytes = Uint8List.fromList(
        utf8.encode('first ${'a' * defaultWorkerOffloadThresholdBytes}'),
      );
      final firstResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(firstBytes),
        scrub: true,
      );
      expect(firstResult.responseText, utf8.decode(firstBytes));
      final firstIsolate = worker.isolateForTesting;
      expect(firstIsolate, isNotNull);

      // Simulate a slow UI frame blocking the parent event loop past 50ms.
      final stopwatch = Stopwatch()..start();
      while (stopwatch.elapsedMilliseconds < 65) {
        // Busy-wait intentionally to block Dart timers on this isolate.
      }

      final secondBytes = Uint8List.fromList(
        utf8.encode('second ${'b' * defaultWorkerOffloadThresholdBytes}'),
      );
      final secondResult = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(secondBytes),
        scrub: true,
      );
      expect(secondResult.scrubbed, isTrue);
      expect(secondResult.responseText, utf8.decode(secondBytes));
      expect(worker.isolateForTesting, same(firstIsolate));
    });

    test(
        'NetworkBodyWorker retries once on unexpected exit before returning body',
        () async {
      final worker = NetworkBodyWorker();
      addTearDown(worker.dispose);

      var attempts = 0;
      worker.onSpawnForTesting = () {
        attempts++;
        if (attempts == 1) {
          worker.triggerUnexpectedExitForTesting();
        }
      };

      final bytes = Uint8List.fromList(
        utf8.encode('retried ${'r' * defaultWorkerOffloadThresholdBytes}'),
      );
      final result = await worker.process(
        requestBody: null,
        responseBody: CapturedBodyPayload.bytes(bytes),
        scrub: true,
      );
      expect(attempts, 2);
      expect(result.scrubbed, isTrue);
      expect(result.responseText, utf8.decode(bytes));
    });

    test('NetworkBodyWorker stops after one retry when unexpected exit repeats',
        () async {
      final worker = NetworkBodyWorker();
      addTearDown(worker.dispose);

      var attempts = 0;
      worker.onSpawnForTesting = () {
        attempts++;
        worker.triggerUnexpectedExitForTesting();
      };

      final bytes = Uint8List.fromList(
        utf8.encode('repeat ${'x' * defaultWorkerOffloadThresholdBytes}'),
      );
      await expectLater(
        worker.process(
          requestBody: null,
          responseBody: CapturedBodyPayload.bytes(bytes),
          scrub: true,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'NetworkBodyWorker isolate exited unexpectedly',
          ),
        ),
      );
      expect(attempts, 2);
      expect(worker.isActiveForTesting, isFalse);
    });

    test('NetworkBodyWorker does not retry unexpected exit after dispose',
        () async {
      final worker = NetworkBodyWorker();
      addTearDown(worker.dispose);

      var attempts = 0;
      worker.onSpawnForTesting = () {
        attempts++;
        worker.triggerUnexpectedExitForTesting();
        worker.dispose();
      };

      final bytes = Uint8List.fromList(
        utf8.encode('disposed ${'d' * defaultWorkerOffloadThresholdBytes}'),
      );
      await expectLater(
        worker.process(
          requestBody: null,
          responseBody: CapturedBodyPayload.bytes(bytes),
          scrub: true,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'NetworkBodyWorker isolate exited unexpectedly',
          ),
        ),
      );
      expect(attempts, 1);
      expect(worker.isActiveForTesting, isFalse);
    });

    test(
        'NetworkBodyWorker terminates immediately when parent isolate exits cleanly',
        () async {
      final reportPort = ReceivePort();
      final workerExitedPort = ReceivePort();
      final parentIsolate = await Isolate.spawn<SendPort>(
        _parentIsolateWithLongLivedWorker,
        reportPort.sendPort,
      );
      addTearDown(() {
        reportPort.close();
        workerExitedPort.close();
        parentIsolate.kill(priority: Isolate.immediate);
      });

      final report = await reportPort.first.timeout(const Duration(seconds: 5))
          as ({Isolate worker, SendPort exitTrigger});
      final workerIsolate = report.worker;
      addTearDown(() => workerIsolate.kill(priority: Isolate.immediate));

      workerIsolate.addOnExitListener(workerExitedPort.sendPort);
      report.exitTrigger.send(null);

      await workerExitedPort.first.timeout(const Duration(seconds: 5));
    });

    test(
        'NetworkBodyWorker terminates immediately when parent isolate is killed',
        () async {
      final reportPort = ReceivePort();
      final workerExitedPort = ReceivePort();
      final parentIsolate = await Isolate.spawn<SendPort>(
        _parentIsolateWithLongLivedWorker,
        reportPort.sendPort,
      );
      addTearDown(() {
        reportPort.close();
        workerExitedPort.close();
        parentIsolate.kill(priority: Isolate.immediate);
      });

      final report = await reportPort.first.timeout(const Duration(seconds: 5))
          as ({Isolate worker, SendPort exitTrigger});
      final workerIsolate = report.worker;
      addTearDown(() => workerIsolate.kill(priority: Isolate.immediate));

      workerIsolate.addOnExitListener(workerExitedPort.sendPort);
      parentIsolate.kill(priority: Isolate.immediate);

      await workerExitedPort.first.timeout(const Duration(seconds: 5));
    });
  });

  group('PostHogNetworkCaptureSession and the 32-record queue', () {
    const channel = MethodChannel('posthog_flutter');
    late PostHogNetworkCaptureState state;
    late _FakeNetworkBodyWorker worker;
    late PostHogNetworkCaptureQueue queue;
    late PosthogFlutterPlatformInterface previousPlatform;
    late List<Map<Object?, Object?>> sent;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      sent = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'sendNetworkEvent') {
          sent.add(call.arguments as Map<Object?, Object?>);
        }
        return null;
      });
      previousPlatform = PosthogFlutterPlatformInterface.instance;
      PosthogFlutterPlatformInterface.instance = PosthogFlutterIO();
      state = PostHogNetworkCaptureState.instance..resetForTesting();
      worker = _FakeNetworkBodyWorker();
      queue = PostHogNetworkCaptureQueue(state: state, bodyWorker: worker);
    });

    tearDown(() async {
      queue.clear();
      await Posthog().close();
      PosthogFlutterPlatformInterface.instance = previousPlatform;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      state.resetForTesting();
    });

    Future<void> setUpSdk(PostHogConfig config) async {
      await Posthog().setup(config);
      activateMirror(state);
    }

    PostHogNetworkCaptureSession startSession() =>
        PostHogNetworkCaptureSession.start(
          url: Uri.parse('https://example.com/api'),
          method: 'GET',
          state: state,
          queue: queue,
        );

    test('requests without a body are sent while the worker is busy', () async {
      await setUpSdk(makeConfig(headers: false));
      startSession().finish(
        statusCode: 200,
        responseBody: CapturedBodyPayload.bytes(
          Uint8List(maxNetworkBodyBytes)..fillRange(0, maxNetworkBodyBytes, 97),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(worker.requests, hasLength(1));

      for (var i = 0; i < 100; i++) {
        startSession().finish(statusCode: 204);
      }
      await pumpEventQueue();

      expect(sent, hasLength(100));
      expect(sent.map((record) => record['statusCode']), everyElement(204));
    });

    test('timing-only records have no credentials or fragment in the URL',
        () async {
      await setUpSdk(PostHogConfig('test_project_token'));
      PostHogNetworkCaptureSession.start(
        url: Uri.parse('https://user:secret@example.com/api?q=1#top'),
        method: 'GET',
        state: state,
        queue: queue,
      ).finish(statusCode: 200);
      expect(queue.pendingRecordCount, 0);
      await pumpEventQueue();

      expect(sent.single['url'], 'https://example.com/api?q=1');
    });

    test('empty header maps do not use the queue', () async {
      await setUpSdk(makeConfig(bodies: false));
      for (var i = 0; i < 45; i++) {
        startSession().finish(
          statusCode: 200,
          requestHeaders: const {},
          responseHeaders: const {},
        );
      }
      expect(queue.pendingRecordCount, 0);
      await pumpEventQueue();

      expect(sent, hasLength(45));
    });

    test('payloads of options turned off after the start do not use the queue',
        () async {
      final config = makeConfig();
      await setUpSdk(config);
      final sessions = [for (var i = 0; i < 45; i++) startSession()];
      config.sessionReplayConfig
        ..captureNetworkHeaders = false
        ..captureNetworkBodies = false;
      for (final session in sessions) {
        session.finish(
          statusCode: 200,
          requestHeaders: const {
            'accept': ['*/*'],
          },
          responseBody: const CapturedBodyPayload.text('{"ok":true}'),
        );
      }
      expect(queue.pendingRecordCount, 0);
      await pumpEventQueue();

      expect(sent, hasLength(45));
      expect(sent.first.keys, isNot(contains('requestHeaders')));
      expect(sent.first.keys, isNot(contains('responseBody')));
    });

    test('payloads of settings turned on after the start do not use the queue',
        () async {
      await Posthog().setup(makeConfig());
      activateMirror(state, remoteHeaders: false, remoteBodies: false);
      final sessions = [for (var i = 0; i < 45; i++) startSession()];
      activateMirror(state);
      for (final (i, session) in sessions.indexed) {
        session.finish(
          statusCode: 200,
          requestHeaders: i.isEven
              ? const {
                  'accept': ['*/*'],
                }
              : null,
          responseBody:
              i.isOdd ? const CapturedBodyPayload.text('{"ok":true}') : null,
        );
      }
      expect(queue.pendingRecordCount, 0);
      await pumpEventQueue();

      expect(sent, hasLength(45));
    });

    for (final (name, key, finish) in [
      (
        'request headers',
        'requestHeaders',
        (PostHogNetworkCaptureSession session) => session.finish(
              requestHeaders: const {
                'accept': ['*/*'],
              },
            ),
      ),
      (
        'response headers',
        'responseHeaders',
        (PostHogNetworkCaptureSession session) => session.finish(
              responseHeaders: const {
                'x-trace': ['1'],
              },
            ),
      ),
      (
        'a request placeholder',
        'requestBody',
        (PostHogNetworkCaptureSession session) => session.finish(
              requestBody:
                  const CapturedBodyPayload.placeholder(bodyTooLargeMarker),
            ),
      ),
      (
        'a response placeholder',
        'responseBody',
        (PostHogNetworkCaptureSession session) => session.finish(
              responseBody:
                  const CapturedBodyPayload.placeholder(bodyTooLargeMarker),
            ),
      ),
    ]) {
      test('records with $name keep the cap', () async {
        await setUpSdk(makeConfig());
        for (var i = 0; i < 33; i++) {
          finish(startSession());
        }
        await drainQueue(queue);

        expect(sent, hasLength(32));
        expect(sent.map((record) => record.keys), everyElement(contains(key)));
      });
    }

    test('with a mask callback every record goes through the queue', () async {
      var callbackCalls = 0;
      await setUpSdk(makeConfig(maskCallback: (request) {
        callbackCalls++;
        return request;
      }));
      for (var i = 0; i < 33; i++) {
        startSession().finish(statusCode: 204);
      }
      await drainQueue(queue);

      expect(callbackCalls, 32);
      expect(sent, hasLength(32));
    });

    test('a request without a body is dropped after a stop', () async {
      await setUpSdk(makeConfig());
      final session = startSession();
      state.onManagedStopSessionRecording();
      session.finish(statusCode: 204);
      await pumpEventQueue();

      expect(sent, isEmpty);
    });
  });
}

Future<void> _parentIsolateWithLongLivedWorker(SendPort reportPort) async {
  final worker = NetworkBodyWorker(idleTimeout: const Duration(hours: 1));
  final bytes = Uint8List.fromList(utf8.encode('hello ${'a' * 1024}'));
  await worker.process(
    requestBody: null,
    responseBody: CapturedBodyPayload.bytes(bytes),
    scrub: true,
  );
  for (var i = 0; i < 1000 && worker.isolateForTesting == null; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  final workerIsolate = worker.isolateForTesting;
  if (workerIsolate == null) {
    throw StateError('Worker isolate handle was not populated');
  }
  final exitTriggerPort = ReceivePort();
  reportPort
      .send((worker: workerIsolate, exitTrigger: exitTriggerPort.sendPort));
  await exitTriggerPort.first;
  exitTriggerPort.close();
  Isolate.exit();
}

class _FakeNetworkBodyWorker implements NetworkBodyWorker {
  final List<
      ({
        CapturedBodyPayload? requestBody,
        CapturedBodyPayload? responseBody,
        bool scrub,
        Completer<NetworkBodyWorkResult> completer,
      })> requests = [];
  int disposeCalls = 0;
  bool throwSync = false;

  @override
  bool get isSupported => true;

  @override
  bool get isActiveForTesting => false;

  @override
  Isolate? get isolateForTesting => null;

  @override
  void killIsolateForTesting() {}

  @override
  void Function()? onSpawnForTesting;

  @override
  void triggerUnexpectedExitForTesting() {}

  @override
  Future<NetworkBodyWorkResult> process({
    required CapturedBodyPayload? requestBody,
    required CapturedBodyPayload? responseBody,
    required bool scrub,
  }) {
    if (throwSync) {
      throw StateError('sync worker failure');
    }
    final completer = Completer<NetworkBodyWorkResult>();
    requests.add((
      requestBody: requestBody,
      responseBody: responseBody,
      scrub: scrub,
      completer: completer,
    ));
    return completer.future;
  }

  @override
  void dispose() {
    disposeCalls++;
  }
}

class _NoopReplayPlatform extends PosthogFlutterPlatformInterface {
  @override
  Future<void> setup(PostHogConfig config) async {}

  @override
  Future<void> close() async {}
}
