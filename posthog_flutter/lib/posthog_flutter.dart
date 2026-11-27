/// Public Flutter API for the PostHog SDK.
library posthog_flutter;

export 'src/error_tracking/posthog_isolate_extension.dart';
export 'src/feature_flag_result.dart';
export 'src/feature_flags_loaded.dart';
export 'src/in_app_messages/in_app_message.dart'
    show
        PostHogInAppMessage,
        PostHogInAppMessageButton,
        PostHogInAppMessagePage,
        PostHogInAppMessageTheme,
        PostHogInAppMessagePalette,
        PostHogInAppMessageDisplay,
        PostHogInAppMessageAttribution,
        PostHogInAppMessageFormat,
        PostHogInAppMessagePlacement,
        PostHogInAppButtonAction,
        PostHogInAppDisplayTrigger,
        PostHogInAppColorScheme;
export 'src/in_app_messages/posthog_in_app_messages.dart'
    show
        PostHogInAppMessages,
        PostHogInAppMessageHandler,
        PostHogInAppButtonHandler;
export 'src/in_app_messages/widgets/posthog_in_app_inbox.dart';
export 'src/in_app_messages/widgets/posthog_in_app_slot.dart';
export 'src/logs/posthog_log_record.dart';
export 'src/logs/posthog_log_severity.dart';
export 'src/logs/posthog_logger.dart' hide CaptureLog;
export 'src/posthog.dart';
export 'src/posthog_config.dart';
export 'src/posthog_event.dart';
export 'src/posthog_observer.dart';
export 'src/posthog_widget.dart' hide PostHogWidgetState;
export 'src/replay/mask/posthog_mask_widget.dart' hide PostHogMaskWidgetState;
export 'src/replay/mask/posthog_unmask_widget.dart';
export 'src/replay/mask/posthog_platform_view.dart';
export 'src/replay/mask/posthog_text_mask.dart';
