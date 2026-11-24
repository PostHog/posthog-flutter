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

  int _maskEpoch = 0;

  /// Bumped whenever the parsers may mask less than before, so a frame built
  /// against the previous parsers can be dropped before it is sent.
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
    _maskAllTexts = config?.maskAllTexts ?? true;
    _maskAllImages = config?.maskAllImages ?? true;
    parsers = _buildParsers();
  }

  /// Applies the flags native resolved from remote config on top of the local
  /// ones. Returns true when a flag went from off to on, which makes frames
  /// built under the looser flags stale.
  bool applyNativeMask(bool? maskAllTexts, bool? maskAllImages) {
    final localTexts = _config?.maskAllTexts ?? true;
    final localImages = _config?.maskAllImages ?? true;
    final texts = localTexts || maskAllTexts == true;
    final images = localImages || maskAllImages == true;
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
