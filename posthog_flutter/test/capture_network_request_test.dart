import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:posthog_flutter/src/replay/network_payload_cleaner.dart';
import 'package:posthog_flutter/src/replay/posthog_captured_network_request.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('posthog_flutter');
  const replayStateChannel = MethodChannel('posthog_flutter/replay_state');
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
      replayStateChannel.name,
      replayStateChannel.codec.encodeMethodCall(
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
    PostHogNetworkCaptureState.instance.clockForTesting =
        () => start.millisecondsSinceEpoch;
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
        'hasConfig': true,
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
        'hasConfig': true,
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
        responseBody: '{"ok":true}',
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
        responseBody: '{"ok":true}',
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
        responseBody: '{"ok":true}',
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
        'hasConfig': true,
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

    for (final (rawUrl, sent) in [
      ('https://us.i.posthog.com/s/', false),
      ('https://us.i.posthog.com/batch', false),
      ('https://us.i.posthog.com/e/', false),
      ('https://us.i.posthog.com/i/v0/e/', false),
      ('data:text/plain,hello', false),
      ('file:///tmp/secret.txt', false),
      ('https://us.i.posthog.com/api/conversations/v1/widget/123', true),
    ]) {
      test('without a mask, $rawUrl is ${sent ? 'sent' : 'dropped'}', () async {
        await io.setup(PostHogConfig('test_project_token')
          ..host = 'https://us.i.posthog.com');
        await pushReplayState({
          'isActive': true,
          'replayActivationGeneration': 1,
          'stopGeneration': 0,
          'lifecycleGeneration': 1,
          'remoteNetworkTiming': true,
        });
        io.captureNetworkRequest(
          url: Uri.parse(rawUrl),
          method: 'POST',
          startTime: start,
          duration: const Duration(milliseconds: 10),
        );
        await flush();

        expect(networkCalls().map((c) => (c.arguments as Map)['url']),
            sent ? [rawUrl] : isEmpty);
      });
    }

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

  group('payload capture off periods', () {
    late PosthogFlutterIO io;
    late int nowMs;

    const active = <String, Object?>{
      'isActive': true,
      'explicitlyStopped': false,
      'optedOut': false,
      'replayActivationGeneration': 1,
      'stopGeneration': 0,
      'lifecycleGeneration': 0,
      'remoteNetworkTiming': true,
      'remoteNetworkHeaders': true,
      'remoteNetworkBodies': true,
    };

    PostHogConfig payloadConfig() => PostHogConfig('test_project_token')
      ..sessionReplayConfig.captureNetworkHeaders = true
      ..sessionReplayConfig.captureNetworkBodies = true;

    void capture(int startMs) => io.captureNetworkRequest(
          url: Uri.parse('https://example.com/api'),
          method: 'POST',
          statusCode: 200,
          startTime: DateTime.fromMillisecondsSinceEpoch(startMs),
          duration: const Duration(milliseconds: 10),
          requestHeaders: {'Content-Type': 'application/json'},
          requestBody: '{"hello":"world"}',
        );

    Map<Object?, Object?> onlyRecord() {
      expect(networkCalls(), hasLength(1));
      return networkCalls().single.arguments as Map<Object?, Object?>;
    }

    void expectPayloads({required bool headers, required bool body}) {
      final record = onlyRecord();
      expect(record['url'], 'https://example.com/api');
      expect(record.containsKey('requestHeaders'), headers);
      expect(record.containsKey('requestBody'), body);
    }

    setUp(() async {
      nowMs = start.millisecondsSinceEpoch;
      PostHogNetworkCaptureState.instance.clockForTesting = () => nowMs;
      io = PosthogFlutterIO();
      await io.setup(payloadConfig());
    });

    for (final (flag, keepsHeaders, keepsBody) in [
      ('remoteNetworkHeaders', false, true),
      ('remoteNetworkBodies', true, false),
      ('remoteNetworkTiming', false, false),
    ]) {
      test('$flag off then on strips a queued record but keeps its timing',
          () async {
        await pushReplayState(active);
        capture(nowMs);
        await pushReplayState({...active, flag: false});
        await pushReplayState(active);
        await flush();

        expectPayloads(headers: keepsHeaders, body: keepsBody);
      });

      test('$flag off then on strips a manual call that started before it',
          () async {
        await pushReplayState(active);
        final startedBefore = nowMs;
        nowMs += 100;
        await pushReplayState({...active, flag: false});
        nowMs += 100;
        await pushReplayState(active);
        nowMs += 100;
        capture(startedBefore);
        await flush();
        expectPayloads(headers: keepsHeaders, body: keepsBody);

        calls.clear();
        capture(nowMs);
        await flush();
        expectPayloads(headers: true, body: true);
      });
    }

    for (final (counter, keepsHeaders, keepsBody) in [
      ('headersDisableGeneration', false, true),
      ('bodyDisableGeneration', true, false),
    ]) {
      test('a changed native $counter alone strips the payload', () async {
        final first = {
          ...active,
          'headersDisableGeneration': 3,
          'bodyDisableGeneration': 5,
        };
        final next = {...first, counter: 9};
        await pushReplayState(first);
        final startedBefore = nowMs;
        capture(startedBefore);
        nowMs += 100;
        await pushReplayState(next);
        await flush();
        expectPayloads(headers: keepsHeaders, body: keepsBody);
        expect(onlyRecord()['headersDisableGeneration'], 3);
        expect(onlyRecord()['bodyDisableGeneration'], 5);

        calls.clear();
        nowMs += 100;
        capture(startedBefore);
        await flush();
        expectPayloads(headers: keepsHeaders, body: keepsBody);

        calls.clear();
        capture(nowMs);
        await flush();
        expectPayloads(headers: true, body: true);
        expect(onlyRecord()[counter], 9);
      });
    }

    test('repeated active pushes keep the payload', () async {
      await pushReplayState(active);
      capture(nowMs);
      nowMs += 100;
      await pushReplayState(active);
      await flush();

      expectPayloads(headers: true, body: true);
    });

    test('an off period pushed while reset() is in flight strips the payload',
        () async {
      await pushReplayState(active);
      final resetDone = Completer<Object?>();
      onMethodCall = (call) async => switch (call.method) {
            'reset' => await resetDone.future,
            'getSessionReplayState' => active,
            _ => null,
          };
      final reset = io.reset();
      final automatic = PostHogNetworkCaptureState.instance.snapshotAtStart();
      await pushReplayState({...active, 'remoteNetworkBodies': false});
      await pushReplayState(active);
      resetDone.complete(null);
      await reset;

      final gates = PostHogNetworkCaptureState.instance.evaluateGates(
        start: automatic,
        localTimingEnabled: true,
        localHeadersEnabled: true,
        localBodiesEnabled: true,
      );
      expect(gates.allowRecord, isTrue);
      expect(gates.allowHeaders, isTrue);
      expect(gates.allowBodies, isFalse);
    });

    test('an automatic request loses its body when bodies go off and on',
        () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      PosthogFlutterPlatformInterface.instance = io;
      try {
        await Posthog().setup(payloadConfig());
        await pushReplayState(active);
        final session = PostHogNetworkCaptureSession.start(
          url: Uri.parse('https://example.com/api'),
          method: 'POST',
        );
        expect(session.isBodyCopyStillAllowed(), isTrue);

        await pushReplayState({...active, 'remoteNetworkBodies': false});
        await pushReplayState(active);
        expect(session.isBodyCopyStillAllowed(), isFalse);

        session.finish(
          statusCode: 200,
          requestHeaders: {
            'content-type': ['application/json'],
          },
          requestBody: const CapturedBodyPayload.text('{"hello":"world"}'),
        );
        await flush();
        expectPayloads(headers: true, body: false);
      } finally {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      }
    });

    for (final (name, repeated) in [
      ('first setup() is sent as timing only', false),
      ('repeated setup() without the mask is dropped', true),
    ]) {
      test('an automatic request in flight across the $name', () async {
        final previousPlatform = PosthogFlutterPlatformInterface.instance;
        PosthogFlutterPlatformInterface.instance = io;
        try {
          PostHogNetworkCaptureState.instance.resetForTesting();
          final config = payloadConfig();
          if (repeated) {
            config.sessionReplayConfig.maskCapturedNetworkRequest =
                (request) => request;
            await Posthog().setup(config);
            await pushReplayState(active);
          }
          final session = PostHogNetworkCaptureSession.start(
            url: Uri.parse('https://example.com/api'),
            method: 'POST',
          );
          expect(session.isBodyCopyStillAllowed(), repeated);

          config.sessionReplayConfig.maskCapturedNetworkRequest = null;
          await Posthog().setup(config);
          await pushReplayState(active);
          session.finish(
            statusCode: 200,
            requestHeaders: {
              'content-type': ['application/json'],
            },
            requestBody: const CapturedBodyPayload.text('{"hello":"world"}'),
          );
          await flush();
          if (repeated) {
            expect(networkCalls(), isEmpty);
          } else {
            expectPayloads(headers: false, body: false);
          }
        } finally {
          await Posthog().close();
          PosthogFlutterPlatformInterface.instance = previousPlatform;
        }
      });
    }

    test('header maps changed after the call do not change the record',
        () async {
      await pushReplayState(active);
      final requestHeaders = {'x-request-id': '1'};
      final responseHeaders = {'x-request-id': '1'};
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/api'),
        method: 'GET',
        startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
        duration: const Duration(milliseconds: 10),
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
      );
      requestHeaders['x-request-id'] = '2';
      responseHeaders.clear();
      await flush();

      expect(onlyRecord()['requestHeaders'], {'x-request-id': '1'});
      expect(onlyRecord()['responseHeaders'], {'x-request-id': '1'});
    });

    test('a header map that throws never reaches the app', () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      PosthogFlutterPlatformInterface.instance = io;
      addTearDown(
          () => PosthogFlutterPlatformInterface.instance = previousPlatform);
      final headers =
          <Object, Object>{'x-request-id': 1}.cast<String, String>();
      expect(() => Map.of(headers), throwsA(isA<TypeError>()));
      void captureThrowing() => Posthog().captureNetworkRequest(
            url: Uri.parse('https://example.com/api'),
            method: 'GET',
            startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
            duration: const Duration(milliseconds: 10),
            requestHeaders: headers,
          );

      await pushReplayState(active);
      expect(captureThrowing, returnsNormally);
      await flush();
      expect(networkCalls(), isEmpty);

      // With header capture off the map is not read, so timing is kept.
      await pushReplayState({
        ...active,
        'remoteNetworkHeaders': false,
        'remoteNetworkBodies': false,
      });
      captureThrowing();
      await flush();
      expectPayloads(headers: false, body: false);
    });

    test('manual call that started before close() is dropped after setup()',
        () async {
      await pushReplayState(active);
      nowMs += 100;
      final startedBeforeClose = nowMs;
      nowMs += 100;
      await io.close();
      nowMs += 100;
      await io.setup(payloadConfig());
      capture(startedBeforeClose);
      nowMs += 100;
      await pushReplayState({...active, 'lifecycleGeneration': 2});
      nowMs += 100;
      capture(startedBeforeClose);
      await flush();
      expect(networkCalls(), isEmpty);

      capture(nowMs);
      await flush();
      expectPayloads(headers: true, body: true);
    });

    test('manual call that started before the first activation is timing only',
        () async {
      final beforeSetup = nowMs - 3600000;
      nowMs += 100;
      final whileUnknown = nowMs;
      nowMs += 100;
      await pushReplayState(active);
      nowMs += 100;

      for (final startedAt in [beforeSetup, whileUnknown]) {
        calls.clear();
        capture(startedAt);
        await flush();
        expectPayloads(headers: false, body: false);
      }

      calls.clear();
      capture(nowMs);
      await flush();
      expectPayloads(headers: true, body: true);
    });

    test('close() and setup() with toggles gate each manual call on its start',
        () async {
      await pushReplayState(active);
      await io.close();
      nowMs += 100;
      await io.setup(payloadConfig());
      await pushReplayState({
        ...active,
        'lifecycleGeneration': 2,
        'remoteNetworkBodies': false,
      });
      final startedWithoutBodies = nowMs;
      nowMs += 100;
      await pushReplayState({...active, 'lifecycleGeneration': 2});
      capture(startedWithoutBodies);
      await flush();
      expectPayloads(headers: true, body: false);

      calls.clear();
      capture(nowMs);
      await flush();
      expectPayloads(headers: true, body: true);
    });

    test(
        'manual call that started before a coalesced native restart is dropped',
        () async {
      await pushReplayState(active);
      final startedBefore = nowMs;
      nowMs += 100;
      await pushReplayState({
        ...active,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
      });
      capture(startedBefore);
      await flush();
      expect(networkCalls(), isEmpty);

      capture(nowMs);
      await flush();
      expectPayloads(headers: true, body: true);
    });

    final inactive = <String, Object?>{
      ...active,
      'isActive': false,
      'replayActivationGeneration': 0,
    };

    int tick() => nowMs += 100;

    Future<void> expectDropped(int startedAt) async {
      calls.clear();
      capture(startedAt);
      await flush();
      expect(networkCalls(), isEmpty);
    }

    Future<void> expectTimingOnly(int startedAt) async {
      calls.clear();
      capture(startedAt);
      await flush();
      expectPayloads(headers: false, body: false);
    }

    Future<void> expectFullRecord(int startedAt) async {
      calls.clear();
      capture(startedAt);
      await flush();
      expectPayloads(headers: true, body: true);
    }

    test('an inactive push before the first activation keeps timing records',
        () async {
      final whileUnknown = tick();
      tick();
      await pushReplayState(inactive);
      final whileInactive = tick();
      tick();
      await pushReplayState({...inactive, 'remoteNetworkTiming': false});
      tick();
      await pushReplayState(active);
      tick();

      await expectTimingOnly(whileUnknown);
      await expectTimingOnly(whileInactive);
      await expectFullRecord(nowMs);
    });

    for (final stopGeneration in [0, 1]) {
      test(
          'going inactive at stopGeneration $stopGeneration drops manual calls that started before reactivation',
          () async {
        await pushReplayState(active);
        final beforeStop = tick();
        tick();
        await pushReplayState({
          ...active,
          'isActive': false,
          'stopGeneration': stopGeneration,
        });
        final whileStopped = tick();
        tick();
        await pushReplayState({
          ...active,
          'replayActivationGeneration': 2,
          'stopGeneration': stopGeneration,
        });
        tick();

        await expectDropped(beforeStop);
        await expectDropped(whileStopped);
        await expectFullRecord(nowMs);
      });
    }

    for (final counter in ['stopGeneration', 'lifecycleGeneration']) {
      test('a changed $counter on an inactive push drops earlier manual calls',
          () async {
        await pushReplayState(inactive);
        final startedBefore = tick();
        tick();
        await pushReplayState({...inactive, counter: 1});
        tick();
        await pushReplayState({...active, counter: 1});
        tick();

        await expectDropped(startedBefore);
        await expectFullRecord(nowMs);
      });

      test('a changed $counter on the first active push drops earlier calls',
          () async {
        await pushReplayState(inactive);
        final startedBefore = tick();
        tick();
        await pushReplayState({...active, counter: 1});
        tick();

        await expectDropped(startedBefore);
        await expectFullRecord(nowMs);
      });
    }

    for (final flag in ['explicitlyStopped', 'optedOut']) {
      test('a first inactive push with $flag drops earlier manual calls',
          () async {
        final startedBefore = tick();
        tick();
        await pushReplayState({...inactive, flag: true});
        final whileBlocked = tick();
        tick();
        await pushReplayState(active);
        tick();

        await expectDropped(startedBefore);
        await expectDropped(whileBlocked);
        await expectFullRecord(nowMs);
      });
    }

    test('a repeated setup() keeps timing for calls that started after it',
        () async {
      await pushReplayState(active);
      final beforeStop = tick();
      tick();
      await pushReplayState(
          {...active, 'isActive': false, 'stopGeneration': 1});
      tick();
      await io.setup(payloadConfig());
      final afterSetup = tick();
      await expectTimingOnly(afterSetup);

      tick();
      await pushReplayState({
        ...active,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
      });
      tick();
      await expectDropped(beforeStop);
      await expectTimingOnly(afterSetup);
      await expectFullRecord(nowMs);
    });

    for (final (name, invalidate) in <(String, Future<void> Function())>[
      ('reset()', () => io.reset()),
      ('optOut()', () => io.optOut()),
      (
        'optOut() and optIn()',
        () async {
          await io.optOut();
          await io.optIn();
        }
      ),
    ]) {
      test('$name before setup() keeps cold-start timing records', () async {
        final beforeCall = tick();
        tick();
        await invalidate();
        tick();
        await io.setup(payloadConfig());
        final afterSetup = tick();
        tick();
        await pushReplayState(inactive);
        tick();
        await pushReplayState(active);
        tick();

        await expectDropped(beforeCall);
        await expectTimingOnly(afterSetup);
        await expectFullRecord(nowMs);
      });
    }

    test('close() and setup() drop only calls that started before setup()',
        () async {
      await pushReplayState(active);
      final beforeClose = tick();
      tick();
      await io.close();
      final whileClosed = tick();
      tick();
      await io.setup(payloadConfig());
      final afterSetup = tick();
      tick();
      // Counters moved while closed, so they are no news to this setup.
      const next = {'stopGeneration': 1, 'lifecycleGeneration': 2};
      await pushReplayState({...inactive, ...next});
      tick();
      await pushReplayState(
          {...active, ...next, 'replayActivationGeneration': 2});
      tick();

      await expectDropped(beforeClose);
      await expectDropped(whileClosed);
      await expectTimingOnly(afterSetup);
      await expectFullRecord(nowMs);
    });

    group('setup() after close()', () {
      const closed = {'optedOut': true, 'lifecycleGeneration': 2};
      const reopened = {'lifecycleGeneration': 3};
      late Completer<Object?> setupReply;
      late Completer<Object?> stateReply;

      setUp(() async {
        setupReply = Completer<Object?>();
        stateReply = Completer<Object?>();
        onMethodCall = (call) async => switch (call.method) {
              'setup' => await setupReply.future,
              'getSessionReplayState' => await stateReply.future,
              _ => null,
            };
        await pushReplayState(active);
      });

      int stateFetches() =>
          calls.where((c) => c.method == 'getSessionReplayState').length;

      Future<void> expectPushesApplied() async {
        await pushReplayState({...active, ...reopened});
        tick();
        await expectFullRecord(nowMs);
      }

      for (final (name, beforeReply) in [
        ('before', true),
        ('after', false),
      ]) {
        test('ignores a close push that arrives $name the setup reply',
            () async {
          final beforeClose = tick();
          tick();
          unawaited(io.close());
          final setup = io.setup(payloadConfig());
          final afterSetup = tick();
          tick();
          if (!beforeReply) {
            setupReply.complete(null);
            await pumpEventQueue();
          }
          await pushReplayState({...inactive, ...closed});
          await pushReplayState({...inactive, ...reopened});
          if (beforeReply) setupReply.complete(null);
          stateReply.complete({...inactive, ...reopened});
          await setup;
          // A push later than the reconcile is older than the state it set.
          await pushReplayState({...inactive, ...closed});
          tick();
          await pushReplayState({...active, ...reopened});
          tick();

          await expectDropped(beforeClose);
          await expectTimingOnly(afterSetup);
          await expectFullRecord(nowMs);
        });
      }

      test('an activation pushed during setup() starts payload capture',
          () async {
        unawaited(io.close());
        final setup = io.setup(payloadConfig());
        final duringSetup = tick();
        await pushReplayState({...inactive, ...closed});
        await pushReplayState({...active, ...reopened});
        setupReply.complete(null);
        stateReply.complete({...active, ...reopened});
        tick();
        await setup;
        tick();

        await expectTimingOnly(duringSetup);
        await expectFullRecord(nowMs);
      });

      for (final (name, setupError, state) in <(String, Object?, Object?)>[
        ('a PlatformException', PlatformException(code: 'x'), null),
        ('a null state', null, null),
        ('a state error', null, PlatformException(code: 'x')),
      ]) {
        test('$name does not fail setup() or block later pushes', () async {
          unawaited(io.close());
          final setup = io.setup(payloadConfig());
          setupError == null
              ? setupReply.complete(null)
              : setupReply.completeError(setupError);
          state == null
              ? stateReply.complete(null)
              : stateReply.completeError(state);
          await setup;

          expect(stateFetches(), 1);
          await expectPushesApplied();
        });
      }

      test('a setup() that throws does not block later pushes', () async {
        await io.close();
        messenger.setMockMethodCallHandler(channel, null);
        await expectLater(
          io.setup(payloadConfig()),
          throwsA(isA<MissingPluginException>()),
        );

        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
        await expectPushesApplied();
      });

      test('the state read does not wait for events captured during setup()',
          () async {
        final built = Completer<Object?>();
        final previous = onMethodCall!;
        onMethodCall = (call) =>
            call.method == 'buildEvent' ? built.future : previous(call);
        unawaited(io.close());
        final setup = io.setup(PostHogConfig('test_project_token',
            beforeSend: [(event) => event]));
        final capture = io.capture(eventName: 'event');
        setupReply.complete(null);
        stateReply.complete({...inactive, ...reopened});
        await pumpEventQueue();

        expect(calls.map((c) => c.method), contains('buildEvent'));
        expect(stateFetches(), 1);
        built.complete(null);
        await Future.wait([setup, capture]);
      });

      test('setup() reads the state only after a close()', () async {
        setupReply.complete(null);
        stateReply.complete(null);
        await io.setup(payloadConfig());
        expect(stateFetches(), 0);

        await io.close();
        await io.setup(payloadConfig());
        expect(stateFetches(), 1);
      });
    });

    test('setup() with optOut drops calls that started before the activation',
        () async {
      await io.setup(payloadConfig()..optOut = true);
      final whileOptedOut = tick();
      tick();
      await io.optIn();
      final afterOptIn = tick();
      tick();
      await pushReplayState(active);
      tick();

      await expectDropped(whileOptedOut);
      await expectDropped(afterOptIn);
      await expectFullRecord(nowMs);
    });

    test('a clock set back during a stop does not block later manual calls',
        () async {
      await pushReplayState(active);
      tick();
      await pushReplayState(
          {...active, 'isActive': false, 'stopGeneration': 1});
      nowMs -= 3600000;
      await pushReplayState({
        ...active,
        'replayActivationGeneration': 2,
        'stopGeneration': 1,
      });
      tick();

      capture(nowMs);
      await flush();
      expect(onlyRecord()['startTimestampMs'], nowMs);
    });

    for (final header in ['gzip', 'br']) {
      test('a String body is recorded when the headers declare $header',
          () async {
        await pushReplayState(active);
        final headers = {
          'Content-Type': 'application/json',
          'Content-Encoding': header,
        };
        io.captureNetworkRequest(
          url: Uri.parse('https://example.com/api'),
          method: 'POST',
          statusCode: 200,
          startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
          duration: const Duration(milliseconds: 10),
          requestHeaders: headers,
          responseHeaders: headers,
          requestBody: '{"hello":"world"}',
          responseBody: '{"ok":true}',
        );
        await flush();

        expect(onlyRecord()['requestBody'], '{"hello":"world"}');
        expect(onlyRecord()['responseBody'], '{"ok":true}');
      });
    }

    void captureBodies({
      String url = 'https://example.com/api',
      int statusCode = 200,
      String contentType = 'application/json',
      String? responseContentType,
      String requestBody = '{"hello":"world"}',
      String responseBody = '{"ok":true}',
    }) =>
        io.captureNetworkRequest(
          url: Uri.parse(url),
          method: 'POST',
          statusCode: statusCode,
          startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
          duration: const Duration(milliseconds: 10),
          requestHeaders: {'Content-Type': contentType},
          responseHeaders: {'Content-Type': responseContentType ?? contentType},
          requestBody: requestBody,
          responseBody: responseBody,
        );

    for (final withMask in [false, true]) {
      test(
          'nothing is recorded while the project turned timing off (mask: $withMask)',
          () async {
        var callbackCalls = 0;
        await io.setup(payloadConfig()
          ..sessionReplayConfig.maskCapturedNetworkRequest = withMask
              ? (request) {
                  callbackCalls++;
                  return request;
                }
              : null);
        await pushReplayState({...active, 'remoteNetworkTiming': false});
        capture(nowMs);
        await flush();
        expect(callbackCalls, 0);
        expect(networkCalls(), isEmpty);

        await pushReplayState(active);
        capture(nowMs);
        await flush();
        expect(callbackCalls, withMask ? 1 : 0);
        expect(networkCalls(), hasLength(1));
      });
    }

    // The second host holds a scrubber keyword, so the marker must skip it.
    for (final host in ['api.segment.io', 'auth.segment.io']) {
      test('manual bodies to the denied host $host are replaced with a marker',
          () async {
        await pushReplayState(active);
        captureBodies(url: 'https://$host/x');
        await flush();

        expect(onlyRecord()['requestBody'], '$host is in deny list');
        expect(onlyRecord()['responseBody'], '$host is in deny list');
      });
    }

    for (final (name, send, keepsRequest) in [
      (
        'with a protobuf content type',
        () => captureBodies(contentType: 'application/x-protobuf'),
        false,
      ),
      (
        'of an event stream response',
        () => captureBodies(responseContentType: 'text/event-stream'),
        true,
      ),
      ('of a 204 response', () => captureBodies(statusCode: 204), true),
    ]) {
      test('manual bodies $name are omitted', () async {
        await pushReplayState(active);
        send();
        await flush();

        expect(onlyRecord().containsKey('requestHeaders'), isTrue);
        expect(onlyRecord().containsKey('requestBody'), keepsRequest);
        expect(onlyRecord().containsKey('responseBody'), isFalse);
      });
    }

    test('manual bodies are capped at 1,000,000 UTF-8 bytes', () async {
      await pushReplayState(active);
      final atLimit = 'é' * 500000;
      captureBodies(requestBody: atLimit, responseBody: atLimit);
      await flush();
      expect(onlyRecord()['requestBody'], atLimit);
      expect(onlyRecord()['responseBody'], atLimit);

      calls.clear();
      final overLimit = 'é' * 500001;
      captureBodies(requestBody: overLimit, responseBody: overLimit);
      await flush();
      expect(onlyRecord()['requestBody'], bodyTooLargeMarker);
      expect(onlyRecord()['responseBody'], bodyTooLargeMarker);
    });

    test('bodies are recorded without headers when only bodies are on',
        () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      PosthogFlutterPlatformInterface.instance = io;
      addTearDown(() async {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      });
      await Posthog().setup(
          payloadConfig()..sessionReplayConfig.captureNetworkHeaders = false);
      await pushReplayState(active);
      captureBodies();
      await flush();

      expect(onlyRecord()['requestBody'], '{"hello":"world"}');
      expect(onlyRecord()['responseBody'], '{"ok":true}');
      expect(onlyRecord().containsKey('requestHeaders'), isFalse);
      expect(onlyRecord().containsKey('responseHeaders'), isFalse);

      final session = PostHogNetworkCaptureSession.start(
        url: Uri.parse('https://example.com/api'),
        method: 'GET',
      );
      expect(session.shouldCaptureHeaders, isFalse);
      expect(session.shouldCaptureBodies, isTrue);
    });

    test('an automatic request that started while inactive is timing only',
        () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      PosthogFlutterPlatformInterface.instance = io;
      addTearDown(() async {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      });
      await Posthog().setup(payloadConfig());
      await pushReplayState(inactive);
      final session = PostHogNetworkCaptureSession.start(
        url: Uri.parse('https://example.com/api'),
        method: 'POST',
      );
      expect(session.shouldRecord, isTrue);
      expect(session.shouldCaptureHeaders, isFalse);
      expect(session.shouldCaptureBodies, isFalse);

      await pushReplayState(active);
      session.finish(
        statusCode: 200,
        requestHeaders: {
          'content-type': ['application/json'],
        },
        responseHeaders: {
          'content-type': ['application/json'],
        },
        requestBody: const CapturedBodyPayload.text('{"hello":"world"}'),
        responseBody: const CapturedBodyPayload.text('{"ok":true}'),
      );
      await flush();

      expectPayloads(headers: false, body: false);
      expect(onlyRecord().containsKey('responseHeaders'), isFalse);
      expect(onlyRecord().containsKey('responseBody'), isFalse);
    });

    group('and the 32-record queue', () {
      void captureMany(
        int count, {
        String url = 'https://example.com/api',
        Map<String, String>? requestHeaders,
        Map<String, String>? responseHeaders,
        String? requestBody,
        String? responseBody,
      }) {
        for (var i = 0; i < count; i++) {
          io.captureNetworkRequest(
            url: Uri.parse(url),
            method: 'GET',
            statusCode: 200,
            startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
            duration: const Duration(milliseconds: 10),
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            requestBody: requestBody,
            responseBody: responseBody,
          );
        }
      }

      test('calls without a payload are all sent', () async {
        await pushReplayState(active);
        captureMany(45);
        captureMany(
          45,
          requestHeaders: {},
          responseHeaders: {},
          requestBody: '',
          responseBody: '',
        );
        expect(PostHogNetworkCaptureQueue.instance.pendingRecordCount, 0);
        await flush();

        expect(networkCalls(), hasLength(90));
      });

      for (final (name, local, remote) in [
        ('app', false, true),
        ('project', true, false),
      ]) {
        test('headers that the $name turned off do not use the queue',
            () async {
          await io.setup(payloadConfig()
            ..sessionReplayConfig.captureNetworkHeaders = local);
          await pushReplayState({...active, 'remoteNetworkHeaders': remote});
          captureMany(45, requestHeaders: {'accept': '*/*'});
          expect(PostHogNetworkCaptureQueue.instance.pendingRecordCount, 0);
          await flush();

          expect(networkCalls(), hasLength(45));
        });
      }

      for (final (key, send) in [
        (
          'requestHeaders',
          () => captureMany(33, requestHeaders: {'accept': '*/*'}),
        ),
        (
          'responseHeaders',
          () => captureMany(33, responseHeaders: {'accept': '*/*'}),
        ),
        (
          'requestBody',
          () => captureMany(33,
              url: 'https://api.segment.io/x', requestBody: '{"a":1}'),
        ),
        (
          'responseBody',
          () => captureMany(33,
              url: 'https://api.segment.io/x', responseBody: '{"a":1}'),
        ),
      ]) {
        test('calls that record $key keep the cap', () async {
          await pushReplayState(active);
          send();
          await flush();

          expect(networkCalls(), hasLength(32));
          expect(networkCalls().map((c) => (c.arguments as Map).keys),
              everyElement(contains(key)));
        });
      }

      test('with a mask callback every call goes through the queue', () async {
        var callbackCalls = 0;
        await io.setup(payloadConfig()
          ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
            callbackCalls++;
            return request;
          });
        await pushReplayState(active);
        captureMany(33);
        await flush();

        expect(callbackCalls, 32);
        expect(networkCalls(), hasLength(32));
      });
    });

    test('gzip bytes forced into a String are still omitted', () async {
      await pushReplayState(active);
      final compressed = latin1.decode(gzip.encode(utf8.encode('{"ok":true}')));
      const headers = {
        'Content-Type': 'application/json',
        'Content-Encoding': 'gzip',
      };
      io.captureNetworkRequest(
        url: Uri.parse('https://example.com/api'),
        method: 'POST',
        statusCode: 200,
        startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
        duration: const Duration(milliseconds: 10),
        requestHeaders: headers,
        responseHeaders: headers,
        requestBody: compressed,
        responseBody: compressed,
      );
      await flush();

      expect(onlyRecord().containsKey('requestHeaders'), isTrue);
      expect(onlyRecord().containsKey('requestBody'), isFalse);
      expect(onlyRecord().containsKey('responseBody'), isFalse);
    });

    group('a record held behind a beforeSend event', () {
      late PostHogConfig config;
      late Completer<Object?> built;

      Future<void> holdCalls() async {
        built = Completer<Object?>();
        onMethodCall = (call) async =>
            call.method == 'buildEvent' ? await built.future : null;
        unawaited(io.capture(eventName: 'event'));
        await pumpEventQueue();
      }

      Future<void> release() async {
        built.complete({'uuid': 'u', 'event': 'event', 'properties': {}});
        await pumpEventQueue();
      }

      void captureTiming() => io.captureNetworkRequest(
            url: Uri.parse('https://example.com/api'),
            method: 'GET',
            startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
            duration: const Duration(milliseconds: 10),
          );

      List<String> sentMethods() => calls.map((c) => c.method).toList();

      setUp(() async {
        config = payloadConfig()..beforeSend = [(event) => event];
        await io.setup(config);
      });

      for (final (kind, send) in [
        ('full', () => capture(nowMs)),
        ('timing-only', captureTiming),
      ]) {
        for (final (method, call) in <(String, Future<void> Function())>[
          ('disable', () => io.optOut()),
          ('stopSessionRecording', () => io.stopSessionRecording()),
          ('reset', () => io.reset()),
          ('close', () => io.close()),
        ]) {
          test('is dropped when it is $kind and $method is called', () async {
            await pushReplayState(active);
            await holdCalls();
            send();
            await flush();
            expect(networkCalls(), isEmpty);

            unawaited(call());
            await release();

            expect(
                sentMethods(), containsAllInOrder(['sendBuiltEvent', method]));
            expect(networkCalls(), isEmpty);
          });
        }
      }

      for (final (option, keepsHeaders, keepsBody, turnOff) in [
        (
          'captureNetworkHeaders',
          false,
          true,
          () => config.sessionReplayConfig.captureNetworkHeaders = false,
        ),
        (
          'captureNetworkBodies',
          true,
          false,
          () => config.sessionReplayConfig.captureNetworkBodies = false,
        ),
      ]) {
        test('loses only what $option off removes', () async {
          await pushReplayState(active);
          await holdCalls();
          io.captureNetworkRequest(
            url: Uri.parse('https://example.com/api'),
            method: 'POST',
            startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
            duration: const Duration(milliseconds: 10),
            requestHeaders: {'x-request-id': '1'},
            responseHeaders: {'x-request-id': '2'},
            requestBody: '{"hello":"world"}',
            responseBody: '{"ok":true}',
          );
          await flush();
          turnOff();
          await release();

          final record = onlyRecord();
          expect(record.containsKey('requestHeaders'), keepsHeaders);
          expect(record.containsKey('responseHeaders'), keepsHeaders);
          expect(record.containsKey('requestBody'), keepsBody);
          expect(record.containsKey('responseBody'), keepsBody);
        });
      }

      test('is dropped when captureNetworkTelemetry is turned off', () async {
        await pushReplayState(active);
        await holdCalls();
        capture(nowMs);
        await flush();
        config.sessionReplayConfig.captureNetworkTelemetry = false;
        await release();

        expect(networkCalls(), isEmpty);
      });

      test('keeps its payload and its place when nothing changed', () async {
        await pushReplayState(active);
        await holdCalls();
        capture(nowMs);
        await flush();
        unawaited(io.identify(userId: 'user'));
        await release();

        expect(sentMethods(), [
          'setup',
          'setup',
          'buildEvent',
          'sendBuiltEvent',
          'sendNetworkEvent',
          'identify',
        ]);
        expectPayloads(headers: true, body: true);
      });

      for (final (name, push) in <(String, Future<void> Function())>[
        ('the replay state is still unknown', () async {}),
        ('replay becomes active', () => pushReplayState(active)),
      ]) {
        test('keeps cold-start timing when $name', () async {
          await holdCalls();
          capture(nowMs);
          await flush();
          await push();
          await release();

          expectPayloads(headers: false, body: false);
        });
      }

      test('is not kept when replay was inactive as the request finished',
          () async {
        await pushReplayState(inactive);
        await holdCalls();
        captureTiming();
        await pushReplayState(active);
        await release();

        expect(networkCalls(), isEmpty);
      });

      test('is dropped when a mask is set while the state is unknown',
          () async {
        await holdCalls();
        capture(nowMs);
        await flush();
        config.sessionReplayConfig.maskCapturedNetworkRequest =
            (request) => request;
        await release();

        expect(networkCalls(), isEmpty);
      });

      group('and the queue limits', () {
        Future<void> captureOneByOne(int count) async {
          for (var i = 0; i < count; i++) {
            capture(nowMs);
            await flush();
          }
        }

        final fillingHeaders = {
          'x': 'a' * (maxPendingNetworkCaptureBodyBytes - 1),
        };

        Future<void> fillByteLimit() async {
          io.captureNetworkRequest(
            url: Uri.parse('https://example.com/filling'),
            method: 'GET',
            startTime: DateTime.fromMillisecondsSinceEpoch(nowMs),
            duration: const Duration(milliseconds: 10),
            requestHeaders: fillingHeaders,
          );
          await flush();
        }

        List<Object?> sentUrls() => [
              for (final call in networkCalls()) (call.arguments as Map)['url'],
            ];

        test('does not count toward the 32 records', () async {
          await pushReplayState(active);
          await holdCalls();
          await captureOneByOne(40);
          await release();

          expect(networkCalls(), hasLength(40));
        });

        test('counts its bytes until it is sent', () async {
          await pushReplayState(active);
          await holdCalls();
          await fillByteLimit();
          await captureOneByOne(1);
          await release();
          expect(sentUrls(), ['https://example.com/filling']);

          calls.clear();
          await captureOneByOne(1);
          expect(sentUrls(), ['https://example.com/api']);
        });

        test('does not count without headers and body', () async {
          config.sessionReplayConfig.maskCapturedNetworkRequest =
              (request) => request;
          await pushReplayState(active);
          await holdCalls();
          for (var i = 0; i < 40; i++) {
            captureTiming();
            await flush();
          }
          await fillByteLimit();
          captureTiming();
          await flush();
          await release();

          expect(networkCalls(), hasLength(42));
        });

        test('frees its bytes when the gate drops it', () async {
          await pushReplayState(active);
          await holdCalls();
          await fillByteLimit();
          config.sessionReplayConfig.captureNetworkTelemetry = false;
          await release();
          expect(networkCalls(), isEmpty);

          config.sessionReplayConfig.captureNetworkTelemetry = true;
          await captureOneByOne(1);
          expect(networkCalls(), hasLength(1));
        });

        test('frees its bytes when the channel call fails', () async {
          await pushReplayState(active);
          await holdCalls();
          await fillByteLimit();
          onMethodCall = (call) async => call.method == 'sendNetworkEvent'
              ? throw PlatformException(code: 'boom')
              : null;
          await release();
          expect(networkCalls(), hasLength(1));

          await captureOneByOne(1);
          expect(networkCalls(), hasLength(2));
        });

        test('does not use up the limits after close()', () async {
          await pushReplayState(active);
          await holdCalls();
          await fillByteLimit();
          unawaited(io.close());
          final setup = io.setup(config);
          await release();
          await setup;
          expect(networkCalls(), isEmpty);

          await pushReplayState({...active, 'lifecycleGeneration': 2});
          await captureOneByOne(1);
          expect(sentUrls(), ['https://example.com/api']);

          calls.clear();
          await holdCalls();
          await fillByteLimit();
          await captureOneByOne(1);
          await release();
          expect(sentUrls(), ['https://example.com/filling']);
        });

        test('counts when it comes from an HTTP adapter', () async {
          final previousPlatform = PosthogFlutterPlatformInterface.instance;
          PosthogFlutterPlatformInterface.instance = io;
          try {
            await Posthog().setup(config);
            await pushReplayState(active);
            await holdCalls();
            PostHogNetworkCaptureSession.start(
              url: Uri.parse('https://example.com/filling'),
              method: 'POST',
            ).finish(
              requestHeaders: {
                for (final entry in fillingHeaders.entries)
                  entry.key: [entry.value],
              },
            );
            await flush();
            await captureOneByOne(1);
            await release();

            expect(sentUrls(), ['https://example.com/filling']);
          } finally {
            await Posthog().close();
            PosthogFlutterPlatformInterface.instance = previousPlatform;
          }
        });
      });

      group('and work started by beforeSend', () {
        late PosthogFlutterPlatformInterface previousPlatform;

        Map<String, Object?> builtEvent() =>
            {'uuid': 'u', 'event': 'event', 'properties': {}};

        PostHogNetworkCaptureSession startRequest() =>
            PostHogNetworkCaptureSession.start(
              url: Uri.parse('https://example.com/api'),
              method: 'POST',
            );

        setUp(() {
          previousPlatform = PosthogFlutterPlatformInterface.instance;
          PosthogFlutterPlatformInterface.instance = io;
        });

        tearDown(() async {
          await Posthog().close();
          PosthogFlutterPlatformInterface.instance = previousPlatform;
        });

        for (final (kind, body) in [
          ('full', const CapturedBodyPayload.text('{"hello":"world"}')),
          ('timing-only', null),
        ]) {
          test('waits behind reset() when it is $kind', () async {
            late void Function(void Function()) runInHookZone;
            config.beforeSend = [
              (event) {
                runInHookZone = Zone.current.bindUnaryCallback((f) => f());
                return event;
              }
            ];
            await Posthog().setup(config);
            await pushReplayState(active);
            onMethodCall = (call) async =>
                call.method == 'buildEvent' ? builtEvent() : null;
            await io.capture(eventName: 'first');
            final hookRequest = startRequest();

            await holdCalls();
            calls.clear();
            // Schedules the queue drain that the next request then joins.
            runInHookZone(() => hookRequest.finish(
                  requestBody: const CapturedBodyPayload.text('from the hook'),
                ));
            unawaited(io.reset());
            if (body != null) {
              startRequest().finish(requestBody: body);
            } else {
              runInHookZone(() => startRequest().finish());
            }
            await flush();
            expect(networkCalls(), isEmpty);
            await release();

            expect(
              sentMethods().where((m) => m != 'getSessionReplayState'),
              ['sendBuiltEvent', 'reset', 'sendNetworkEvent'],
            );
          });
        }

        for (final (path, padding) in [
          ('on the main isolate', ''),
          ('after the worker', 'a' * defaultWorkerOffloadThresholdBytes),
        ]) {
          test('does not let a mask call overtake reset() $path', () async {
            late void Function(void Function()) runInHookZone;
            var maskCalls = 0;
            config
              ..beforeSend = [
                (event) {
                  runInHookZone = Zone.current.bindUnaryCallback((f) => f());
                  return event;
                }
              ]
              ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
                maskCalls++;
                unawaited(io.capture(eventName: 'from the mask'));
                return request;
              };
            await Posthog().setup(config);
            await pushReplayState(active);
            onMethodCall = (call) async =>
                call.method == 'buildEvent' ? builtEvent() : null;
            await io.capture(eventName: 'first');
            final hookRequest = startRequest();

            await holdCalls();
            calls.clear();
            runInHookZone(() => hookRequest.finish());
            unawaited(io.reset());
            startRequest().finish(
              requestBody: CapturedBodyPayload.text('{"pad":"$padding"}'),
            );
            await flush();
            expect(maskCalls, 1);
            expect(sentMethods(), isEmpty);
            await release();

            expect(
              sentMethods().where((m) =>
                  m != 'getSessionReplayState' && m != 'sendNetworkEvent'),
              ['sendBuiltEvent', 'reset', 'buildEvent', 'sendBuiltEvent'],
            );
          });
        }

        test('waits for the event, unlike calls made in beforeSend', () async {
          var nested = false;
          config.beforeSend = [
            (event) {
              if (!nested) {
                nested = true;
                startRequest().finish();
                unawaited(io.identify(userId: 'user'));
                unawaited(io.capture(eventName: 'nested'));
              }
              return event;
            }
          ];
          await Posthog().setup(config);
          await pushReplayState(active);
          onMethodCall =
              (call) async => call.method == 'buildEvent' ? builtEvent() : null;
          calls.clear();
          await io.capture(eventName: 'outer');
          await pumpEventQueue();

          expect(sentMethods(), [
            'buildEvent',
            'identify',
            'buildEvent',
            'sendBuiltEvent',
            anyOf('sendBuiltEvent', 'sendNetworkEvent'),
            anyOf('sendBuiltEvent', 'sendNetworkEvent'),
          ]);
          expect(networkCalls(), hasLength(1));
        });
      });

      group('and a changed mask', () {
        PostHogCapturedNetworkRequest? mask(PostHogCapturedNetworkRequest r) =>
            r..url = 'https://example.com/masked';
        PostHogCapturedNetworkRequest? otherMask(
                PostHogCapturedNetworkRequest r) =>
            r;
        PostHogNetworkCaptureSession adapterSession() =>
            PostHogNetworkCaptureSession.start(
              url: Uri.parse('https://example.com/api'),
              method: 'POST',
            );

        for (final (source, send) in [
          ('a manual call with a payload', () => capture(nowMs)),
          ('a manual timing-only call', captureTiming),
          (
            'an HTTP adapter with a payload',
            () => adapterSession().finish(
                  requestBody:
                      const CapturedBodyPayload.text('{"hello":"world"}'),
                ),
          ),
          ('a timing-only HTTP adapter', () => adapterSession().finish()),
        ]) {
          for (final (change, before, after, sent) in [
            ('set', null, mask, false),
            ('replaced', mask, otherMask, false),
            ('kept', mask, mask, true),
            ('removed', mask, null, true),
          ]) {
            test('of $source is ${sent ? 'sent' : 'dropped'} when $change',
                () async {
              final previousPlatform = PosthogFlutterPlatformInterface.instance;
              PosthogFlutterPlatformInterface.instance = io;
              try {
                config.sessionReplayConfig.maskCapturedNetworkRequest = before;
                await Posthog().setup(config);
                await pushReplayState(active);
                await holdCalls();
                send();
                await flush();
                config.sessionReplayConfig.maskCapturedNetworkRequest = after;
                await release();

                expect(networkCalls().map((c) => (c.arguments as Map)['url']),
                    sent ? ['https://example.com/masked'] : isEmpty);
              } finally {
                await Posthog().close();
                PosthogFlutterPlatformInterface.instance = previousPlatform;
              }
            });
          }
        }

        test('is sent when the same method is torn off again', () async {
          final masker = _Masker();
          config.sessionReplayConfig.maskCapturedNetworkRequest = masker.mask;
          await pushReplayState(active);
          await holdCalls();
          capture(nowMs);
          await flush();
          config.sessionReplayConfig.maskCapturedNetworkRequest = masker.mask;
          await release();

          expect(onlyRecord()['url'], 'https://example.com/masked');
        });
      });

      test('of an HTTP adapter is not kept when it finished while inactive',
          () async {
        final previousPlatform = PosthogFlutterPlatformInterface.instance;
        PosthogFlutterPlatformInterface.instance = io;
        try {
          await Posthog().setup(config);
          await pushReplayState(inactive);
          await holdCalls();
          PostHogNetworkCaptureSession.start(
            url: Uri.parse('https://example.com/api'),
            method: 'GET',
          ).finish(statusCode: 200);
          await pushReplayState(active);
          await release();

          expect(networkCalls(), isEmpty);
        } finally {
          await Posthog().close();
          PosthogFlutterPlatformInterface.instance = previousPlatform;
        }
      });

      test('of an HTTP adapter is dropped by optOut()', () async {
        final previousPlatform = PosthogFlutterPlatformInterface.instance;
        PosthogFlutterPlatformInterface.instance = io;
        try {
          await Posthog().setup(config);
          await pushReplayState(active);
          await holdCalls();
          for (final body in [
            null,
            const CapturedBodyPayload.text('{"hello":"world"}'),
          ]) {
            PostHogNetworkCaptureSession.start(
              url: Uri.parse('https://example.com/api'),
              method: 'POST',
            ).finish(statusCode: 200, requestBody: body);
          }
          await flush();
          unawaited(Posthog().optOut());
          await release();

          expect(sentMethods(), contains('disable'));
          expect(networkCalls(), isEmpty);
        } finally {
          await Posthog().close();
          PosthogFlutterPlatformInterface.instance = previousPlatform;
        }
      });
    });
  });

  group('an engine without setup()', () {
    PostHogConfig config({bool telemetry = true, bool mask = false}) =>
        PostHogConfig('test_project_token')
          ..sessionReplayConfig.captureNetworkTelemetry = telemetry
          ..sessionReplayConfig.maskCapturedNetworkRequest =
              mask ? (request) => request : null;

    for (final (name, replayConfig, restricts) in [
      ('nothing', config(), false),
      ('a mask callback', config(mask: true), true),
      ('telemetry off', config(telemetry: false), true),
      ('both', config(telemetry: false, mask: true), true),
    ]) {
      test('setup() with $name sends restrictsNetworkRecords $restricts',
          () async {
        await PosthogFlutterIO().setup(replayConfig);

        final setup = calls.singleWhere((c) => c.method == 'setup');
        expect((setup.arguments as Map)['restrictsNetworkRecords'], restricts);
      });
    }

    test('hasConfig tells whether this isolate called setup()', () async {
      final previousPlatform = PosthogFlutterPlatformInterface.instance;
      final io = PosthogFlutterIO();
      PosthogFlutterPlatformInterface.instance = io;
      addTearDown(() async {
        await Posthog().close();
        PosthogFlutterPlatformInterface.instance = previousPlatform;
      });
      const active = {
        'isActive': true,
        'replayActivationGeneration': 1,
        'stopGeneration': 0,
        'lifecycleGeneration': 0,
        'remoteNetworkTiming': true,
      };
      final url = Uri.parse('https://example.com/bootstrap?token=abc');
      Future<List<Object?>> sendBoth() async {
        calls.clear();
        io.captureNetworkRequest(
          url: url,
          method: 'GET',
          startTime: start,
          duration: const Duration(milliseconds: 10),
        );
        PostHogNetworkCaptureSession.start(url: url, method: 'GET')
            .finish(statusCode: 200);
        await flush();
        return [
          for (final call in networkCalls())
            (call.arguments as Map)['hasConfig'],
        ];
      }

      await Posthog().close();
      PostHogNetworkCaptureState.instance.resetForTesting();
      PostHogNetworkCaptureState.instance.clockForTesting =
          () => start.millisecondsSinceEpoch;
      await pushReplayState(active);
      expect(Posthog().config, isNull);
      expect(await sendBoth(), [false, false]);

      var callbackCalls = 0;
      await Posthog().setup(PostHogConfig('test_project_token')
        ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
          callbackCalls++;
          return request;
        });
      await pushReplayState(active);
      expect(await sendBoth(), [true, true]);
      expect(callbackCalls, 2);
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

class _Masker {
  PostHogCapturedNetworkRequest? mask(PostHogCapturedNetworkRequest request) =>
      request..url = 'https://example.com/masked';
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
