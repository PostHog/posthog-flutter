import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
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
    if (widget is Ink) return _paintsMaskableImage(widget.decoration, element);
    if (element is! RenderObjectElement) return false;
    return switch (element.renderObject) {
      RenderDecoratedBox(:final decoration) =>
        _paintsMaskableImage(decoration, element),
      RenderDecoratedSliver(:final decoration) =>
        _paintsMaskableImage(decoration, element),
      RenderTable(:final rowDecorations) => rowDecorations
          .any((decoration) => _paintsMaskableImage(decoration, element)),
      _ => false,
    };
  }

  static bool _paintsMaskableImage(Decoration? decoration, Element element) {
    final image = switch (decoration) {
      BoxDecoration(:final image) => image,
      ShapeDecoration(:final image) => image,
      _ => null,
    };
    return image != null && !_isBundledWithApp(image, element);
  }

  static bool _isBundledWithApp(DecorationImage image, Element element) {
    // A decoration that is animating between two images reports only the
    // image it animates to, so only a plain DecorationImage can be exempt.
    if (image.runtimeType != DecorationImage) return false;

    // Exact types only: a subclass, or another asset bundle, can serve bytes
    // that did not ship with the app.
    final provider = image.image;
    final AssetBundle? bundle;
    if (provider.runtimeType == AssetImage) {
      bundle = (provider as AssetImage).bundle;
    } else if (provider.runtimeType == ExactAssetImage) {
      bundle = (provider as ExactAssetImage).bundle;
    } else {
      return false;
    }
    final resolved = bundle ??
        element.getInheritedWidgetOfExactType<DefaultAssetBundle>()?.bundle ??
        rootBundle;
    return identical(resolved, rootBundle);
  }

  @override
  ElementGeometry? buildElementData(Element element) {
    final renderObject = element.renderObject;
    if (renderObject is! RenderSliver) return super.buildElementData(element);

    final geometry = renderObject.geometry;
    if (geometry == null || !geometry.visible) return null;
    final rect = _clipsToViewport(renderObject)
        ? renderObject.paintBounds
        : _maxPaintRect(renderObject, geometry);
    if (!rect.size.isValidSize) return null;

    final ancestor = PostHogMaskController.instance.containerKey.currentContext
        ?.findRenderObject();
    return (rect: rect, transform: renderObject.getTransformTo(ancestor));
  }

  static bool _clipsToViewport(RenderSliver sliver) {
    RenderObject? ancestor = sliver.parent;
    while (ancestor != null && ancestor is! RenderViewportBase) {
      ancestor = ancestor.parent;
    }
    return ancestor is RenderViewportBase && ancestor.clipBehavior != Clip.none;
  }

  /// The rect a sliver decoration paints into, which extends past the visible
  /// part of the sliver. Mirrors the protected [RenderSliver.getMaxPaintRect].
  static Rect _maxPaintRect(RenderSliver sliver, SliverGeometry geometry) {
    final constraints = sliver.constraints;
    var maxPaintExtent = geometry.maxPaintExtent;
    if (maxPaintExtent.isInfinite) {
      maxPaintExtent = constraints.scrollOffset +
          geometry.cacheExtent +
          constraints.cacheOrigin;
    }
    final paintExtent = geometry.paintExtent;
    final leadingOffset = clampDouble(
      constraints.scrollOffset,
      0.0,
      geometry.scrollExtent - geometry.maxScrollObstructionExtent,
    );
    final crossAxisExtent =
        geometry.crossAxisExtent ?? constraints.crossAxisExtent;
    final rect = switch (constraints.axis) {
      Axis.horizontal =>
        Rect.fromLTWH(-leadingOffset, 0.0, maxPaintExtent, crossAxisExtent),
      Axis.vertical =>
        Rect.fromLTWH(0.0, -leadingOffset, crossAxisExtent, maxPaintExtent),
    };
    return switch (applyGrowthDirectionToAxisDirection(
      constraints.axisDirection,
      constraints.growthDirection,
    )) {
      AxisDirection.right || AxisDirection.down => rect,
      AxisDirection.left => Rect.fromLTRB(
          paintExtent - rect.right,
          rect.top,
          paintExtent - rect.left,
          rect.bottom,
        ),
      AxisDirection.up => Rect.fromLTRB(
          rect.left,
          paintExtent - rect.bottom,
          rect.right,
          paintExtent - rect.top,
        ),
    };
  }
}
