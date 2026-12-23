import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_parser.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/size_extension.dart';

/// Masks the full bounds of an element that paints an image through a
/// [Decoration], which never creates a [RenderImage].
class DecorationImageParser extends ElementParser {
  static bool paintsImage(Element element) =>
      _decorationsOf(element).any((decoration) => _imageOf(decoration) != null);

  /// Whether the parent of [child] paints it. A box that was never laid out,
  /// such as one in a route below a deep-linked route, paints nothing, and
  /// asking its parent would throw.
  static bool isPaintedByParent(RenderObject child) {
    final parent = child.parent;
    if (parent == null) return false;
    if (child is RenderBox && !child.hasSize) return false;
    if (parent is RenderBox && !parent.hasSize) return false;
    return parent.paintsChild(child);
  }

  /// The one of [paintedMaterials] that [element], an [Ink], paints on.
  ///
  /// An ink feature paints only when every render object from its box up to
  /// its [Material] paints the next one, so this applies the same check.
  static RenderBox? inkMaterialOf(
    Element element,
    Set<RenderObject> paintedMaterials,
  ) {
    if (element.widget is! Ink) return null;
    final material = switch (Material.maybeOf(element)) {
      final RenderBox box when paintedMaterials.contains(box) => box,
      _ => null,
    };
    if (material == null) return null;
    RenderObject? node = element.renderObject;
    while (node != null && !identical(node, material)) {
      if (!isPaintedByParent(node)) return null;
      node = node.parent;
    }
    return node == null ? null : material;
  }

  /// Whether [element] is an [Ink] that paints on one of [materials].
  static bool isInkOnAnyOf(Set<RenderObject> materials, Element element) {
    if (materials.isEmpty || element.widget is! Ink) return false;
    return switch (Material.maybeOf(element)) {
      final RenderBox box => materials.contains(box),
      _ => false,
    };
  }

  static List<Decoration> _decorationsOf(Element element) {
    final widget = element.widget;
    // Ink paints on the nearest Material, at the bounds of its own box.
    if (widget is Ink) return [if (widget.decoration case final d?) d];
    if (element is! RenderObjectElement) return const [];
    return switch (element.renderObject) {
      RenderDecoratedBox(:final decoration) => [decoration],
      RenderDecoratedSliver(:final decoration) => [decoration],
      RenderTable(:final rowDecorations) => rowDecorations.nonNulls.toList(),
      _ => const [],
    };
  }

  static DecorationImage? _imageOf(Decoration decoration) =>
      switch (decoration) {
        BoxDecoration(:final image) => image,
        ShapeDecoration(:final image) => image,
        _ => null,
      };

  @override
  ElementGeometry? buildElementData(Element element) {
    final renderObject = element.renderObject;
    if (renderObject is! RenderSliver) {
      final box = super.buildElementData(element);
      if (box == null) return null;
      var rect = box.rect;
      if (renderObject is RenderTable) {
        // A row paints its decoration at its full height, also past the
        // height the table itself is given.
        final decorations = renderObject.rowDecorations;
        for (var row = 0; row < decorations.length; row++) {
          final decoration = decorations[row];
          if (decoration != null && _imageOf(decoration) != null) {
            rect = rect.expandToInclude(renderObject.getRowBox(row));
          }
        }
      }
      return (
        rect: _withMisalignedImages(rect, element),
        transform: box.transform
      );
    }

    final geometry = renderObject.geometry;
    if (geometry == null || !geometry.visible) return null;
    final rect = _paintedRect(renderObject, geometry, element);
    if (!rect.size.isValidSize) return null;

    final ancestor = PostHogMaskController.instance.containerKey.currentContext
        ?.findRenderObject();
    return (rect: rect, transform: renderObject.getTransformTo(ancestor));
  }

  /// Where a sliver decoration can be visible, in the sliver's coordinates.
  ///
  /// The decoration paints over the sliver's whole extent, also outside
  /// [RenderSliver.paintBounds], and only a viewport that clips cuts it. On a
  /// reversed axis the side the hidden extent paints on depends on the
  /// Flutter version, so the rect extends on both sides.
  static Rect _paintedRect(
    RenderSliver sliver,
    SliverGeometry geometry,
    Element element,
  ) {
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
      return _withMisalignedImages(_fullExtentRect(sliver, geometry), element);
    }

    final constraints = sliver.constraints;
    final reversed = axisDirectionIsReversed(
      applyGrowthDirectionToAxisDirection(
        constraints.axisDirection,
        constraints.growthDirection,
      ),
    );
    final viewportRect = MatrixUtils.inverseTransformRect(
      sliver.getTransformTo(viewport),
      Offset.zero & viewport.size,
    );
    return _withMisalignedImages(
      _fullExtentRect(sliver, geometry, bothSides: reversed),
      element,
    ).intersect(viewportRect);
  }

  /// The visible part of the sliver, extended by the extent that is scrolled
  /// out of view: on each side by its own part, or with [bothSides] on both
  /// sides by the whole of it.
  static Rect _fullExtentRect(
    RenderSliver sliver,
    SliverGeometry geometry, {
    bool bothSides = true,
  }) {
    final constraints = sliver.constraints;
    var extent = math.max(geometry.maxPaintExtent, geometry.scrollExtent);
    if (extent.isInfinite) {
      extent = geometry.paintExtent +
          geometry.cacheExtent +
          constraints.cacheOrigin.abs();
    }
    final before = constraints.scrollOffset;
    final after = bothSides
        ? math.max(0.0, extent - geometry.paintExtent)
        : math.max(0.0, extent - before - geometry.paintExtent);
    final leading = bothSides ? before + after : before;
    final trailing =
        geometry.paintExtent + (bothSides ? before + after : after);
    // Before Flutter 3.44 the decoration paints over the cross axis extent of
    // the constraints, also when the child sliver is narrower.
    final crossAxisExtent = math.max(
      geometry.crossAxisExtent ?? 0.0,
      constraints.crossAxisExtent,
    );
    return switch (constraints.axis) {
      Axis.horizontal => Rect.fromLTRB(-leading, 0, trailing, crossAxisExtent),
      Axis.vertical => Rect.fromLTRB(0, -leading, crossAxisExtent, trailing),
    };
  }

  /// [rect] grown to hold an image that its alignment puts outside the
  /// decorated box, where an unclipped decoration still paints it.
  static Rect _withMisalignedImages(Rect rect, Element element) {
    var result = rect;
    for (final decoration in _decorationsOf(element)) {
      final geometry = _imageOf(decoration)?.alignment;
      if (geometry == null) continue;
      for (final direction in TextDirection.values) {
        final alignment = geometry.resolve(direction);
        if (!alignment.x.isFinite || !alignment.y.isFinite) continue;
        if (alignment.x.abs() <= 1 && alignment.y.abs() <= 1) continue;
        // The farthest an image no larger than the box can sit. Both sides,
        // because matchTextDirection mirrors the image.
        final dx = rect.width * (1 + alignment.x) / 2;
        final dy = rect.height * (1 + alignment.y) / 2;
        for (final x in [dx, rect.width - dx]) {
          result = result.expandToInclude(
            (rect.topLeft + Offset(x, dy)) & Size.zero,
          );
        }
      }
    }
    return result;
  }
}
