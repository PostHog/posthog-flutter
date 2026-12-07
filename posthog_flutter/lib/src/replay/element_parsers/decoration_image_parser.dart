import 'dart:math' as math;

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
    final rect = _paintedRect(renderObject, geometry);
    if (!rect.size.isValidSize) return null;

    final ancestor = PostHogMaskController.instance.containerKey.currentContext
        ?.findRenderObject();
    return (rect: rect, transform: renderObject.getTransformTo(ancestor));
  }

  /// Where a sliver decoration can be visible, in the sliver's coordinates.
  ///
  /// The decoration paints over the sliver's whole extent and the viewport
  /// clips it to the visible part, which is [RenderSliver.paintBounds]. Two
  /// cases need the wider [_fullExtentRect]: a viewport that does not clip,
  /// and a reversed axis, where the painted position depends on the Flutter
  /// version.
  static Rect _paintedRect(RenderSliver sliver, SliverGeometry geometry) {
    RenderObject? ancestor = sliver.parent;
    while (ancestor != null && ancestor is! RenderViewportBase) {
      ancestor = ancestor.parent;
    }
    final viewport = ancestor;
    if (viewport is! RenderViewportBase ||
        viewport.clipBehavior == Clip.none ||
        // The viewport clips only when it has overflow, and no public member
        // reports that.
        // ignore: invalid_use_of_protected_member
        !viewport.hasVisualOverflow) {
      return _fullExtentRect(sliver, geometry);
    }

    final constraints = sliver.constraints;
    final reversed = axisDirectionIsReversed(
      applyGrowthDirectionToAxisDirection(
        constraints.axisDirection,
        constraints.growthDirection,
      ),
    );
    if (!reversed) return sliver.paintBounds;

    final viewportRect = MatrixUtils.inverseTransformRect(
      sliver.getTransformTo(viewport),
      Offset.zero & viewport.size,
    );
    return _fullExtentRect(sliver, geometry).intersect(viewportRect);
  }

  /// The visible part of the sliver, extended on both sides by the extent
  /// that is scrolled out of view.
  static Rect _fullExtentRect(RenderSliver sliver, SliverGeometry geometry) {
    final constraints = sliver.constraints;
    var extent = math.max(geometry.maxPaintExtent, geometry.scrollExtent);
    if (extent.isInfinite) {
      extent = geometry.paintExtent +
          geometry.cacheExtent +
          constraints.cacheOrigin.abs();
    }
    final hidden =
        constraints.scrollOffset + math.max(0.0, extent - geometry.paintExtent);
    // Before Flutter 3.44 the decoration paints over the cross axis extent of
    // the constraints, also when the child sliver is narrower.
    final crossAxisExtent = math.max(
      geometry.crossAxisExtent ?? 0.0,
      constraints.crossAxisExtent,
    );
    return switch (constraints.axis) {
      Axis.horizontal => Rect.fromLTRB(
          -hidden, 0, geometry.paintExtent + hidden, crossAxisExtent),
      Axis.vertical => Rect.fromLTRB(
          0, -hidden, crossAxisExtent, geometry.paintExtent + hidden),
    };
  }
}
