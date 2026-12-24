import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/posthog.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_desktop_app_info.dart';
import 'package:posthog_flutter/src/posthog_flutter_desktop.dart';
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/replay/network_capture_queue.dart';
import 'package:posthog_flutter/src/replay/network_capture_session.dart';
import 'package:posthog_flutter/src/replay/network_capture_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('posthog_flutter');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? channelError;
  Future<Object?> Function(MethodCall call)? onMethodCall;

  final start = DateTime.fromMillisecondsSinceEpoch(1700000000000);

  List<MethodCall> networkCalls() =>
      calls.where((c) => c.method == 'sendNetworkEvent').toList();

  Future<void> flush() async {
    while (PostHogNetworkCaptureQueue.instance.pendingRecordCount > 0) {
      await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> pushReplayState(Map<String, Object?> arguments) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall('onSessionReplayStateChanged', arguments),
      ),
      (ByteData? data) {},
    );
  }

  setUp(() {
    calls.clear();
    channelError = null;
    onMethodCall = null;
    PostHogNetworkCaptureState.instance.resetForTesting();
    PostHogNetworkCaptureQueue.instance.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (onMethodCall != null) {
        return onMethodCall!(call);
      }
      if (call.method == 'sendNetworkEvent' && channelError != null) {
        throw channelError!;
      }
      return null;
    });
  });

  tearDown(() {
    PostHogNetworkCaptureState.instance.resetForTesting();
    PostHogNetworkCaptureQueue.instance.clear();
    messenger.setMockMethodCallHandler(channel, null);
  });

  group('PosthogFlutterIO.captureNetworkRequest', () {
    late PosthogFlutterIO io;

    setUp(() async {
      io = PosthogFlutterIO();
      await io.setup(PostHogConfig('test_project_token'));
    });

    test('sends one sendNetworkEvent with the channel arguments', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/api?q=1'),
        method: 'POST',
        statusCode: 201,
        startTime: start,
        duration: const Duration(milliseconds: 250),
        transferSize: 1024,
      );
      await flush();

      expect(networkCalls(), hasLength(1));
      expect(networkCalls().single.arguments, {
        'url': 'https://example.com/api?q=1',
        'method': 'POST',
        'statusCode': 201,
        'startTimestampMs': 1700000000000,
        'durationMs': 250,
        'transferSize': 1024,
        'startMirrorState': 'unknown',
      });
    });

    test('removes credentials and fragment from the url', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://user:secret@example.com:8443/api?q=1#top'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      final args = networkCalls().single.arguments as Map;
      expect(args['url'], 'https://example.com:8443/api?q=1');
    });

    test('omits statusCode and transferSize when null', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      final args = networkCalls().single.arguments as Map;
      expect(args.containsKey('statusCode'), isFalse);
      expect(args.containsKey('transferSize'), isFalse);
    });

    test('omits transferSize when 0', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 5),
        transferSize: 0,
      );
      await flush();

      final args = networkCalls().single.arguments as Map;
      expect(args['statusCode'], 200);
      expect(args.containsKey('transferSize'), isFalse);
    });

    test('clamps a negative duration to 0', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: -50),
      );
      await flush();

      expect((networkCalls().single.arguments as Map)['durationMs'], 0);
    });

    test('drops the call when captureNetworkTelemetry is false', () async {
      final config = PostHogConfig('test_project_token');
      config.sessionReplayConfig.captureNetworkTelemetry = false;
      await io.setup(config);

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      expect(networkCalls(), isEmpty);
    });

    test('a channel error does not throw', () async {
      channelError = PlatformException(code: 'boom');

      expect(
        () => io.captureNetworkRequest(
          url: Uri.parse('https://example.com/'),
          method: 'GET',
          startTime: start,
          duration: const Duration(milliseconds: 5),
        ),
        returnsNormally,
      );
      await flush();

      expect(networkCalls(), hasLength(1));
    });

    test('onSessionReplayStateChanged populates the 3-state mirror from native',
        () async {
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );

      await pushReplayState({
        'isActive': false,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 2,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': false,
      });

      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
      expect(
        PostHogNetworkCaptureState.instance.remoteNetworkTiming,
        isTrue,
      );
      expect(
        PostHogNetworkCaptureState.instance.remoteNetworkHeaders,
        isTrue,
      );
      expect(
        PostHogNetworkCaptureState.instance.remoteNetworkBodies,
        isFalse,
      );

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
        'lifecycleGeneration': 2,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      final state = PostHogNetworkCaptureState.instance;
      expect(state.mirrorState, PostHogNetworkReplayMirrorState.active);
      expect(state.replayActivationGeneration, 2);
      expect(state.stopGeneration, 1);
      expect(state.nativeLifecycleGeneration, 2);
      expect(state.remoteNetworkBodies, isTrue);
    });

    test(
        'mirror unknown omits headers and bodies even when local options are true',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/api'),
        method: 'POST',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
        requestHeaders: {'Content-Type': 'application/json'},
        responseHeaders: {'Content-Type': 'application/json'},
        requestBody: '{"hello":"world"}',
        responseBody: '{"ok":true}',
      );
      await flush();

      expect(networkCalls(), hasLength(1));
      final args = networkCalls().single.arguments as Map;
      expect(args['startMirrorState'], 'unknown');
      expect(args.containsKey('replayActivationGeneration'), isFalse);
      expect(args.containsKey('stopGeneration'), isFalse);
      expect(args.containsKey('lifecycleGeneration'), isFalse);
      expect(args.containsKey('requestHeaders'), isFalse);
      expect(args.containsKey('responseHeaders'), isFalse);
      expect(args.containsKey('requestBody'), isFalse);
      expect(args.containsKey('responseBody'), isFalse);
    });

    test(
        'mirror active with remote headers and bodies sends redacted headers, scrubbed bodies, and generation tokens',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 3,
        'stopGeneration': 4,
        'lifecycleGeneration': 5,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      io.captureNetworkRequest(
        url: Uri.parse('https://user:pass@example.com/api?ok=1#frag'),
        method: 'POST',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 42),
        requestHeaders: {
          'Authorization': 'Bearer secret',
          'Content-Type': 'application/json',
        },
        responseHeaders: {
          'Set-Cookie': 'sid=123',
          'X-Trace': 'trace-1',
        },
        requestBody: '{"password":"hunter2"}',
        responseBody: '{"ok":true}',
      );
      await flush();

      expect(networkCalls(), hasLength(1));
      expect(networkCalls().single.arguments, {
        'url': 'https://example.com/api?ok=1',
        'method': 'POST',
        'statusCode': 200,
        'startTimestampMs': 1700000000000,
        'durationMs': 42,
        'requestHeaders': {
          'authorization': 'redacted',
          'content-type': 'application/json',
        },
        'responseHeaders': {
          'set-cookie': 'redacted',
          'x-trace': 'trace-1',
        },
        'requestBody':
            '[SessionRecording] Request body redacted as might contain: password',
        'responseBody': '{"ok":true}',
        'startMirrorState': 'active',
        'replayActivationGeneration': 3,
        'stopGeneration': 4,
        'lifecycleGeneration': 5,
      });
    });

    test(
        'stopSessionRecording updates mirror synchronously before channel settles and drops in-flight and stopped requests even if startSessionRecording runs first',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      final stopCompleter = Completer<Object?>();
      onMethodCall = (call) async {
        if (call.method == 'stopSessionRecording') {
          return stopCompleter.future;
        }
        return null;
      };

      // Enqueued while active (before stop).
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/in-flight'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );

      final stopFuture = io.stopSessionRecording();

      // Mirror must already be knownInactive + explicitlyStopped synchronously.
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
      expect(PostHogNetworkCaptureState.instance.explicitlyStopped, isTrue);

      // Enqueued while stop is still in flight.
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/while-stopped'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );

      // Call startSessionRecording before stop's native channel completes.
      await io.startSessionRecording();
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      stopCompleter.complete(null);
      await stopFuture;
      await flush();

      expect(networkCalls(), isEmpty);
    });

    test(
        'reset drops in-flight requests while preserving project-scoped remote flags',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/before-reset'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
        responseBody: '{"ok":true}',
      );

      await io.reset();
      await flush();

      expect(networkCalls(), isEmpty);
      final state = PostHogNetworkCaptureState.instance;
      expect(state.remoteNetworkTiming, isTrue);
      expect(state.remoteNetworkHeaders, isTrue);
      expect(state.remoteNetworkBodies, isTrue);
    });

    test('optOut drops in-flight requests', () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/before-optout'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
      );

      await io.optOut();
      await flush();

      expect(networkCalls(), isEmpty);
      expect(PostHogNetworkCaptureState.instance.optedOut, isTrue);
    });

    test('close drops in-flight requests', () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/before-close'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
      );

      await io.close();
      await flush();

      expect(networkCalls(), isEmpty);
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );
    });

    test(
        'startSessionRecording reconciles mirror state via getSessionReplayState without a pushed event',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      var nativeState = <String, Object?>{
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      };
      onMethodCall = (call) async {
        switch (call.method) {
          case 'stopSessionRecording':
            nativeState = {
              ...nativeState,
              'isActive': false,
              'explicitlyStopped': true,
              'stopGeneration': 1,
            };
            return null;
          case 'startSessionRecording':
            nativeState = {
              ...nativeState,
              'isActive': true,
              'explicitlyStopped': false,
              'replayActivationGeneration': 2,
              'stopGeneration': 1,
            };
            return null;
          case 'getSessionReplayState':
            return Map<String, Object?>.from(nativeState);
          default:
            return null;
        }
      };

      await pushReplayState(nativeState);
      await io.stopSessionRecording();
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );

      await io.startSessionRecording();
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.active,
      );

      final afterStart = DateTime.now();
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/after-start'),
        method: 'POST',
        statusCode: 200,
        startTime: afterStart,
        duration: const Duration(milliseconds: 12),
        requestHeaders: {'Content-Type': 'application/json'},
        responseHeaders: {'X-Trace': 'trace-2'},
        requestBody: '{"hello":"world"}',
        responseBody: '{"ok":true}',
      );
      await flush();

      expect(networkCalls(), hasLength(1));
      expect(networkCalls().single.arguments, {
        'url': 'https://example.com/after-start',
        'method': 'POST',
        'statusCode': 200,
        'startTimestampMs': afterStart.millisecondsSinceEpoch,
        'durationMs': 12,
        'requestHeaders': {'content-type': 'application/json'},
        'responseHeaders': {'x-trace': 'trace-2'},
        'requestBody': '{"hello":"world"}',
        'responseBody': '{"ok":true}',
        'startMirrorState': 'active',
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
        'lifecycleGeneration': 1,
      });
    });

    test(
        'manual captureNetworkRequest drops requests started during optOut or stop even after reactivation',
        () async {
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true;
      await io.setup(config);

      var nowMs = 1700000000000;
      PostHogNetworkCaptureState.instance.clockForTesting = () => nowMs;

      var nativeState = <String, Object?>{
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      };
      onMethodCall = (call) async {
        switch (call.method) {
          case 'disable':
            nativeState = {...nativeState, 'isActive': false, 'optedOut': true};
            return null;
          case 'enable':
            nativeState = {
              ...nativeState,
              'isActive': true,
              'optedOut': false,
              'replayActivationGeneration':
                  (nativeState['replayActivationGeneration'] as int) + 1,
            };
            return null;
          case 'stopSessionRecording':
            nativeState = {
              ...nativeState,
              'isActive': false,
              'explicitlyStopped': true,
              'stopGeneration': (nativeState['stopGeneration'] as int) + 1,
            };
            return null;
          case 'startSessionRecording':
            nativeState = {
              ...nativeState,
              'isActive': true,
              'explicitlyStopped': false,
              'replayActivationGeneration':
                  (nativeState['replayActivationGeneration'] as int) + 1,
            };
            return null;
          case 'getSessionReplayState':
            return Map<String, Object?>.from(nativeState);
          default:
            return null;
        }
      };

      await pushReplayState(nativeState);

      // 1. Request started while opted out, reported after optIn.
      nowMs = 1700000001000;
      await io.optOut();
      final startedWhileOptedOut =
          DateTime.fromMillisecondsSinceEpoch(1700000001500);
      nowMs = 1700000002000;
      await io.optIn();
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/during-optout'),
        method: 'POST',
        statusCode: 200,
        startTime: startedWhileOptedOut,
        duration: const Duration(milliseconds: 600),
        requestHeaders: {'Content-Type': 'application/json'},
        requestBody: '{"secret":"drop"}',
      );
      await flush();
      expect(networkCalls(), isEmpty);

      // 2. Request started while stopped, reported after startSessionRecording.
      nowMs = 1700000003000;
      await io.stopSessionRecording();
      final startedWhileStopped =
          DateTime.fromMillisecondsSinceEpoch(1700000003500);
      nowMs = 1700000004000;
      await io.startSessionRecording();
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/during-stop'),
        method: 'POST',
        statusCode: 200,
        startTime: startedWhileStopped,
        duration: const Duration(milliseconds: 600),
        requestHeaders: {'Content-Type': 'application/json'},
        requestBody: '{"secret":"drop"}',
      );
      await flush();
      expect(networkCalls(), isEmpty);

      // 3. Request started after reactivation is recorded normally.
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/after-reactivation'),
        method: 'POST',
        statusCode: 200,
        startTime: DateTime.fromMillisecondsSinceEpoch(1700000004001),
        duration: const Duration(milliseconds: 50),
        requestHeaders: {'Content-Type': 'application/json'},
        requestBody: '{"ok":true}',
      );
      await flush();
      expect(networkCalls(), hasLength(1));
      expect(
        (networkCalls().single.arguments as Map)['url'],
        'https://example.com/after-reactivation',
      );
    });

    test(
        'timing-only direct captureNetworkRequest calls bypass the 32-record queue cap',
        () async {
      for (var i = 0; i < 45; i++) {
        io.captureNetworkRequest(
          url: Uri.parse('https://example.com/timing/$i'),
          method: 'GET',
          statusCode: 200,
          startTime: start,
          duration: const Duration(milliseconds: 5),
        );
      }
      await flush();

      expect(networkCalls(), hasLength(45));
    });

    test(
        'stopSessionRecording from unknown ignores stale pre-stop active push while stop is in flight',
        () async {
      final stopCompleter = Completer<Object?>();
      onMethodCall = (call) async {
        if (call.method == 'stopSessionRecording') {
          return stopCompleter.future;
        }
        if (call.method == 'getSessionReplayState') {
          return {
            'isActive': false,
            'explicitlyStopped': true,
            'optedOut': false,
            'replayActivationGeneration': 1,
            'stopGeneration': 1,
            'lifecycleGeneration': 1,
            'remoteNetworkTiming': true,
            'remoteNetworkHeaders': true,
            'remoteNetworkBodies': true,
          };
        }
        return null;
      };

      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );
      final stopFuture = io.stopSessionRecording();

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 1,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
      expect(PostHogNetworkCaptureState.instance.explicitlyStopped, isTrue);

      stopCompleter.complete(null);
      await stopFuture;
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
      expect(PostHogNetworkCaptureState.instance.explicitlyStopped, isTrue);
    });

    test(
        'failed stopSessionRecording reconciles mirror state via getSessionReplayState',
        () async {
      final activeState = <String, Object?>{
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      };
      await pushReplayState(activeState);

      onMethodCall = (call) async {
        if (call.method == 'stopSessionRecording') {
          throw PlatformException(code: 'stop_failed');
        }
        if (call.method == 'getSessionReplayState') {
          return activeState;
        }
        return null;
      };

      await io.stopSessionRecording();
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.active,
      );
      expect(PostHogNetworkCaptureState.instance.explicitlyStopped, isFalse);
    });

    test(
        'optOut ignores stale pre-optOut active push while disable is in flight',
        () async {
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      final disableCompleter = Completer<Object?>();
      onMethodCall = (call) async {
        if (call.method == 'disable') {
          return disableCompleter.future;
        }
        if (call.method == 'getSessionReplayState') {
          return {
            'isActive': false,
            'explicitlyStopped': false,
            'optedOut': true,
            'replayActivationGeneration': 1,
            'stopGeneration': 0,
            'lifecycleGeneration': 1,
            'remoteNetworkTiming': true,
            'remoteNetworkHeaders': true,
            'remoteNetworkBodies': true,
          };
        }
        return null;
      };

      final optOutFuture = io.optOut();
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });
      expect(PostHogNetworkCaptureState.instance.optedOut, isTrue);
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );

      disableCompleter.complete(null);
      await optOutFuture;
      expect(PostHogNetworkCaptureState.instance.optedOut, isTrue);
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
    });

    test(
        'close keeps nativeLifecycleGeneration monotonic and ignores stale pre-close active push',
        () async {
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 2,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      await io.close();
      expect(PostHogNetworkCaptureState.instance.nativeLifecycleGeneration, 2);
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );

      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });
      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );
      expect(PostHogNetworkCaptureState.instance.nativeLifecycleGeneration, 2);
    });

    test(
        'overlapping startSessionRecording then stopSessionRecording stays stopped when start settles last',
        () async {
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      final startStateCompleter = Completer<Object?>();
      var stateReads = 0;
      onMethodCall = (call) async {
        if (call.method == 'getSessionReplayState') {
          stateReads++;
          if (stateReads == 1) {
            return startStateCompleter.future;
          }
          return {
            'isActive': false,
            'explicitlyStopped': true,
            'optedOut': false,
            'replayActivationGeneration': 1,
            'stopGeneration': 1,
            'lifecycleGeneration': 1,
            'remoteNetworkTiming': true,
            'remoteNetworkHeaders': true,
            'remoteNetworkBodies': true,
          };
        }
        return null;
      };

      final startFuture = io.startSessionRecording();
      await io.stopSessionRecording();
      startStateCompleter.complete({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });
      await startFuture;

      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.knownInactive,
      );
      expect(PostHogNetworkCaptureState.instance.explicitlyStopped, isTrue);
    });

    test(
        'overlapping optIn then close ignores late optIn state and clears config',
        () async {
      var callbackCalls = 0;
      final config = PostHogConfig('test_project_token')
        ..disableGeoIp = true
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true
        ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
          callbackCalls++;
          return request;
        };
      await io.setup(config);

      final enableStateCompleter = Completer<Object?>();
      onMethodCall = (call) async {
        if (call.method == 'getSessionReplayState') {
          return enableStateCompleter.future;
        }
        return null;
      };

      final optInFuture = io.optIn();
      await io.close();
      enableStateCompleter.complete({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 2,
        'stopGeneration': 0,
        'lifecycleGeneration': 2,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });
      await optInFuture;

      expect(
        PostHogNetworkCaptureState.instance.mirrorState,
        PostHogNetworkReplayMirrorState.unknown,
      );

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/after-close'),
        method: 'GET',
        statusCode: 200,
        startTime: DateTime.now(),
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      expect(callbackCalls, 0);
      expect(networkCalls(), isEmpty);

      // Verify _config itself was cleared independently of _closedHold.
      await io.capture(
        eventName: 'after-close',
        properties: {'k': 'v'},
      );
      final captureCall = calls.singleWhere((c) => c.method == 'capture');
      final captureProps = (captureCall.arguments as Map)['properties'] as Map;
      expect(captureProps.containsKey(r'$geoip_disable'), isFalse);
    });

    test(
        'mirror unknown with maskCapturedNetworkRequest drops locally without invoking callback or sending',
        () async {
      var callbackCalls = 0;
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
          callbackCalls++;
          return request;
        };
      await io.setup(config);

      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/api'),
        method: 'GET',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
      );
      await flush();

      expect(callbackCalls, 0);
      expect(networkCalls(), isEmpty);
    });

    test(
        'drops own-ingestion URLs and non-http(s) URLs before maskCapturedNetworkRequest',
        () async {
      var callbackCalls = 0;
      final config = PostHogConfig('test_project_token')
        ..host = 'https://us.i.posthog.com'
        ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
          callbackCalls++;
          return request;
        };
      await io.setup(config);
      await pushReplayState({
        'isActive': true,
        'explicitlyStopped': false,
        'optedOut': false,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 1,
        'remoteNetworkTiming': true,
        'remoteNetworkHeaders': true,
        'remoteNetworkBodies': true,
      });

      final droppedUrls = [
        'https://us.i.posthog.com/s/',
        'https://us.i.posthog.com/batch',
        'https://us.i.posthog.com/e/',
        'https://us.i.posthog.com/i/v0/e/',
        'data:text/plain,hello',
        'file:///tmp/secret.txt',
      ];

      for (final rawUrl in droppedUrls) {
        io.captureNetworkRequest(
          url: Uri.parse(rawUrl),
          method: 'POST',
          statusCode: 200,
          startTime: start,
          duration: const Duration(milliseconds: 10),
        );
      }
      await flush();

      expect(callbackCalls, 0);
      expect(networkCalls(), isEmpty);

      // Conversations widget endpoint is not an own-ingestion path.
      io.captureNetworkRequest(
        url: Uri.parse(
            'https://us.i.posthog.com/api/conversations/v1/widget/123'),
        method: 'POST',
        statusCode: 200,
        startTime: start,
        duration: const Duration(milliseconds: 10),
      );
      await flush();

      expect(callbackCalls, 1);
      expect(networkCalls(), hasLength(1));
      expect(
        (networkCalls().single.arguments as Map)['url'],
        'https://us.i.posthog.com/api/conversations/v1/widget/123',
      );
    });
  });

  group('desktop', () {
    test('captureNetworkRequest is a no-op', () async {
      final platform = PosthogFlutterDesktop(
        appDirectory: () async => null,
        appInfo: const DesktopAppInfo(),
        timezone: null,
      );

      platform.captureNetworkRequest(
        url: Uri.parse('https://example.com/'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      expect(networkCalls(), isEmpty);
    });

    test(
        'PostHogNetworkCaptureSession does not invoke maskCapturedNetworkRequest on desktop',
        () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      final platform = PosthogFlutterDesktop(
        appDirectory: () async => null,
        appInfo: const DesktopAppInfo(),
        timezone: null,
      );
      PosthogFlutterPlatformInterface.instance = platform;

      var callbackCalls = 0;
      final config = PostHogConfig('test_project_token')
        ..sessionReplayConfig.captureNetworkHeaders = true
        ..sessionReplayConfig.captureNetworkBodies = true
        ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
          callbackCalls++;
          return request;
        };

      try {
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

        final session = PostHogNetworkCaptureSession.start(
          url: Uri.parse('https://example.com/desktop'),
          method: 'GET',
        );
        session.finish(statusCode: 200);
        await flush();

        expect(session.shouldRecord, isFalse);
        expect(callbackCalls, 0);
        expect(networkCalls(), isEmpty);
      } finally {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      }
    });
  });

  group('Posthog.captureNetworkRequest', () {
    tearDown(() {
      PosthogFlutterPlatformInterface.instance = PosthogFlutterIO();
    });

    test('forwards every argument to the platform unchanged', () {
      final platform = _RecordingPlatform();
      PosthogFlutterPlatformInterface.instance = platform;
      final url = Uri.parse('https://example.com/api?q=1');
      final reqHeaders = {'content-type': 'application/json'};
      final resHeaders = {'x-request-id': 'abc'};

      Posthog().captureNetworkRequest(
        url: url,
        method: 'POST',
        statusCode: 201,
        startTime: start,
        duration: const Duration(milliseconds: 250),
        transferSize: 1024,
        requestHeaders: reqHeaders,
        responseHeaders: resHeaders,
        requestBody: '{"a":1}',
        responseBody: '{"b":2}',
      );

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.url, url);
      expect(call.method, 'POST');
      expect(call.statusCode, 201);
      expect(call.startTime, start);
      expect(call.duration, const Duration(milliseconds: 250));
      expect(call.transferSize, 1024);
      expect(call.requestHeaders, reqHeaders);
      expect(call.responseHeaders, resHeaders);
      expect(call.requestBody, '{"a":1}');
      expect(call.responseBody, '{"b":2}');
    });

    test('does not throw when the platform throws', () {
      PosthogFlutterPlatformInterface.instance = _ThrowingPlatform();

      expect(
        () => Posthog().captureNetworkRequest(
          url: Uri.parse('https://example.com/'),
          method: 'GET',
          startTime: start,
          duration: const Duration(milliseconds: 5),
        ),
        returnsNormally,
      );
    });
  });
}

class _NetworkCall {
  _NetworkCall(
    this.url,
    this.method,
    this.statusCode,
    this.startTime,
    this.duration,
    this.transferSize,
    this.requestHeaders,
    this.responseHeaders,
    this.requestBody,
    this.responseBody,
  );

  final Uri url;
  final String method;
  final int? statusCode;
  final DateTime startTime;
  final Duration duration;
  final int? transferSize;
  final Map<String, String>? requestHeaders;
  final Map<String, String>? responseHeaders;
  final String? requestBody;
  final String? responseBody;
}

class _RecordingPlatform extends PosthogFlutterPlatformInterface {
  final calls = <_NetworkCall>[];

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
    calls.add(_NetworkCall(
      url,
      method,
      statusCode,
      startTime,
      duration,
      transferSize,
      requestHeaders,
      responseHeaders,
      requestBody,
      responseBody,
    ));
  }
}

class _ThrowingPlatform extends PosthogFlutterPlatformInterface {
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
    throw StateError('boom');
  }
}
