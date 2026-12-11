import 'package:flutter/material.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_parser_factory.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_parsers_const.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_data_factory.dart';
import 'package:posthog_flutter/src/replay/element_parsers/element_object_parser.dart';
import 'package:posthog_flutter/src/replay/element_parsers/root_element_provider.dart';
import 'package:posthog_flutter/src/replay/mask/widget_elements_decipher.dart';
import 'package:posthog_flutter/src/util/logging.dart';

class PostHogMaskController {
  late Map<String, ElementParser> parsers;

  bool _maskAllTexts;
  bool _maskAllImages;
  PostHogSessionReplayConfig? _config;

  /// Local flag OR'd with the value native resolved from remote config.
  bool get maskAllTexts => _maskAllTexts;
  bool get maskAllImages => _maskAllImages;

  bool _nativeTexts = false;
  bool _nativeImages = false;

  int _maskEpoch = 0;

  /// Changes on every [refreshParsers] and whenever [applyNativeMask] turns a
  /// flag on; a native flag turning off leaves it alone. A frame records the
  /// epoch when its capture starts, and the sender drops it when the epoch
  /// has changed by the time it is sent.
  int get maskEpoch => _maskEpoch;

  final GlobalKey containerKey = GlobalKey();

  final WidgetElementsDecipher _widgetScraper;

  PostHogMaskController._privateConstructor(PostHogSessionReplayConfig? config)
      : _config = config,
        _maskAllTexts = config?.maskAllTexts ?? true,
        _maskAllImages = config?.maskAllImages ?? true,
        _widgetScraper = WidgetElementsDecipher(
          elementDataFactory: ElementDataFactory(),
          elementObjectParser: ElementObjectParser(),
          rootElementProvider: RootElementProvider(),
        ) {
    parsers = _buildParsers();
  }

  Map<String, ElementParser> _buildParsers() {
    return ElementParsersConst(
      DefaultElementParserFactory(),
      _config,
      maskAllTexts: _maskAllTexts,
      maskAllImages: _maskAllImages,
    ).parsersMap;
  }

  /// Rebuilds the parser map for [config]. The singleton captures the config
  /// present at first access, which a later `setup()` with different masking
  /// flags would otherwise never update.
  ///
  /// Always bumps [maskEpoch]: the reset drops any flag native turned on, and
  /// a capture already waiting on the frame would walk the looser parsers.
  void refreshParsers(PostHogSessionReplayConfig? config) {
    _maskEpoch++;
    _config = config;
    _nativeTexts = false;
    _nativeImages = false;
    _maskAllTexts = config?.maskAllTexts ?? true;
    _maskAllImages = config?.maskAllImages ?? true;
    parsers = _buildParsers();
  }

  /// Applies the flags native resolved from remote config on top of the local
  /// ones. A null flag keeps the last value native reported. Returns true
  /// when a flag went from off to on, which makes frames built under the
  /// looser flags stale.
  bool applyNativeMask(bool? maskAllTexts, bool? maskAllImages) {
    _nativeTexts = maskAllTexts ?? _nativeTexts;
    _nativeImages = maskAllImages ?? _nativeImages;
    final texts = (_config?.maskAllTexts ?? true) || _nativeTexts;
    final images = (_config?.maskAllImages ?? true) || _nativeImages;
    if (texts == _maskAllTexts && images == _maskAllImages) {
      return false;
    }
    final tightened = (texts && !_maskAllTexts) || (images && !_maskAllImages);
    if (tightened) {
      _maskEpoch++;
    }
    _maskAllTexts = texts;
    _maskAllImages = images;
    parsers = _buildParsers();
    return tightened;
  }

  static final PostHogMaskController instance =
      PostHogMaskController._privateConstructor(
    Posthog().config?.sessionReplayConfig,
  );

  /// Extracts a flattened list of [ElementData] objects for every element in
  /// the widget tree that matched a masking rule, at any depth.
  List<ElementData>? getCurrentWidgetsElements() {
    final context = containerKey.currentContext;

    if (context == null) {
      printIfDebug('Error: containerKey.currentContext is null.');
      return null;
    }

    try {
      final widgetElementsTree = _widgetScraper.parseRenderTree(context);

      if (widgetElementsTree == null) {
        printIfDebug('Error: widgetElementsTree is null after parsing.');
        return null;
      }

      return widgetElementsTree.extractRects();
    } catch (e) {
      printIfDebug(
        'Error during render tree parsing or rectangle extraction: $e',
      );
      return null;
    }
  }

  /// Single-walk variant used by web canvas masking: one [parseRenderTree]
  /// producing both the explicit-mask set and (optionally) the full text/image
  /// set, instead of two separate walks. Returns null when the tree can't be
  /// walked (no [PostHogWidget] mounted, or parsing failed) so callers can
  /// fail closed.
  List<ElementData>? getMaskElements({required bool includeAllWidgets}) {
    final context = containerKey.currentContext;

    if (context == null) {
      printIfDebug('Error: containerKey.currentContext is null.');
      return null;
    }

    try {
      final widgetElementsTree = _widgetScraper.parseRenderTree(context);

      if (widgetElementsTree == null) {
        printIfDebug('Error: widgetElementsTree is null after parsing.');
        return null;
      }

      return [
        ...widgetElementsTree.extractMaskWidgetRects(),
        if (includeAllWidgets) ...widgetElementsTree.extractRects(),
      ];
    } catch (e) {
      printIfDebug(
        'Error during render tree parsing or rectangle extraction: $e',
      );
      return null;
    }
  }

  List<ElementData>? getPostHogWidgetWrapperElements() {
    final context = containerKey.currentContext;

    if (context == null) {
      printIfDebug('Error: containerKey.currentContext is null.');
      return null;
    }

    try {
      final widgetElementsTree = _widgetScraper.parseRenderTree(context);

      if (widgetElementsTree == null) {
        printIfDebug('Error: widgetElementsTree is null after parsing.');
        return null;
      }

      return widgetElementsTree.extractMaskWidgetRects();
    } catch (e) {
      printIfDebug(
        'Error during render tree parsing or rectangle extraction: $e',
      );
      return null;
    }
  }
}
