import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_flutter_platform_interface.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';

import 'posthog_flutter_platform_interface_fake.dart';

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

class _VisitProbe extends ProxyWidget {
  const _VisitProbe({required this.onVisit, required super.child});

  final VoidCallback onVisit;

  @override
  Element createElement() => _VisitProbeElement(this);
}

class _VisitProbeElement extends ProxyElement {
  _VisitProbeElement(super.widget);

  @override
  void notifyClients(covariant ProxyWidget oldWidget) {}

  @override
  void visitChildren(ElementVisitor visitor) {
    (widget as _VisitProbe).onVisit();
    super.visitChildren(visitor);
  }
}

void main() {
  const overlayKey = ValueKey('overlay');
  const red = Color(0xffff0000);
  final controller = PostHogMaskController.instance;
  late ui.Image image;
  late ImageProvider provider;
  late OverlayPortalController portal;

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
    portal = OverlayPortalController();
  });

  tearDown(() async {
    image.dispose();
    controller.refreshParsers(null);
    await Posthog().close();
  });

  Future<void> setup({bool images = true, bool texts = false}) async {
    final config = PostHogConfig('test_project_token');
    config.sessionReplayConfig
      ..maskAllTexts = texts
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
    portal.show();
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

  Future<List<Offset>> imagePixels(WidgetTester tester) async {
    final boundary = controller.containerKey.currentContext!.findRenderObject()
        as RenderRepaintBoundary;
    final pixels = <Offset>[];
    await tester.runAsync(() async {
      final frame = await boundary.toImage(pixelRatio: 1);
      try {
        final data =
            (await frame.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        for (var y = 0; y < frame.height; y++) {
          for (var x = 0; x < frame.width; x++) {
            if (data.getUint32((y * frame.width + x) * 4) == 0xff0000ff) {
              pixels.add(Offset(x + 0.5, y + 0.5));
            }
          }
        }
      } finally {
        frame.dispose();
      }
    });
    return pixels;
  }

  Future<void> expectEveryImagePixelMasked(WidgetTester tester) async {
    final rects = maskRects();
    final pixels = await imagePixels(tester);
    expect(pixels, isNotEmpty);
    expect(
      pixels.where((pixel) => !rects.any((rect) => rect.contains(pixel))),
      isEmpty,
    );
  }

  Widget withOverlay(
    Widget overlay, {
    Widget Function(Widget)? wrap,
    OverlayChildLocation overlayLocation = OverlayChildLocation.nearestOverlay,
  }) =>
      OverlayPortal(
        controller: portal,
        overlayLocation: overlayLocation,
        overlayChildBuilder: (_) => Positioned(
          left: 100,
          top: 300,
          child: (wrap ?? (child) => child)(overlay),
        ),
        child: const SizedBox(width: 10, height: 10),
      );

  Widget inkImage() =>
      Ink.image(key: overlayKey, image: provider, width: 80, height: 60);

  Widget inkOverlay({
    OverlayChildLocation overlayLocation = OverlayChildLocation.nearestOverlay,
  }) =>
      withOverlay(
        Material(child: inkImage()),
        overlayLocation: overlayLocation,
      );

  Widget nestedNavigator(GlobalKey<NavigatorState> key, Widget page) =>
      SizedBox(
        width: 400,
        height: 400,
        child: Material(
          child: Navigator(
            key: key,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              pageBuilder: (_, __, ___) => page,
            ),
          ),
        ),
      );

  Future<void> cover(WidgetTester tester, NavigatorState navigator) async {
    navigator.push(
      PageRouteBuilder<void>(pageBuilder: (_, __, ___) => const SizedBox()),
    );
    await tester.pumpAndSettle();
  }

  Widget listWith(Widget item) => SizedBox(
        width: 200,
        height: 200,
        child: ListView.builder(
          itemExtent: 100,
          itemCount: 10,
          itemBuilder: (context, i) => i == 2
              ? Align(alignment: Alignment.topLeft, child: item)
              : const SizedBox.shrink(),
        ),
      );

  final offstageHosts = <String, Widget Function(Widget)>{
    'a list item in the cache extent': listWith,
    'a Material in a list item in the cache extent': (item) =>
        listWith(Material(child: item)),
    'an Offstage': (item) => Offstage(child: item),
  };

  for (final MapEntry(key: host, value: wrap) in offstageHosts.entries) {
    testWidgets('masks Ink.image in the overlay of a portal in $host',
        (tester) async {
      await setup();
      await pumpTree(tester, wrap(inkOverlay()));

      expect(
        maskRects(),
        contains(boundsOf(tester, find.byKey(overlayKey, skipOffstage: false))),
      );
      await expectEveryImagePixelMasked(tester);
    });
  }

  testWidgets('masks an Image in the overlay of a portal in the cache extent',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      listWith(
        withOverlay(
          Image(key: overlayKey, image: provider, width: 80, height: 60),
        ),
      ),
    );

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets('masks a Text in the overlay of a portal in the cache extent',
      (tester) async {
    await setup(images: false, texts: true);
    await pumpTree(
      tester,
      listWith(withOverlay(const Text('secret', key: overlayKey))),
    );

    final text = boundsOf(tester, find.byKey(overlayKey, skipOffstage: false));
    expect(maskRects().where((rect) => rect.overlaps(text)), isNotEmpty);
  });

  testWidgets(
      'masks a TextField in the overlay of a portal in the cache extent',
      (tester) async {
    await setup(images: false);
    await pumpTree(
      tester,
      listWith(
        withOverlay(
          const SizedBox(
            width: 80,
            child: TextField(key: overlayKey, obscureText: true),
          ),
        ),
      ),
    );

    final field =
        boundsOf(tester, find.byType(EditableText, skipOffstage: false));
    expect(maskRects().where((rect) => rect.overlaps(field)), isNotEmpty);
  });

  final unpaintedMaterialHosts = <String, Widget Function(Widget)>{
    'a list item in the cache extent': (item) =>
        listWith(Material(child: item)),
    'an Offstage': (item) => Offstage(child: Material(child: item)),
  };

  for (final MapEntry(key: host, value: wrap)
      in unpaintedMaterialHosts.entries) {
    testWidgets(
        'does not mask Ink.image in the overlay of a portal that paints on a '
        'Material in $host', (tester) async {
      await setup();
      await pumpTree(tester, wrap(withOverlay(inkImage())));

      expect(find.byKey(overlayKey, skipOffstage: false), findsOneWidget);
      expect(await imagePixels(tester), isEmpty);
      expect(maskRects(), isEmpty);
    });
  }

  testWidgets(
      'masks an Image next to Ink.image that paints on an offstage Material',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      Offstage(
        child: Material(
          child: withOverlay(
            Column(
              children: [
                inkImage(),
                Image(image: provider, width: 80, height: 60),
              ],
            ),
          ),
        ),
      ),
    );

    expect(maskRects(), hasLength(1));
    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'does not mask the overlay of a hidden portal in the cache extent',
      (tester) async {
    await setup();
    await pumpTree(tester, listWith(inkOverlay()));
    portal.hide();
    await tester.pump();

    expect(maskRects(), isEmpty);
    expect(await imagePixels(tester), isEmpty);
  });

  testWidgets(
      'leaves the overlay of an unmasked portal in the cache extent visible',
      (tester) async {
    await setup();
    await pumpTree(tester, listWith(PostHogUnmaskWidget(child: inkOverlay())));

    expect(maskRects(), isEmpty);
    expect(await imagePixels(tester), isNotEmpty);
  });

  testWidgets('does not mask the overlay of a portal on a covered route',
      (tester) async {
    await setup();
    await pumpTree(tester, inkOverlay());
    Navigator.of(tester.element(find.byKey(overlayKey))).push(
      MaterialPageRoute<void>(
        builder: (_) => const ColoredBox(color: Colors.white),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(overlayKey, skipOffstage: false), findsOneWidget);
    expect(maskRects(), isEmpty);
    expect(await imagePixels(tester), isEmpty);
  });

  testWidgets(
      'masks the root overlay of a portal on a covered route of a nested '
      'navigator', (tester) async {
    await setup();
    final navigator = GlobalKey<NavigatorState>();
    await pumpTree(
      tester,
      SizedBox(
        width: 200,
        height: 200,
        child: Navigator(
          key: navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) =>
                inkOverlay(overlayLocation: OverlayChildLocation.rootOverlay),
          ),
        ),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const ColoredBox(color: Colors.white),
      ),
    );
    await tester.pumpAndSettle();

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'masks Ink.image in the overlay of a portal on a covered route that '
      'paints on a Material above the Navigator', (tester) async {
    await setup();
    await tester.pumpWidget(
      RepaintBoundary(
        key: controller.containerKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          builder: (_, child) => Material(color: Colors.white, child: child),
          home: Align(
            alignment: Alignment.topLeft,
            child: withOverlay(inkImage()),
          ),
        ),
      ),
    );
    portal.show();
    await tester.pump();
    await cover(tester, tester.state<NavigatorState>(find.byType(Navigator)));

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'masks Ink.image in the overlay of a portal on a covered route of a '
      'nested navigator that paints on a Material above it', (tester) async {
    await setup();
    final navigator = GlobalKey<NavigatorState>();
    await pumpTree(tester, nestedNavigator(navigator, withOverlay(inkImage())));
    await cover(tester, navigator.currentState!);

    await expectEveryImagePixelMasked(tester);
  });

  final maskOrders = <String, Widget Function(Widget)>{
    'under a masked list': (item) => PostHogMaskWidget(child: listWith(item)),
    'masked in a list item': (item) => listWith(PostHogMaskWidget(child: item)),
  };

  for (final MapEntry(key: order, value: wrap) in maskOrders.entries) {
    testWidgets(
        'masks Ink.image in the overlay of a portal in the cache extent $order '
        'when maskAllImages is off', (tester) async {
      await setup(images: false);
      await tester.pumpWidget(
        RepaintBoundary(
          key: controller.containerKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            builder: (_, child) => Material(color: Colors.white, child: child),
            home: Align(
              alignment: Alignment.topLeft,
              child: wrap(withOverlay(inkImage())),
            ),
          ),
        ),
      );
      portal.show();
      await tester.pump();

      await expectEveryImagePixelMasked(tester);
    });
  }

  final unmaskOrders = <String, Widget Function(Widget)>{
    'under an unmasked list': (item) => PostHogUnmaskWidget(
          child: listWith(item),
        ),
    'unmasked in a list item': (item) =>
        listWith(PostHogUnmaskWidget(child: item)),
  };

  for (final MapEntry(key: order, value: wrap) in unmaskOrders.entries) {
    testWidgets(
        'masks an obscured TextField in the overlay of a portal in the cache '
        'extent $order', (tester) async {
      await setup(images: false);
      await pumpTree(
        tester,
        wrap(
          withOverlay(
            const SizedBox(width: 80, child: TextField(obscureText: true)),
          ),
        ),
      );

      final field =
          boundsOf(tester, find.byType(EditableText, skipOffstage: false));
      expect(maskRects().where((rect) => rect.overlaps(field)), isNotEmpty);
    });
  }

  testWidgets(
      'does not mask the overlay of a portal on a covered route of a nested '
      'navigator', (tester) async {
    await setup();
    final navigator = GlobalKey<NavigatorState>();
    await pumpTree(tester, nestedNavigator(navigator, inkOverlay()));
    await cover(tester, navigator.currentState!);

    expect(find.byKey(overlayKey, skipOffstage: false), findsOneWidget);
    expect(maskRects(), isEmpty);
    expect(await imagePixels(tester), isEmpty);
  });

  testWidgets(
      'does not mask the overlay of a portal in a nested navigator in an '
      'Offstage', (tester) async {
    await setup();
    await pumpTree(
      tester,
      Offstage(child: nestedNavigator(GlobalKey(), inkOverlay())),
    );

    expect(find.byKey(overlayKey, skipOffstage: false), findsOneWidget);
    expect(maskRects(), isEmpty);
    expect(await imagePixels(tester), isEmpty);
  });

  testWidgets('masks the overlay of a portal in a hidden IndexedStack child',
      (tester) async {
    await setup();
    await pumpTree(
      tester,
      SizedBox(
        width: 200,
        height: 200,
        child: IndexedStack(
          children: [
            const SizedBox(),
            withOverlay(Image(image: provider, width: 80, height: 60)),
          ],
        ),
      ),
    );

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'does not scan an Offstage subtree when a later onstage portal owns '
      'the only overlay', (tester) async {
    await setup();
    var visits = 0;
    await pumpTree(
      tester,
      Column(
        children: [
          Offstage(
            child: SizedBox(
              width: 10,
              height: 10,
              child: _VisitProbe(
                onVisit: () => visits++,
                child: const SizedBox.shrink(),
              ),
            ),
          ),
          withOverlay(Image(image: provider, width: 80, height: 60)),
        ],
      ),
    );

    visits = 0;
    await expectEveryImagePixelMasked(tester);
    expect(visits, 0);
  });

  testWidgets(
      'masks the overlay of an offstage portal inside an offstage portal '
      'overlay', (tester) async {
    await setup();
    final innerPortal = OverlayPortalController();
    await pumpTree(
      tester,
      Offstage(
        child: withOverlay(
          Offstage(
            child: OverlayPortal(
              controller: innerPortal,
              overlayChildBuilder: (_) => Positioned(
                left: 200,
                top: 300,
                child: Image(image: provider, width: 80, height: 60),
              ),
              child: const SizedBox(width: 10, height: 10),
            ),
          ),
        ),
      ),
    );
    innerPortal.show();
    await tester.pump();

    await expectEveryImagePixelMasked(tester);
  });

  testWidgets(
      'masks both cache-extent Ink.image and a portal Ink.image in the same '
      'cache-extent item without duplicating masks', (tester) async {
    await setup();
    await pumpTree(
      tester,
      listWith(
        Column(
          children: [
            Ink.image(image: provider, width: 80, height: 40),
            withOverlay(inkImage()),
          ],
        ),
      ),
    );

    expect(maskRects(), hasLength(2));
    await expectEveryImagePixelMasked(tester);
  });
}
