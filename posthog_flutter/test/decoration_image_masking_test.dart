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

  List<Rect> maskRects({bool includeAllWidgets = true}) {
    final elements =
        controller.getMaskElements(includeAllWidgets: includeAllWidgets);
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

  for (final entry in <String, ImageProvider>{
    'AssetImage': const AssetImage('assets/background.png'),
    'ExactAssetImage': const ExactAssetImage('assets/background.png'),
  }.entries) {
    testWidgets('masks a bundled ${entry.key} decoration', (tester) async {
      await setup();
      await pumpTree(
        tester,
        Container(
          key: targetKey,
          width: 80,
          height: 60,
          decoration: BoxDecoration(
            image: DecorationImage(image: entry.value, onError: (_, __) {}),
          ),
        ),
      );

      expect(maskRects(), [boundsOf(tester, find.byKey(targetKey))]);
    });
  }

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

  Future<void> expectEveryImagePixelMasked(
    WidgetTester tester, {
    bool includeAllWidgets = true,
  }) async {
    final rects = maskRects(includeAllWidgets: includeAllWidgets);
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

  Widget listWith(
    Widget item, {
    Axis direction = Axis.vertical,
    int index = 2,
  }) =>
      SizedBox(
        width: 200,
        height: 200,
        child: ListView.builder(
          scrollDirection: direction,
          itemExtent: 100,
          itemCount: 10,
          itemBuilder: (context, i) => i == index
              ? Align(alignment: Alignment.topLeft, child: item)
              : const SizedBox.shrink(),
        ),
      );

  Future<int> imagePixelCount(WidgetTester tester) async {
    final boundary = controller.containerKey.currentContext!.findRenderObject()
        as RenderRepaintBoundary;
    var count = 0;
    await tester.runAsync(() async {
      final frame = await boundary.toImage(pixelRatio: 1);
      try {
        final data =
            (await frame.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        for (var i = 0; i < frame.width * frame.height; i++) {
          if (data.getUint32(i * 4) == 0xff0000ff) count++;
        }
      } finally {
        frame.dispose();
      }
    });
    return count;
  }

  for (final (name, direction, rect) in [
    ('vertical', Axis.vertical, const Rect.fromLTWH(0, 200, 80, 60)),
    ('horizontal', Axis.horizontal, const Rect.fromLTWH(200, 0, 80, 60)),
  ]) {
    testWidgets('masks Ink.image in the cache extent of a $name list',
        (tester) async {
      await setup();
      await pumpTree(
        tester,
        listWith(
          Ink.image(image: provider, width: 80, height: 60),
          direction: direction,
        ),
      );

      expect(maskRects(), [rect]);
      await expectEveryImagePixelMasked(tester);
    });
  }

  testWidgets('masks an Ink decoration image in the cache extent of a list',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      listWith(
        Ink(
          width: 80,
          height: 60,
          decoration: BoxDecoration(image: decorationImage()),
        ),
      ),
    );

    expect(maskRects(), [const Rect.fromLTWH(0, 200, 80, 60)]);
    await expectEveryImagePixelMasked(tester);
  });

  testWidgets('leaves Ink.image in the cache extent visible when unmasked',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      listWith(
        PostHogUnmaskWidget(
          child: Ink.image(image: provider, width: 80, height: 60),
        ),
      ),
    );

    expect(maskRects(), isEmpty);
  });

  testWidgets(
      'does not mask Ink.image in the cache extent when maskAllImages is off',
      (tester) async {
    await setup(images: false);
    await pumpTree(
      tester,
      listWith(Ink.image(image: provider, width: 80, height: 60)),
    );

    expect(maskRects(), isEmpty);
  });

  for (final includeAllWidgets in [true, false]) {
    testWidgets(
        'masks Ink.image in the cache extent of a masked list when maskAllImages '
        'is off (includeAllWidgets: $includeAllWidgets)', (tester) async {
      await setup(images: false);
      await pumpTree(
        tester,
        PostHogMaskWidget(
          child: listWith(Ink.image(image: provider, width: 80, height: 60)),
        ),
      );

      expect(
        maskRects(includeAllWidgets: includeAllWidgets),
        contains(const Rect.fromLTWH(0, 200, 80, 60)),
      );
      await expectEveryImagePixelMasked(
        tester,
        includeAllWidgets: includeAllWidgets,
      );
    });

    testWidgets(
        'masks a masked Ink.image in the cache extent when maskAllImages is off '
        '(includeAllWidgets: $includeAllWidgets)', (tester) async {
      await setup(images: false);
      await pumpTree(
        tester,
        listWith(
          PostHogMaskWidget(
            child: Ink.image(image: provider, width: 80, height: 60),
          ),
        ),
      );

      expect(
        maskRects(includeAllWidgets: includeAllWidgets),
        contains(const Rect.fromLTWH(0, 200, 80, 60)),
      );
      await expectEveryImagePixelMasked(
        tester,
        includeAllWidgets: includeAllWidgets,
      );
    });
  }

  Widget inBoundedMaterial(Widget item) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(child: listWith(item)),
          const SizedBox(key: targetKey, width: 200, height: 100),
        ],
      );

  testWidgets(
      'does not mask Ink.image in the cache extent outside its Material',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      inBoundedMaterial(Ink.image(image: provider, width: 80, height: 60)),
    );

    final sibling = boundsOf(tester, find.byKey(targetKey));
    expect(maskRects().where((rect) => rect.overlaps(sibling)), isEmpty);
    expect(await imagePixelCount(tester), 0);
  });

  testWidgets(
      'clips Ink.image in the cache extent to the Material it paints on',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      inBoundedMaterial(
        Transform.translate(
          offset: const Offset(0, -30),
          child: Ink.image(image: provider, width: 80, height: 60),
        ),
      ),
    );

    expect(maskRects(), [const Rect.fromLTWH(0, 170, 80, 30)]);
    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'does not mask Ink.image in the cache extent that paints on the item '
      'Material', (tester) async {
    await setup();
    await pumpTree(
      tester,
      listWith(
        Material(child: Ink.image(image: provider, width: 80, height: 60)),
      ),
    );

    expect(maskRects(), isEmpty);
    expect(await imagePixelCount(tester), 0);
  });

  testWidgets('does not mask an Offstage Ink.image', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Offstage(child: Ink.image(image: provider, width: 80, height: 60)),
    );

    expect(maskRects(), isEmpty);
    expect(await imagePixelCount(tester), 0);
  });

  testWidgets('does not mask Ink.image on a route covered by another route',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      Ink.image(key: targetKey, image: provider, width: 80, height: 60),
    );
    Navigator.of(tester.element(find.byKey(targetKey))).push(
      MaterialPageRoute<void>(
        builder: (_) => const ColoredBox(color: Colors.white),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(targetKey, skipOffstage: false), findsOneWidget);
    expect(maskRects(), isEmpty);
    expect(await imagePixelCount(tester), 0);
  });

  testWidgets('does not mask a kept alive Ink.image scrolled out of the list',
      (tester) async {
    await setup();
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    await pumpTree(
      tester,
      SizedBox(
        width: 200,
        height: 200,
        child: ListView.builder(
          controller: scrollController,
          itemExtent: 100,
          itemCount: 20,
          itemBuilder: (context, i) => i == 0
              ? _KeptAlive(
                  child: Ink.image(
                    key: targetKey,
                    image: provider,
                    width: 80,
                    height: 60,
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ),
    );
    scrollController.jumpTo(1000);
    await tester.pump();

    expect(find.byKey(targetKey, skipOffstage: false), findsOneWidget);
    expect(maskRects(), isEmpty);
    expect(await imagePixelCount(tester), 0);
  });

  testWidgets(
      'leaves Ink.image in the cache extent visible under an unmasked list',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      PostHogUnmaskWidget(
        child: listWith(Ink.image(image: provider, width: 80, height: 60)),
      ),
    );

    expect(maskRects(), isEmpty);
  });

  testWidgets(
      'masks Ink.image on a covered route that paints on a Material above '
      'the Navigator', (tester) async {
    await setup();
    await tester.pumpWidget(
      RepaintBoundary(
        key: controller.containerKey,
        child: MaterialApp(
          builder: (_, child) => Material(child: child),
          home: Align(
            alignment: Alignment.topLeft,
            child: Ink.image(image: provider, width: 80, height: 60),
          ),
        ),
      ),
    );
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      PageRouteBuilder<void>(pageBuilder: (_, __, ___) => const SizedBox()),
    );
    await tester.pumpAndSettle();

    expect(await imagePixelCount(tester), greaterThan(0));
    expect(maskRects(), [const Rect.fromLTWH(0, 0, 80, 60)]);
  });

  testWidgets('masks Ink.image in the cache extent above a deep-linked route',
      (tester) async {
    await setup();
    await tester.pumpWidget(
      RepaintBoundary(
        key: controller.containerKey,
        child: MaterialApp(
          initialRoute: '/a/b',
          onGenerateRoute: (settings) => PageRouteBuilder<void>(
            settings: settings,
            pageBuilder: (_, __, ___) => Material(
              child: settings.name == '/a'
                  ? const FittedBox(child: Text('lower route'))
                  : Align(
                      alignment: Alignment.topLeft,
                      child: listWith(
                        Ink.image(image: provider, width: 80, height: 60),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(maskRects(), [const Rect.fromLTWH(0, 200, 80, 60)]);
  });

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

  testWidgets('covers every image pixel of a Table row taller than the table', (
    tester,
  ) async {
    await setup();
    await pumpTree(
      tester,
      Padding(
        padding: const EdgeInsets.all(250),
        child: SizedBox(
          width: 80,
          height: 40,
          child: Table(children: [
            const TableRow(children: [SizedBox(height: 30)]),
            TableRow(
              decoration: BoxDecoration(
                image: DecorationImage(image: provider, fit: BoxFit.fill),
              ),
              children: const [SizedBox(height: 80)],
            ),
          ]),
        ),
      ),
    );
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

class _KeptAlive extends StatefulWidget {
  const _KeptAlive({required this.child});

  final Widget child;

  @override
  State<_KeptAlive> createState() => _KeptAliveState();
}

class _KeptAliveState extends State<_KeptAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
