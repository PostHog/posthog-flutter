import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:posthog_flutter/src/replay/element_parsers/decoration_image_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data_factory.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_object_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/root_element_provider.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_widget.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_unmask_widget.dart';
import 'package:posthog_flutter/src/replay/mask/sensitive_text_input.dart';

typedef _OffstageRoot = ({
  ElementData parentData,
  Element element,
  bool unmask,
  bool masked,
  bool sensitiveText,
});

class WidgetElementsDecipher {
  late ElementData _rootElementData;
  final Set<RenderObject> _paintedMaterials = Set.identity();

  /// Materials the walk found offstage. Ink in an overlay that sits under one
  /// still paints on it, so it never shows, even when the overlay does.
  final Set<RenderObject> _unpaintedMaterials = Set.identity();

  final Set<RenderObject> _rootTheaters = Set.identity();

  /// Overlay children that onstage overlays paint and the walk has not
  /// reached on stage yet, so any left are under offstage elements.
  final Set<RenderObject> _unparsedOverlayChildren = Set.identity();

  /// Offstage subtrees collected during the onstage walk so they are only
  /// searched for overlay children that remain unparsed once it finishes.
  final List<_OffstageRoot> _offstageOverlayRoots = [];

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
      for (var i = 0;
          i < _offstageOverlayRoots.length &&
              _unparsedOverlayChildren.isNotEmpty;
          i++) {
        final root = _offstageOverlayRoots[i];
        _parseOffstage(
          root.parentData,
          root.element,
          unmask: root.unmask,
          masked: root.masked,
          sensitiveText: root.sensitiveText,
          findInk: false,
          findOverlays: true,
        );
      }
    } finally {
      _paintedMaterials.clear();
      _unpaintedMaterials.clear();
      _rootTheaters.clear();
      _unparsedOverlayChildren.clear();
      _offstageOverlayRoots.clear();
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
      unpaintedMaterials: _unpaintedMaterials,
    );

    if (element is RenderObjectElement) {
      final renderObject = element.renderObject;
      if (renderObject is MaterialInkController) {
        _paintedMaterials.add(renderObject);
      }
      if (_unparsedOverlayChildren.isNotEmpty) {
        _unparsedOverlayChildren.remove(renderObject);
      }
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

    final findInk = !unmaskSubtree;
    // Only a root overlay's covered entries are known not to paint: a nested
    // overlay's covered entry can host a portal that paints on the root one.
    final findOverlays = _unparsedOverlayChildren.isNotEmpty &&
        !(element is RenderObjectElement &&
            _rootTheaters.contains(element.renderObject));
    if (!findInk && !findOverlays) return;
    var children = 0;
    element.visitChildren((_) => children++);
    if (children == onstageChildren) return;

    final onstage = Set<Element>.identity();
    element.debugVisitOnstageChildren(onstage.add);
    element.visitChildren((childElement) {
      if (!onstage.contains(childElement)) {
        if (findInk) {
          _parseOffstage(
            parentData,
            childElement,
            unmask: unmaskSubtree,
            masked: maskedSubtree,
            sensitiveText: sensitiveSubtree,
            findInk: true,
            findOverlays: false,
          );
        }
        if (findOverlays) {
          _offstageOverlayRoots.add((
            parentData: parentData,
            element: childElement,
            unmask: unmaskSubtree,
            masked: maskedSubtree,
            sensitiveText: sensitiveSubtree,
          ));
        }
      }
    });
  }

  void _addOnstageOverlay(Element overlay) {
    final theater = overlay.renderObject;
    if (theater == null) return;
    if (overlay.findAncestorStateOfType<OverlayState>() == null) {
      _rootTheaters.add(theater);
    }
    final entries = Set<RenderObject>.identity();
    if (theater is ContainerRenderObjectMixin<RenderBox,
        ContainerBoxParentData<RenderBox>>) {
      for (var entry = theater.firstChild;
          entry != null;
          entry = theater.childAfter(entry)) {
        entries.add(entry);
      }
    }
    // An overlay paints its onstage entries and their portals' overlay
    // children, the same set [RenderObject.visitChildrenForSemantics] visits.
    theater.visitChildrenForSemantics((child) {
      if (!entries.contains(child) && (child is! RenderBox || child.hasSize)) {
        _unparsedOverlayChildren.add(child);
      }
    });
  }

  /// Walks an element that is not on stage. It does not paint itself, but
  /// [Ink] and [OverlayPortal] overlay children in it can paint outside it.
  void _parseOffstage(
    ElementData activeElementData,
    Element element, {
    required bool unmask,
    required bool masked,
    required bool sensitiveText,
    required bool findInk,
    required bool findOverlays,
  }) {
    if (_isPaintedOverlayChild(element)) {
      if (!findOverlays) return;
      _parseAllElements(
        activeElementData,
        element,
        unmask: unmask,
        sensitiveText: sensitiveText,
        masked: masked,
      );
      // Images in it are masked only under maskAllImages, so an explicit
      // mask still has to reach ink that paints outside the mask widget.
      if (masked && !unmask && !PostHogMaskController.instance.maskAllImages) {
        _parseOffstage(
          activeElementData,
          element,
          unmask: false,
          masked: true,
          sensitiveText: sensitiveText,
          findInk: true,
          findOverlays: false,
        );
      }
      return;
    }

    final unmaskSubtree = unmask || element.widget is PostHogUnmaskWidget;
    final maskedSubtree = masked || element.widget is PostHogMaskWidget;
    final sensitiveSubtree =
        sensitiveText || isSensitiveTextInput(element.widget);
    var findsInk = findInk && !unmaskSubtree;
    if (element is RenderObjectElement) {
      final renderObject = element.renderObject;
      if (renderObject is MaterialInkController &&
          !_paintedMaterials.contains(renderObject)) {
        _unpaintedMaterials.add(renderObject);
      }
      // Ink below a Material paints on it, and an offstage Material never
      // paints, so stop looking for ink here.
      if (renderObject is MaterialInkController ||
          !DecorationImageParser.isPaintedByParent(renderObject)) {
        findsInk = false;
      }
    }
    if (!findsInk && !(findOverlays && _unparsedOverlayChildren.isNotEmpty)) {
      return;
    }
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
      _parseOffstage(
        activeElementData,
        childElement,
        unmask: unmaskSubtree,
        masked: maskedSubtree,
        sensitiveText: sensitiveSubtree,
        findInk: findsInk,
        findOverlays: findOverlays,
      );
    });
  }

  bool _isPaintedOverlayChild(Element element) =>
      element is RenderObjectElement &&
      _unparsedOverlayChildren.contains(element.renderObject);
}
