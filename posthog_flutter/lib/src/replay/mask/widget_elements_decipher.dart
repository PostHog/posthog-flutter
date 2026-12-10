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
    element.visitChildren((childElement) {
      if (!onstage.contains(childElement)) {
        _parseOffstageInk(parentData, childElement, masked: maskedSubtree);
      }
    });
  }

  void _parseOffstageInk(
    ElementData activeElementData,
    Element element, {
    required bool masked,
  }) {
    if (element.widget is PostHogUnmaskWidget) return;
    final maskedSubtree = masked || element.widget is PostHogMaskWidget;
    if (element is RenderObjectElement) {
      final renderObject = element.renderObject;
      // Ink below this Material paints on it, and an offstage Material never
      // paints.
      if (renderObject is MaterialInkController ||
          !DecorationImageParser.isPaintedByParent(renderObject)) {
        return;
      }
    }
    if (maskedSubtree || PostHogMaskController.instance.maskAllImages) {
      _elementObjectParser.relateOffstageInk(
        activeElementData,
        element,
        _paintedMaterials,
        explicitMask: maskedSubtree,
      );
    }
    element.visitChildren(
      (childElement) => _parseOffstageInk(
        activeElementData,
        childElement,
        masked: maskedSubtree,
      ),
    );
  }
}
