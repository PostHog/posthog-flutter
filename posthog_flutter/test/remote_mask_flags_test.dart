import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' hide ImageInfo;
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_flutter_io.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/posthog_internal_events.dart';
import 'package:posthog_flutter/src/posthog_widget.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/native_communicator.dart';
import 'package:posthog_flutter/src/replay/screenshot/screenshot_capturer.dart';

import 'replay_capture_settle.dart' show settleUntil;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('posthog_flutter');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final controller = PostHogMaskController.instance;
  late PosthogFlutterPlatformInterface previousPlatform;
  late Map<String, Object?> nativeState;

  PostHogSessionReplayConfig localConfig({
    bool texts = false,
    bool images = false,
  }) =>
      PostHogSessionReplayConfig()
        ..maskAllTexts = texts
        ..maskAllImages = images;

  setUp(() {
    previousPlatform = PosthogFlutterPlatformInterface.instance;
    PosthogFlutterPlatformInterface.instance = PosthogFlutterIO();
    nativeState = {'isActive': true, 'sessionId': 'session-a'};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getSessionReplayState') return nativeState;
      return null;
    });
  });

  tearDown(() async {
    controller.refreshParsers(null);
    await Posthog().close();
    messenger.setMockMethodCallHandler(channel, null);
    PosthogFlutterPlatformInterface.instance = previousPlatform;
  });

  group('getSessionReplayState', () {
    test('reads the mask flags native resolved', () async {
      nativeState = {
        ...nativeState,
        'maskAllTexts': true,
        'maskAllImages': false
      };
      final state = await NativeCommunicator().getSessionReplayState();
      expect(state.maskAllTexts, isTrue);
      expect(state.maskAllImages, isFalse);
    });

    test('returns null flags when the keys are absent', () async {
      final state = await NativeCommunicator().getSessionReplayState();
      expect(state.maskAllTexts, isNull);
      expect(state.maskAllImages, isNull);
    });

    test('returns null flags for null and non-bool values', () async {
      nativeState = {...nativeState, 'maskAllTexts': null, 'maskAllImages': 1};
      final state = await NativeCommunicator().getSessionReplayState();
      expect(state.maskAllTexts, isNull);
      expect(state.maskAllImages, isNull);
    });
  });

  group('applyNativeMask', () {
    test('absent, null values leave the local flags', () {
      controller.refreshParsers(localConfig());
      expect(controller.applyNativeMask(null, null), isFalse);
      expect(controller.maskAllTexts, isFalse);
      expect(controller.maskAllImages, isFalse);
    });

    test('native true over local false masks and registers parsers', () {
      controller.refreshParsers(localConfig());
      expect(controller.parsers, isEmpty);

      expect(controller.applyNativeMask(true, true), isTrue);

      expect(controller.maskAllTexts, isTrue);
      expect(controller.maskAllImages, isTrue);
      expect(controller.parsers, containsPair('RenderParagraph', anything));
      expect(controller.parsers, containsPair('RenderImage', anything));
    });

    test('native false never unmasks a local true', () {
      controller.refreshParsers(localConfig(texts: true, images: true));
      expect(controller.applyNativeMask(false, false), isFalse);
      expect(controller.maskAllTexts, isTrue);
      expect(controller.maskAllImages, isTrue);
      expect(controller.parsers, containsPair('RenderParagraph', anything));
    });

    test('a looser native value follows native without tightening', () {
      controller.refreshParsers(localConfig());
      controller.applyNativeMask(true, true);

      expect(controller.applyNativeMask(false, false), isFalse);

      expect(controller.maskAllTexts, isFalse);
      expect(controller.maskAllImages, isFalse);
      expect(controller.parsers, isEmpty);
    });

    test('a null flag keeps the last native value', () {
      controller.refreshParsers(localConfig());
      controller.applyNativeMask(true, true);
      final epoch = controller.maskEpoch;

      expect(controller.applyNativeMask(null, null), isFalse);

      expect(controller.maskAllTexts, isTrue);
      expect(controller.maskAllImages, isTrue);
      expect(controller.maskEpoch, epoch);
    });

    test('images off to on alone bumps the epoch', () {
      controller.refreshParsers(localConfig());
      final epoch = controller.maskEpoch;

      expect(controller.applyNativeMask(null, true), isTrue);

      expect(controller.maskAllTexts, isFalse);
      expect(controller.maskAllImages, isTrue);
      expect(controller.maskEpoch, epoch + 1);
    });

    test('setup with a looser local config resets the effective flags', () {
      controller.refreshParsers(localConfig());
      controller.applyNativeMask(true, true);

      controller.refreshParsers(localConfig());

      expect(controller.maskAllTexts, isFalse);
      expect(controller.maskAllImages, isFalse);
      expect(controller.parsers, isEmpty);
    });
  });

  group('screenshot capturer', () {
    late ScreenshotCapturer capturer;

    ImageInfo frame({int? maskEpoch}) => ImageInfo(
          1,
          0,
          0,
          10,
          10,
          false,
          Uint8List(0),
          sessionId: 'session-a',
          generation: 0,
          maskEpoch: maskEpoch,
        );

    setUp(() async {
      final config = PostHogConfig('test_project_token');
      config.sessionReplayConfig
        ..maskAllTexts = false
        ..maskAllImages = false;
      await Posthog().setup(config);
      controller.refreshParsers(config.sessionReplayConfig);
      capturer = ScreenshotCapturer(config);
    });

    test('off to on bumps the epoch and drops older frames', () async {
      await capturer.captureScreenshot();
      final epoch = controller.maskEpoch;
      final older = frame(maskEpoch: epoch);
      expect(capturer.sessionStillCurrent(older), isTrue);

      nativeState = {...nativeState, 'maskAllTexts': true};
      await capturer.captureScreenshot();

      expect(controller.maskEpoch, epoch + 1);
      expect(capturer.sessionStillCurrent(older), isFalse);
      expect(
        capturer.sessionStillCurrent(frame(maskEpoch: controller.maskEpoch)),
        isTrue,
      );
    });

    test('maskEpochOnlyStale is true for a same-session frame after a bump',
        () async {
      await capturer.captureScreenshot();
      final older = frame(maskEpoch: controller.maskEpoch);
      expect(capturer.maskEpochOnlyStale(older), isFalse);

      nativeState = {...nativeState, 'maskAllTexts': true};
      await capturer.captureScreenshot();

      expect(capturer.maskEpochOnlyStale(older), isTrue);
      expect(
        capturer.maskEpochOnlyStale(frame(maskEpoch: controller.maskEpoch)),
        isFalse,
      );
    });

    test('maskEpochOnlyStale is false for a frame with a null epoch', () async {
      final placeholder = frame();
      nativeState = {...nativeState, 'maskAllImages': true};
      await capturer.captureScreenshot();

      expect(capturer.maskEpochOnlyStale(placeholder), isFalse);
    });

    test('maskEpochOnlyStale is false for a frame from an older generation',
        () async {
      await capturer.captureScreenshot();
      final older = frame(maskEpoch: controller.maskEpoch);

      nativeState = {...nativeState, 'maskAllTexts': true};
      await capturer.captureScreenshot();
      capturer.resetSessionStateIfNeeded(null, force: true);

      expect(controller.maskEpoch, isNot(older.maskEpoch));
      expect(capturer.maskEpochOnlyStale(older), isFalse);
    });

    test('maskEpochOnlyStale is false for a frame from another replay session',
        () async {
      await capturer.captureScreenshot();
      final older = frame(maskEpoch: controller.maskEpoch);

      nativeState = {
        ...nativeState,
        'sessionId': 'session-b',
        'maskAllTexts': true,
      };
      await capturer.captureScreenshot();

      expect(capturer.debugReplaySessionId, 'session-b');
      expect(controller.maskEpoch, isNot(older.maskEpoch));
      expect(capturer.maskEpochOnlyStale(older), isFalse);
    });

    test('an unchanged or looser flag does not bump the epoch', () async {
      nativeState = {...nativeState, 'maskAllTexts': true};
      await capturer.captureScreenshot();
      final epoch = controller.maskEpoch;

      await capturer.captureScreenshot();
      nativeState = {...nativeState, 'maskAllTexts': false};
      await capturer.captureScreenshot();

      expect(controller.maskEpoch, epoch);
      expect(controller.maskAllTexts, isFalse);
    });

    test('a frame with a null epoch survives a bump', () async {
      final placeholder = frame();
      nativeState = {...nativeState, 'maskAllImages': true};
      await capturer.captureScreenshot();

      expect(capturer.sessionStillCurrent(placeholder), isTrue);
    });

    test('refreshParsers drops frames built against the previous parsers',
        () async {
      nativeState = {...nativeState, 'maskAllTexts': true};
      await capturer.captureScreenshot();
      final inFlight = frame(maskEpoch: controller.maskEpoch);

      controller.refreshParsers(localConfig());

      expect(controller.maskAllTexts, isFalse);
      expect(capturer.sessionStillCurrent(inFlight), isFalse);
    });

    testWidgets(
        'off to on clears the snapshot state so a static screen resends',
        (tester) async {
      await tester.pumpWidget(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 40,
            height: 40,
            child: RepaintBoundary(
              key: controller.containerKey,
              child: const ColoredBox(color: Color(0xFF00FF00)),
            ),
          ),
        ),
      );

      Future<void> tick() async {
        await settle(tester, capturer.captureScreenshot());
      }

      await tick();
      final before = capturer.debugLastTargetStatus!;
      before.imageBytesHash = 42;
      before.sentMetaEvent = true;

      nativeState = {...nativeState, 'maskAllTexts': true};
      await tick();

      final after = capturer.debugLastTargetStatus!;
      expect(identical(after, before), isFalse);
      expect(after.imageBytesHash, isNull);
      expect(after.sentMetaEvent, isFalse);
    });

    testWidgets('setup during a capture drops the frame it was building',
        (tester) async {
      await tester.pumpWidget(textTree(controller.containerKey));
      nativeState = {...nativeState, 'maskAllTexts': true};
      final capture = capturer.captureScreenshot();
      for (var i = 0; i < 20 && !controller.maskAllTexts; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)));
      }
      expect(controller.maskAllTexts, isTrue);

      controller.refreshParsers(localConfig());
      final frame = await settle(tester, capture);

      expect(frame, isNotNull);
      expect(capturer.sessionStillCurrent(frame!), isFalse);
    });

    testWidgets('a captured frame carries the current mask epoch',
        (tester) async {
      await tester.pumpWidget(textTree(controller.containerKey));
      nativeState = {...nativeState, 'maskAllTexts': true};

      final frame = await settle(tester, capturer.captureScreenshot());

      expect(frame, isNotNull);
      expect(frame!.maskEpoch, controller.maskEpoch);
    });

    testWidgets('a native-only flag masks the captured frame', (tester) async {
      await tester.pumpWidget(textTree(controller.containerKey));
      final unmasked = await settle(tester, capturer.captureScreenshot());

      nativeState = {...nativeState, 'maskAllTexts': true};
      final masked = await settle(
        tester,
        ScreenshotCapturer(Posthog().config!).captureScreenshot(),
      );

      expect(unmasked, isNotNull);
      expect(masked, isNotNull);
      expect(masked!.imageBytes, isNot(equals(unmasked!.imageBytes)));
    });
  });

  group('PostHogWidget', () {
    testWidgets('a flag native turns on after the tick poll drops the frame',
        (tester) async {
      final sent = <Uint8List>[];
      var polls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getSessionReplayState') {
          final state = Map<String, Object?>.from(nativeState);
          if (++polls == 1) {
            nativeState = {...nativeState, 'maskAllTexts': true};
          }
          return state;
        }
        if (call.method == 'sendFullSnapshot') {
          sent.add((call.arguments as Map)['imageBytes'] as Uint8List);
        }
        return null;
      });
      final config = PostHogConfig('test_project_token')
        ..sessionReplay = true
        ..sessionReplayConfig.maskAllTexts = false
        ..sessionReplayConfig.maskAllImages = false;
      await Posthog().setup(config);

      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 80,
            height: 40,
            child: PostHogWidget(
              child: const Text(
                'secret',
                style: TextStyle(color: Color(0xFFFF0000)),
              ),
            ),
          ),
        ),
      ));
      await settleUntil(tester, () => sent.isNotEmpty);

      expect(sent, isNotEmpty);
      for (final bytes in sent) {
        expect(await hasRedPixel(tester, bytes), isFalse,
            reason: 'a frame built with unmasked text was sent');
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    });

    group('on a screen that never repaints', () {
      late List<MethodCall> calls;
      late PostHogConfig startedConfig;

      Iterable<MethodCall> callsTo(String method) =>
          calls.where((c) => c.method == method);

      Future<void> startStaticScreen(
        WidgetTester tester, {
        bool nativeMasksTexts = false,
        bool captureNativeScreens = false,
        Completer<void>? metaGate,
      }) async {
        calls = [];
        nativeState = {...nativeState, 'maskAllTexts': nativeMasksTexts};
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'getSessionReplayState') return nativeState;
          if (call.method == 'sendMetaEvent') await metaGate?.future;
          return null;
        });
        final config = PostHogConfig('test_project_token')
          ..sessionReplay = true
          ..sessionReplayConfig.maskAllTexts = false
          ..sessionReplayConfig.maskAllImages = false
          ..sessionReplayConfig.captureNativeScreens = captureNativeScreens;
        startedConfig = config;
        await Posthog().setup(config);
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 100,
            height: 100,
            child: PostHogWidget(
              child: const ColoredBox(color: Color(0xFF00FF00)),
            ),
          ),
        ));
        if (metaGate != null) {
          await settleUntil(tester, () => callsTo('sendMetaEvent').isNotEmpty);
          return;
        }
        await settleUntil(tester, () => callsTo('sendFullSnapshot').isNotEmpty);
        expect(callsTo('sendFullSnapshot'), isNotEmpty);
        calls.clear();
      }

      Future<void> idleTicks(WidgetTester tester, int count) async {
        for (var i = 0; i < count; i++) {
          await tester.pump(const Duration(seconds: 1));
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)));
        }
      }

      Future<void> unmount(WidgetTester tester) async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 1));
      }

      testWidgets('a flag turning on later records a fresh frame',
          (tester) async {
        await startStaticScreen(tester);

        nativeState = {...nativeState, 'maskAllTexts': true};
        await idleTicks(tester, 3);
        await settleUntil(tester, () => callsTo('sendFullSnapshot').isNotEmpty);

        expect(callsTo('getSessionReplayState'), isNotEmpty);
        expect(controller.maskAllTexts, isTrue);
        expect(callsTo('sendMetaEvent'), hasLength(1));
        expect(callsTo('sendFullSnapshot'), hasLength(1));
        final methods = calls.map((c) => c.method).toList();
        expect(methods.indexOf('sendMetaEvent'),
            lessThan(methods.indexOf('sendFullSnapshot')));
        await unmount(tester);
      });

      testWidgets('unchanged flags poll without recording a frame',
          (tester) async {
        await startStaticScreen(tester);

        await idleTicks(tester, 5);

        expect(callsTo('getSessionReplayState'), isNotEmpty);
        expect(callsTo('getSessionReplayState').length, lessThanOrEqualTo(5));
        expect(callsTo('sendMetaEvent'), isEmpty);
        expect(callsTo('sendFullSnapshot'), isEmpty);
        await unmount(tester);
      });

      testWidgets('a native occlusion episode stops the mask poll',
          (tester) async {
        await startStaticScreen(tester, captureNativeScreens: true);
        final state =
            tester.state<PostHogWidgetState>(find.byType(PostHogWidget));
        addTearDown(() {
          PostHogInternalEvents.nativeOcclusionActive = false;
          PostHogInternalEvents.nativeOcclusionEpisode = 0;
          PostHogInternalEvents.nativeBridgeFailed = false;
        });

        PostHogInternalEvents.nativeOcclusionActive = true;
        PostHogInternalEvents.nativeOcclusionEpisode = 1;
        PostHogInternalEvents.nativeOcclusionEvent.value++;
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 300)));
        await tester.pump();
        expect(state.debugFlutterCaptureSuppressed, isTrue);
        calls.clear();

        nativeState = {...nativeState, 'maskAllTexts': true};
        await idleTicks(tester, 4);

        expect(callsTo('getSessionReplayState'), isEmpty);
        expect(callsTo('sendFullSnapshot'), isEmpty);
        expect(controller.maskAllTexts, isFalse);
        await unmount(tester);
      });

      testWidgets('a slow native poll is not overlapped by later ticks',
          (tester) async {
        await startStaticScreen(tester);
        final pending = Completer<Map<String, Object?>>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'getSessionReplayState') return pending.future;
          return null;
        });

        await idleTicks(tester, 4);
        expect(callsTo('getSessionReplayState'), hasLength(1));

        pending.complete(nativeState);
        await idleTicks(tester, 1);
        expect(callsTo('getSessionReplayState').length, greaterThan(1));
        await unmount(tester);
      });

      testWidgets('a repeated setup mid-capture still records a static screen',
          (tester) async {
        final metaGate = Completer<void>();
        await startStaticScreen(tester, metaGate: metaGate);
        expect(callsTo('sendFullSnapshot'), isEmpty);

        await Posthog().setup(startedConfig);
        metaGate.complete();
        await idleTicks(tester, 8);

        expect(callsTo('sendMetaEvent').length, greaterThanOrEqualTo(2));
        expect(callsTo('sendFullSnapshot'), isNotEmpty);
        await unmount(tester);
      });

      testWidgets(
          'a repeated setup during a changed occlusion episode does not resample',
          (tester) async {
        final metaGate = Completer<void>();
        await startStaticScreen(tester, metaGate: metaGate);
        addTearDown(() {
          PostHogInternalEvents.nativeOcclusionActive = false;
          PostHogInternalEvents.nativeOcclusionEpisode = 0;
        });

        await Posthog().setup(startedConfig);
        PostHogInternalEvents.nativeOcclusionActive = true;
        PostHogInternalEvents.nativeOcclusionEpisode = 1;
        metaGate.complete();
        await idleTicks(tester, 8);

        expect(callsTo('sendMetaEvent'), hasLength(1));
        expect(callsTo('sendFullSnapshot'), isEmpty);
        await unmount(tester);
      });

      testWidgets('a flag turning off does not record a frame', (tester) async {
        await startStaticScreen(tester, nativeMasksTexts: true);
        expect(controller.maskAllTexts, isTrue);

        nativeState = {...nativeState, 'maskAllTexts': false};
        await idleTicks(tester, 5);

        expect(callsTo('getSessionReplayState'), isNotEmpty);
        expect(controller.maskAllTexts, isFalse);
        expect(callsTo('sendMetaEvent'), isEmpty);
        expect(callsTo('sendFullSnapshot'), isEmpty);
        await unmount(tester);
      });
    });
  });
}

Future<bool> hasRedPixel(WidgetTester tester, Uint8List png) async {
  final pixels = (await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(png);
    final image = (await codec.getNextFrame()).image;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    codec.dispose();
    return data!.buffer.asUint8List();
  }))!;
  for (var i = 0; i < pixels.length; i += 4) {
    if (pixels[i] > 200 && pixels[i + 1] < 50 && pixels[i + 2] < 50) {
      return true;
    }
  }
  return false;
}

Widget textTree(GlobalKey key) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 80,
          height: 40,
          child: RepaintBoundary(
            key: key,
            child: const Text(
              'secret',
              style: TextStyle(color: Color(0xFFFF0000)),
            ),
          ),
        ),
      ),
    );

Future<ImageInfo?> settle(
  WidgetTester tester,
  Future<ImageInfo?> capture,
) async {
  var done = false;
  capture.whenComplete(() => done = true);
  for (var i = 0; i < 100 && !done; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  return capture;
}
