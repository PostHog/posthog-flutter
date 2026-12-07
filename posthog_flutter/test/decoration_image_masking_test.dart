import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/screenshot/screenshot_capturer.dart'
    as replay;

import 'posthog_flutter_platform_interface_fake.dart';
import 'replay_capture_settle.dart';

class _TestImageProvider extends ImageProvider<_TestImageProvider> {
  _TestImageProvider(this.image);

  final ui.Image image;

  @override
  Future<_TestImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _TestImageProvider key,
    ImageDecoderCallback decode,
  ) =>
      OneFrameImageStreamCompleter(
        SynchronousFuture(ImageInfo(image: image.clone())),
      );
}

class _RuntimeBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async =>
      throw FlutterError('Unable to load asset: $key');
}

class _ServingBundle extends CachingAssetBundle {
  _ServingBundle(this.image);

  final ui.Image image;

  @override
  Future<ByteData> load(String key) async {
    if (key == 'AssetManifest.bin') {
      return const StandardMessageCodec().encodeMessage(<String, Object?>{})!;
    }
    return (await image.toByteData(format: ui.ImageByteFormat.png))!;
  }
}

class _CustomAssetImage extends AssetImage {
  const _CustomAssetImage(super.assetName);
}

void main() {
  const targetKey = ValueKey('decorated');
  const red = Color(0xffff0000);
  final controller = PostHogMaskController.instance;
  late ui.Image image;
  late ImageProvider provider;

  setUp(() {
    PosthogFlutterPlatformInterface.instance = PosthogFlutterPlatformFake();
    final recorder = ui.PictureRecorder();
    Canvas(
      recorder,
    ).drawRect(const Rect.fromLTWH(0, 0, 20, 20), Paint()..color = red);
    final picture = recorder.endRecording();
    image = picture.toImageSync(20, 20);
    picture.dispose();
    provider = _TestImageProvider(image);
  });

  tearDown(() async {
    image.dispose();
    controller.refreshParsers(null);
    await Posthog().close();
  });

  Future<void> setup({bool images = true}) async {
    final config = PostHogConfig('test_project_token');
    config.sessionReplayConfig
      ..maskAllTexts = false
      ..maskAllImages = images;
    await Posthog().setup(config);
    controller.refreshParsers(config.sessionReplayConfig);
  }

  Future<void> pumpTree(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      RepaintBoundary(
        key: controller.containerKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Material(
            color: Colors.white,
            child: Align(alignment: Alignment.topLeft, child: child),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  List<Rect> maskRects() {
    final elements = controller.getMaskElements(includeAllWidgets: true);
    expect(elements, isNotNull);
    return elements!
        .map(
          (element) => element.transform == null
              ? element.rect
              : MatrixUtils.transformRect(element.transform!, element.rect),
        )
        .toList();
  }

  Rect boundsOf(WidgetTester tester, Finder finder) {
    final renderObject = tester.renderObject<RenderBox>(finder);
    return MatrixUtils.transformRect(
      renderObject.getTransformTo(
        controller.containerKey.currentContext!.findRenderObject(),
      ),
      renderObject.paintBounds,
    );
  }

  DecorationImage decorationImage() => DecorationImage(image: provider);

  final decorated = <String, Widget Function()>{
    'BoxDecoration.image': () => Container(
          key: targetKey,
          width: 80,
          height: 60,
          decoration: BoxDecoration(image: decorationImage()),
        ),
    'a foreground BoxDecoration.image': () => Container(
          key: targetKey,
          width: 80,
          height: 60,
          foregroundDecoration: BoxDecoration(image: decorationImage()),
        ),
    'ShapeDecoration.image': () => Container(
          key: targetKey,
          width: 80,
          height: 60,
          decoration: ShapeDecoration(
            shape: const RoundedRectangleBorder(),
            image: decorationImage(),
          ),
        ),
    'CircleAvatar.backgroundImage': () =>
        CircleAvatar(key: targetKey, radius: 30, backgroundImage: provider),
    'CircleAvatar.foregroundImage': () =>
        CircleAvatar(key: targetKey, radius: 30, foregroundImage: provider),
    'Ink.image': () =>
        Ink.image(key: targetKey, image: provider, width: 80, height: 60),
    'Ink with a decoration image': () => Ink(
          key: targetKey,
          width: 80,
          height: 60,
          decoration: BoxDecoration(image: decorationImage()),
        ),
    'a Table row decoration image': () => SizedBox(
          key: targetKey,
          width: 80,
          child: Table(
            children: [
              TableRow(
                decoration: BoxDecoration(image: decorationImage()),
                children: const [SizedBox(height: 60)],
              ),
            ],
          ),
        ),
    'a DecoratedSliver image': () => SizedBox(
          key: targetKey,
          width: 80,
          height: 60,
          child: CustomScrollView(
            slivers: [
              DecoratedSliver(
                decoration: BoxDecoration(image: decorationImage()),
                sliver: const SliverToBoxAdapter(child: SizedBox(height: 60)),
              ),
            ],
          ),
        ),
  };

  for (final entry in decorated.entries) {
    testWidgets('masks ${entry.key}', (tester) async {
      await setup();
      await pumpTree(tester, entry.value());

      expect(find.byType(RawImage), findsNothing);
      expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));
    });

    testWidgets('leaves ${entry.key} visible when maskAllImages is off', (
      tester,
    ) async {
      await setup(images: false);
      await pumpTree(tester, entry.value());

      expect(maskRects(), isEmpty);
    });

    testWidgets('unmask reveals ${entry.key}', (tester) async {
      await setup();
      await pumpTree(tester, PostHogUnmaskWidget(child: entry.value()));

      final bounds = boundsOf(tester, find.byKey(targetKey));
      expect(maskRects().any((rect) => rect.overlaps(bounds)), isFalse);
    });
  }

  testWidgets('masks only the visible part of a scrolled DecoratedSliver',
      (tester) async {
    await setup();
    final scroll = ScrollController(initialScrollOffset: 250);
    addTearDown(scroll.dispose);
    await pumpTree(
      tester,
      SizedBox(
        width: 80,
        height: 100,
        child: CustomScrollView(controller: scroll, slivers: [
          DecoratedSliver(
            decoration: BoxDecoration(image: decorationImage()),
            sliver: const SliverToBoxAdapter(child: SizedBox(height: 300)),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 300)),
        ]),
      ),
    );

    expect(maskRects(), [const Rect.fromLTWH(0, 0, 80, 50)]);
  });

  Widget withImage(ImageProvider image) => Container(
        key: targetKey,
        width: 80,
        height: 60,
        decoration: BoxDecoration(
          image: DecorationImage(image: image, onError: (_, __) {}),
        ),
      );

  for (final entry in <String, ImageProvider>{
    'AssetImage': const AssetImage('assets/background.png'),
    'ExactAssetImage': const ExactAssetImage('assets/background.png'),
  }.entries) {
    testWidgets('leaves a bundled ${entry.key} decoration visible',
        (tester) async {
      await setup();
      await pumpTree(tester, withImage(entry.value));

      expect(maskRects(), isEmpty);
    });
  }

  testWidgets('masks a wrapped asset provider', (tester) async {
    await setup();
    await pumpTree(
      tester,
      withImage(
        const ResizeImage(AssetImage('assets/background.png'), width: 10),
      ),
    );

    expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));
  });

  testWidgets('masks a decoration animating from an image to a bundled asset',
      (tester) async {
    await setup();
    Widget animated(ImageProvider image) => AnimatedContainer(
          key: targetKey,
          duration: const Duration(seconds: 1),
          width: 80,
          height: 60,
          decoration: BoxDecoration(
            image: DecorationImage(image: image, onError: (_, __) {}),
          ),
        );
    await pumpTree(tester, animated(provider));
    await pumpTree(tester, animated(const AssetImage('assets/background.png')));
    await tester.pump(const Duration(milliseconds: 500));

    expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));

    await tester.pumpAndSettle();

    expect(maskRects(), isEmpty);
  });

  const asset = AssetImage('assets/background.png');
  DecorationImage assetImage() =>
      DecorationImage(image: asset, onError: (_, __) {});

  final bundled = <String, Widget Function()>{
    'ShapeDecoration': () => Container(
          width: 80,
          height: 60,
          decoration: ShapeDecoration(
            shape: const RoundedRectangleBorder(),
            image: assetImage(),
          ),
        ),
    'CircleAvatar': () => CircleAvatar(
          radius: 30,
          backgroundImage: asset,
          onBackgroundImageError: (_, __) {},
        ),
    'Ink': () => Ink(
          width: 80,
          height: 60,
          decoration: BoxDecoration(image: assetImage()),
        ),
    'a Table row': () => SizedBox(
          width: 80,
          child: Table(children: [
            TableRow(
              decoration: BoxDecoration(image: assetImage()),
              children: const [SizedBox(height: 60)],
            ),
          ]),
        ),
    'a DecoratedSliver': () => SizedBox(
          width: 80,
          height: 60,
          child: CustomScrollView(slivers: [
            DecoratedSliver(
              decoration: BoxDecoration(image: assetImage()),
              sliver: const SliverToBoxAdapter(child: SizedBox(height: 60)),
            ),
          ]),
        ),
  };

  for (final entry in bundled.entries) {
    testWidgets('leaves a bundled asset visible in ${entry.key}',
        (tester) async {
      await setup();
      await pumpTree(tester, entry.value());

      expect(maskRects(), isEmpty);
    });
  }

  final notBundled = <String, Widget Function()>{
    'an asset from another bundle': () =>
        withImage(AssetImage('photo.png', bundle: _RuntimeBundle())),
    'an exact asset from another bundle': () =>
        withImage(ExactAssetImage('photo.png', bundle: _RuntimeBundle())),
    'an asset under a DefaultAssetBundle override': () => DefaultAssetBundle(
          bundle: _RuntimeBundle(),
          child: withImage(const AssetImage('photo.png')),
        ),
    'a subclass of an asset provider': () =>
        withImage(const _CustomAssetImage('photo.png')),
  };

  for (final entry in notBundled.entries) {
    testWidgets('masks ${entry.key}', (tester) async {
      await setup();
      await pumpTree(tester, entry.value());

      expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));
    });
  }

  testWidgets('masks a Table when one row has a bundled asset and one an image',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      SizedBox(
        key: targetKey,
        width: 80,
        child: Table(children: [
          TableRow(
            decoration: BoxDecoration(image: assetImage()),
            children: const [SizedBox(height: 30)],
          ),
          TableRow(
            decoration: BoxDecoration(image: decorationImage()),
            children: const [SizedBox(height: 30)],
          ),
        ]),
      ),
    );

    expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));
  });

  Widget scrolled({
    required double offset,
    Axis direction = Axis.vertical,
    bool reverse = false,
    Clip clip = Clip.hardEdge,
    double leading = 0,
    double extent = 300,
    double trailing = 300,
    Widget? sliver,
    Widget? header,
  }) {
    final scroll = ScrollController(initialScrollOffset: offset);
    addTearDown(scroll.dispose);
    final horizontal = direction == Axis.horizontal;
    Widget box(double extent) => SizedBox(
          width: horizontal ? extent : null,
          height: horizontal ? null : extent,
        );
    return SizedBox(
      width: horizontal ? 100 : 80,
      height: horizontal ? 80 : 100,
      child: CustomScrollView(
        controller: scroll,
        scrollDirection: direction,
        reverse: reverse,
        clipBehavior: clip,
        slivers: [
          if (header != null) header,
          if (leading > 0) SliverToBoxAdapter(child: box(leading)),
          DecoratedSliver(
            decoration: BoxDecoration(
              image: DecorationImage(image: provider, fit: BoxFit.fill),
            ),
            sliver: sliver ?? SliverToBoxAdapter(child: box(extent)),
          ),
          if (trailing > 0) SliverToBoxAdapter(child: box(trailing)),
        ],
      ),
    );
  }

  testWidgets('masks the visible part of a horizontal DecoratedSliver',
      (tester) async {
    await setup();
    await pumpTree(tester, scrolled(offset: 250, direction: Axis.horizontal));

    expect(maskRects(), [const Rect.fromLTWH(0, 0, 50, 80)]);
  });

  testWidgets('masks the whole viewport for a reversed DecoratedSliver',
      (tester) async {
    await setup();
    await pumpTree(tester, scrolled(offset: 250, reverse: true));

    expect(maskRects(), [const Rect.fromLTWH(0, 0, 80, 100)]);
  });

  testWidgets('does not mask a DecoratedSliver that is scrolled away',
      (tester) async {
    await setup();
    await pumpTree(tester, scrolled(offset: 320));

    expect(maskRects(), isEmpty);
  });

  testWidgets(
      'masks the whole DecoratedSliver in a viewport that does not clip',
      (tester) async {
    await setup();
    await pumpTree(tester, scrolled(offset: 0, clip: Clip.none, leading: 60));

    expect(maskRects(), [const Rect.fromLTRB(0, -200, 80, 360)]);
  });

  Future<void> expectEveryImagePixelMasked(WidgetTester tester) async {
    final rects = maskRects();
    final boundary = controller.containerKey.currentContext!.findRenderObject()
        as RenderRepaintBoundary;

    var imagePixels = 0;
    final uncovered = <Offset>[];
    await tester.runAsync(() async {
      final frame = await boundary.toImage(pixelRatio: 1);
      try {
        final data =
            (await frame.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        for (var y = 0; y < frame.height; y++) {
          for (var x = 0; x < frame.width; x++) {
            if (data.getUint32((y * frame.width + x) * 4) != 0xff0000ff) {
              continue;
            }
            imagePixels++;
            final point = Offset(x + 0.5, y + 0.5);
            if (!rects.any((rect) => rect.contains(point))) {
              uncovered.add(point);
            }
          }
        }
      } finally {
        frame.dispose();
      }
    });

    expect(imagePixels, greaterThan(0));
    expect(uncovered, isEmpty);
  }

  for (final (name, direction, reverse) in [
    ('vertical', Axis.vertical, false),
    ('reversed vertical', Axis.vertical, true),
    ('horizontal', Axis.horizontal, false),
    ('reversed horizontal', Axis.horizontal, true),
  ]) {
    for (final (offset, clip) in [
      (0.0, Clip.none),
      (250.0, Clip.none),
      (0.0, Clip.hardEdge),
      (250.0, Clip.hardEdge),
    ]) {
      testWidgets(
          'covers every image pixel of a $name DecoratedSliver at offset '
          '$offset with $clip', (tester) async {
        await setup();
        await pumpTree(
          tester,
          Padding(
            padding: const EdgeInsets.all(250),
            child: scrolled(
              offset: offset,
              direction: direction,
              reverse: reverse,
              clip: clip,
              leading: 60,
            ),
          ),
        );
        await expectEveryImagePixelMasked(tester);
      });
    }
  }

  testWidgets(
      'covers every image pixel of a DecoratedSliver scrolled under a pinned '
      'header', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Padding(
        padding: const EdgeInsets.all(250),
        child: scrolled(
          offset: 150,
          header: const PinnedHeaderSliver(child: SizedBox(height: 30)),
        ),
      ),
    );

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'covers every image pixel of a decorated pinned header under another '
      'pinned header', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Padding(
        padding: const EdgeInsets.all(250),
        child: scrolled(
          offset: 45,
          header: const PinnedHeaderSliver(child: SizedBox(height: 30)),
          sliver: const PinnedHeaderSliver(child: SizedBox(height: 30)),
        ),
      ),
    );

    await expectEveryImagePixelMasked(tester);
  });

  for (final clip in [Clip.none, Clip.hardEdge]) {
    testWidgets(
        'covers every image pixel of a DecoratedSliver that fits the viewport '
        'with $clip', (tester) async {
      await setup();
      await pumpTree(
        tester,
        Padding(
          padding: const EdgeInsets.all(250),
          child: scrolled(offset: 0, clip: clip, extent: 40, trailing: 0),
        ),
      );

      await expectEveryImagePixelMasked(tester);
    });

    testWidgets(
        'covers every image pixel of a DecoratedSliver around a narrower '
        'sliver with $clip', (tester) async {
      await setup();
      await pumpTree(
        tester,
        Padding(
          padding: const EdgeInsets.all(250),
          child: scrolled(
            offset: 0,
            clip: clip,
            trailing: 0,
            sliver: const SliverConstrainedCrossAxis(
              maxExtent: 30,
              sliver: SliverToBoxAdapter(child: SizedBox(height: 40)),
            ),
          ),
        ),
      );

      await expectEveryImagePixelMasked(tester);
    });
  }

  testWidgets('masks an Ink with padding and no size', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Ink(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(image: decorationImage()),
        child: const SizedBox(width: 40, height: 40),
      ),
    );

    expect(maskRects(), [const Rect.fromLTWH(0, 0, 60, 60)]);
  });

  testWidgets('does not mask a decoration image on a box with no area',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      Container(
        width: 0,
        height: 60,
        decoration: BoxDecoration(image: decorationImage()),
      ),
    );

    expect(maskRects(), isEmpty);
  });

  testWidgets('a server maskAllImages masks a decoration image', (
    tester,
  ) async {
    await setup(images: false);
    controller.applyNativeMask(null, true);
    await pumpTree(tester, decorated['BoxDecoration.image']!());

    expect(maskRects(), contains(boundsOf(tester, find.byKey(targetKey))));
  });

  testWidgets('does not mask a decoration without an image', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 80,
            height: 60,
            decoration: const BoxDecoration(color: red),
            foregroundDecoration: const ShapeDecoration(
              shape: RoundedRectangleBorder(),
              color: red,
            ),
          ),
          const CircleAvatar(radius: 30, child: Text('AB')),
          Ink(width: 80, height: 60, color: red),
          Table(
            children: const [
              TableRow(
                decoration: BoxDecoration(color: red),
                children: [SizedBox(height: 60)],
              ),
            ],
          ),
        ],
      ),
    );

    expect(maskRects(), isEmpty);
  });

  testWidgets('keeps the decoration image mask whole under an unmasked child', (
    tester,
  ) async {
    await setup();
    await pumpTree(
      tester,
      Container(
        key: targetKey,
        width: 200,
        height: 100,
        alignment: Alignment.topLeft,
        decoration: BoxDecoration(image: decorationImage()),
        child: const PostHogUnmaskWidget(
          child: SizedBox(width: 40, height: 40),
        ),
      ),
    );

    expect(maskRects(), [boundsOf(tester, find.byKey(targetKey))]);
  });

  testWidgets('keeps Ink.image masked under an unmasked child that fills it', (
    tester,
  ) async {
    await setup();
    await pumpTree(
      tester,
      Ink.image(
        key: targetKey,
        image: provider,
        width: 80,
        height: 60,
        child: PostHogUnmaskWidget(
          child: InkWell(onTap: () {}, child: const SizedBox.expand()),
        ),
      ),
    );

    expect(maskRects(), [const Rect.fromLTWH(0, 0, 80, 60)]);
  });

  for (final (name, fit, alignment) in <(String, BoxFit, AlignmentGeometry)>[
    ('to the right', BoxFit.none, const Alignment(2, 0)),
    ('up and left', BoxFit.none, const Alignment(-3, -2)),
    ('below', BoxFit.none, const Alignment(0, 2.5)),
    (
      'by a directional alignment',
      BoxFit.scaleDown,
      const AlignmentDirectional(2, 2)
    ),
  ]) {
    testWidgets(
        'covers every pixel of a decoration image aligned outside its box '
        '$name', (tester) async {
      await setup();
      await pumpTree(
        tester,
        Padding(
          padding: const EdgeInsets.all(250),
          child: Container(
            width: 80,
            height: 60,
            decoration: BoxDecoration(
              image: DecorationImage(
                image: provider,
                fit: fit,
                alignment: alignment,
              ),
            ),
          ),
        ),
      );

      await expectEveryImagePixelMasked(tester);
    });
  }

  testWidgets(
      'keeps a decoration masked when its asset bundle changes to the default '
      'one', (tester) async {
    await setup();
    final served = _ServingBundle(image);
    Widget tree(AssetBundle bundle) => Padding(
          padding: const EdgeInsets.all(250),
          child: DefaultAssetBundle(
            bundle: bundle,
            child: Container(
              width: 80,
              height: 60,
              decoration: const BoxDecoration(
                image: DecorationImage(
                  image: AssetImage('private.png'),
                  fit: BoxFit.fill,
                ),
              ),
            ),
          ),
        );
    await tester.runAsync(() async {
      await pumpTree(tester, tree(served));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
    });
    expect(maskRects(), hasLength(1));

    await tester.runAsync(() async {
      await pumpTree(tester, tree(rootBundle));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
    });
    tester.takeException();

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets('a captured frame paints the mask over a decoration image', (
    tester,
  ) async {
    await setup();
    await pumpTree(
      tester,
      Container(
        key: targetKey,
        width: 80,
        height: 60,
        decoration: BoxDecoration(
          image: DecorationImage(image: provider, fit: BoxFit.fill),
        ),
      ),
    );
    final boundary = controller.containerKey.currentContext!.findRenderObject()
        as RenderRepaintBoundary;
    final center = boundsOf(tester, find.byKey(targetKey)).center;

    Future<int> pixelAt(ui.Image frame) async {
      final data = (await frame.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final ratio = frame.width / boundary.size.width;
      final x = (center.dx * ratio).floor();
      final y = (center.dy * ratio).floor();
      return data.getUint32((y * frame.width + x) * 4);
    }

    await tester.runAsync(() async {
      final raw = await boundary.toImage();
      try {
        expect(
          await pixelAt(raw),
          0xff0000ff,
          reason: 'The decoration image is painted in the raw frame',
        );
      } finally {
        raw.dispose();
      }
    });

    const channel = MethodChannel('posthog_flutter');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getSessionReplayState') {
        return {'isActive': true, 'sessionId': 'decoration-image-session'};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final capturer = replay.ScreenshotCapturer(Posthog().config!);
    addTearDown(capturer.cancel);
    var completed = false;
    final capture = capturer.captureScreenshot().whenComplete(() {
      completed = true;
    });
    await settleUntil(tester, () => completed);
    expect(completed, isTrue);
    final captured = await capture;
    expect(captured, isNotNull);

    await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(captured!.imageBytes);
      final frame = (await codec.getNextFrame()).image;
      try {
        expect(await pixelAt(frame), 0x000000ff);
      } finally {
        frame.dispose();
        codec.dispose();
      }
    });
  }, skip: kIsWeb);
}
