import 'package:posthog_flutter/src/posthog_config.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';

extension SessionReplayMasking on PostHogSessionReplayConfig {
  bool get masksAnyContent =>
      maskAllTexts ||
      maskAllImages ||
      maskCustomPaint ||
      textMaskPolicy != null;

  bool get masksAnyContentOnMobile =>
      masksAnyContent ||
      PostHogMaskController.instance.maskAllTexts ||
      PostHogMaskController.instance.maskAllImages;
}
