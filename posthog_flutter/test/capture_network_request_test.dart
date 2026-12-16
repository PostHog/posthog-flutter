import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/posthog.dart';
import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/posthog_desktop_app_info.dart';
import 'package:posthog_flutter/src/posthog_flutter_desktop.dart';
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('posthog_flutter');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? channelError;

  final start = DateTime.fromMillisecondsSinceEpoch(1700000000000);

  List<MethodCall> networkCalls() =>
      calls.where((c) => c.method == 'sendNetworkEvent').toList();

  Future<void> flush() => Future<void>.delayed(Duration.zero);

  setUp(() {
    calls.clear();
    channelError = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'sendNetworkEvent' && channelError != null) {
        throw channelError!;
      }
      return null;
    });
  });

  tearDown(() {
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
      });
    });

    test('removes credentials from the url', () async {
      io.captureNetworkRequest(
        url: Uri.parse('https://user:secret@example.com:8443/api?q=1#top'),
        method: 'GET',
        startTime: start,
        duration: const Duration(milliseconds: 5),
      );
      await flush();

      final args = networkCalls().single.arguments as Map;
      expect(args['url'], 'https://example.com:8443/api?q=1#top');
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
      await flush();

      expect(networkCalls(), hasLength(1));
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
  });

  group('Posthog.captureNetworkRequest', () {
    tearDown(() {
      PosthogFlutterPlatformInterface.instance = PosthogFlutterIO();
    });

    test('forwards every argument to the platform unchanged', () {
      final platform = _RecordingPlatform();
      PosthogFlutterPlatformInterface.instance = platform;
      final url = Uri.parse('https://example.com/api?q=1');

      Posthog().captureNetworkRequest(
        url: url,
        method: 'POST',
        statusCode: 201,
        startTime: start,
        duration: const Duration(milliseconds: 250),
        transferSize: 1024,
      );

      expect(platform.calls, hasLength(1));
      final call = platform.calls.single;
      expect(call.url, url);
      expect(call.method, 'POST');
      expect(call.statusCode, 201);
      expect(call.startTime, start);
      expect(call.duration, const Duration(milliseconds: 250));
      expect(call.transferSize, 1024);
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
  _NetworkCall(this.url, this.method, this.statusCode, this.startTime,
      this.duration, this.transferSize);

  final Uri url;
  final String method;
  final int? statusCode;
  final DateTime startTime;
  final Duration duration;
  final int? transferSize;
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
  }) {
    calls.add(_NetworkCall(
        url, method, statusCode, startTime, duration, transferSize));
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
  }) {
    throw StateError('boom');
  }
}
