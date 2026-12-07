import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_parser.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/size_extension.dart';

/// Masks the full bounds of an element that paints an image through a
/// [Decoration], which never creates a [RenderImage]. Images bundled with the
/// app are left visible.
class DecorationImageParser extends ElementParser {
  static bool paintsImage(Element element) {
    final widget = element.widget;
    // Ink paints on the nearest Material, at the bounds of its own box.
    if (widget is Ink) return _paintsMaskableImage(widget.decoration);
    if (element is! RenderObjectElement) return false;
    return switch (element.renderObject) {
      RenderDecoratedBox(:final decoration) => _paintsMaskableImage(decoration),
      RenderDecoratedSliver(:final decoration) =>
        _paintsMaskableImage(decoration),
      RenderTable(:final rowDecorations) =>
        rowDecorations.any(_paintsMaskableImage),
      _ => false,
    };
  }

  static bool _paintsMaskableImage(Decoration? decoration) =>
      switch (decoration) {
        BoxDecoration(:final image) => _isMaskable(image),
        ShapeDecoration(:final image) => _isMaskable(image),
        _ => false,
      };

  static bool _isMaskable(DecorationImage? image) {
    if (image == null) return false;
    // A decoration that is animating between two images reports only the
    // image it animates to, so only a plain DecorationImage can be exempt.
    return image.runtimeType != DecorationImage ||
        image.image is! AssetBundleImageProvider;
  }

  @override
  ElementGeometry? buildElementData(Element element) {
    final renderObject = element.renderObject;
    if (renderObject is! RenderSliver) return super.buildElementData(element);

    final geometry = renderObject.geometry;
    if (geometry == null || !geometry.visible) return null;
    final rect = renderObject.paintBounds;
    if (!rect.size.isValidSize) return null;

    final ancestor = PostHogMaskController.instance.containerKey.currentContext
        ?.findRenderObject();
    return (rect: rect, transform: renderObject.getTransformTo(ancestor));
  }
}
