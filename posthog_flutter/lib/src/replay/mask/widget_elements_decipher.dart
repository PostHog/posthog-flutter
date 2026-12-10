import 'package:flutter/material.dart';
import 'package:posthog_flutter/src/replay/element_parsers/decoration_image_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data_factory.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_object_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/root_element_provider.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_widget.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_unmask_widget.dart';
import 'package:posthog_flutter/src/replay/mask/sensitive_text_input.dart';

class WidgetElementsDecipher {
  late ElementData _rootElementData;
  final Set<RenderObject> _paintedMaterials = Set.identity();

  /// Onstage overlays, each mapped to whether it is a root overlay.
  final Map<RenderObject, bool> _onstageOverlays = Map.identity();

  final ElementDataFactory _elementDataFactory;
  final ElementObjectParser _elementObjectParser;
  final RootElementProvider _rootElementProvider;

  WidgetElementsDecipher({
    required ElementDataFactory elementDataFactory,
    required ElementObjectParser elementObjectParser,
    required RootElementProvider rootElementProvider,
  })  : _elementDataFactory = elementDataFactory,
        _elementObjectParser = elementObjectParser,
        _rootElementProvider = rootElementProvider;

  ElementData? parseRenderTree(BuildContext context) {
    final rootElement = _rootElementProvider.getRootElement(context);
    if (rootElement == null) return null;

    final rootElementData = _elementDataFactory.createFromElement(
      rootElement,
      "Root",
    );
    if (rootElementData == null) return null;

    _rootElementData = rootElementData;

    try {
      _parseAllElements(_rootElementData, rootElement);
    } finally {
      _paintedMaterials.clear();
      _onstageOverlays.clear();
    }

    return _rootElementData;
  }

  void _parseAllElements(ElementData activeElementData, Element element,
      {bool unmask = false, bool sensitiveText = false, bool masked = false}) {
    final unmaskSubtree = unmask || element.widget is PostHogUnmaskWidget;
    final maskedSubtree = masked || element.widget is PostHogMaskWidget;
    final sensitiveSubtree =
        sensitiveText || isSensitiveTextInput(element.widget);
    ElementData? newElementData = _elementObjectParser.relateRenderObject(
      activeElementData,
      element,
      unmask: unmaskSubtree,
      sensitiveText: sensitiveSubtree,
    );

    if (element is RenderObjectElement &&
        element.renderObject is MaterialInkController) {
      _paintedMaterials.add(element.renderObject);
    }
    if (element.widget is Overlay) _addOnstageOverlay(element);

    final parentData = newElementData ?? activeElementData;
    var onstageChildren = 0;
    element.debugVisitOnstageChildren((childElement) {
      onstageChildren++;
      _parseAllElements(parentData, childElement,
          unmask: unmaskSubtree,
          sensitiveText: sensitiveSubtree,
          masked: maskedSubtree);
    });

    if (unmaskSubtree) return;
    var children = 0;
    element.visitChildren((_) => children++);
    if (children == onstageChildren) return;

    final onstage = Set<Element>.identity();
    element.debugVisitOnstageChildren(onstage.add);
    // Portals on a covered root-overlay entry never paint their overlay child.
    final findOverlays = !(element is RenderObjectElement &&
        _onstageOverlays[element.renderObject] == true);
    element.visitChildren((childElement) {
      if (!onstage.contains(childElement)) {
        _parseOffstage(
          parentData,
          childElement,
          masked: maskedSubtree,
          sensitiveText: sensitiveSubtree,
          findInk: true,
          findOverlays: findOverlays,
        );
      }
    });
  }

  void _addOnstageOverlay(Element overlay) {
    final theater = overlay.renderObject;
    if (theater == null) return;
    _onstageOverlays[theater] =
        overlay.findAncestorStateOfType<OverlayState>() == null;
  }

  /// Walks an element that is not on stage. It does not paint itself, but
  /// [Ink] and [OverlayPortal] overlay children in it can paint outside it.
  void _parseOffstage(
    ElementData activeElementData,
    Element element, {
    required bool masked,
    required bool sensitiveText,
    required bool findInk,
    required bool findOverlays,
  }) {
    if (element.widget is PostHogUnmaskWidget) return;
    final maskedSubtree = masked || element.widget is PostHogMaskWidget;
    final sensitiveSubtree =
        sensitiveText || isSensitiveTextInput(element.widget);
    var findsInk = findInk;
    RenderObject? renderObject;
    if (element is RenderObjectElement) {
      renderObject = element.renderObject;
      // Ink below a Material paints on it, and an offstage Material never
      // paints, so stop looking for ink here.
      if (renderObject is MaterialInkController ||
          !DecorationImageParser.isPaintedByParent(renderObject)) {
        findsInk = false;
      }
    }
    if (!findsInk && !findOverlays) return;
    if (findsInk &&
        (maskedSubtree || PostHogMaskController.instance.maskAllImages)) {
      _elementObjectParser.relateOffstageInk(
        activeElementData,
        element,
        _paintedMaterials,
        explicitMask: maskedSubtree,
      );
    }
    element.visitChildren((childElement) {
      final overlay = _overlayOf(renderObject, childElement);
      if (overlay == null) {
        _parseOffstage(
          activeElementData,
          childElement,
          masked: maskedSubtree,
          sensitiveText: sensitiveSubtree,
          findInk: findsInk,
          findOverlays: findOverlays,
        );
      } else if (findOverlays &&
          _paintsOverlayChild(overlay, childElement.renderObject!)) {
        _parseAllElements(
          activeElementData,
          childElement,
          sensitiveText: sensitiveSubtree,
          masked: maskedSubtree,
        );
      }
    });
  }

  /// The overlay that paints [child] when it is an [OverlayPortal]'s overlay
  /// child, whose render object is attached outside its parent element's.
  static RenderObject? _overlayOf(RenderObject? parent, Element child) {
    if (parent == null || child is! RenderObjectElement) return null;
    final overlay = child.renderObject.parent;
    return overlay == null || identical(overlay, parent) ? null : overlay;
  }

  /// An overlay paints only its onstage entries and their overlay children,
  /// the same set [RenderObject.visitChildrenForSemantics] visits.
  bool _paintsOverlayChild(RenderObject overlay, RenderObject child) {
    if (!_onstageOverlays.containsKey(overlay)) return false;
    if (child is RenderBox && !child.hasSize) return false;
    var painted = false;
    overlay.visitChildrenForSemantics((visited) {
      painted = painted || identical(visited, child);
    });
    return painted;
  }
}
