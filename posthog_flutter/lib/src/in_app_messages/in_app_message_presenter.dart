import 'dart:async';

import 'package:flutter/material.dart';

import '../posthog_observer.dart';
import '../util/logging.dart';
import 'in_app_message.dart';
import 'posthog_in_app_messages.dart';
import 'widgets/in_app_message_view.dart';

/// Shows [message] as a popup in the navigator [PosthogObserver] last saw.
/// Returns null when there is no navigator yet or the format is not a popup.
Future<PostHogInAppMessageButton?>? presentInAppMessage(
  PostHogInAppMessage message,
  PostHogInAppMessages controller,
) {
  final context = PosthogObserver.currentContext;
  if (context == null || !context.mounted) {
    printIfDebug(
      '[PostHog] No navigator to show the in-app message yet. Add PosthogObserver to navigatorObservers.',
    );
    return null;
  }
  void onLink(String url) => unawaited(controller.openLink(
        url,
        action: PostHogInAppButtonAction.url,
      ));

  switch (message.format) {
    case PostHogInAppMessageFormat.modal:
      return showInAppMessageDialog(context, message, onLink: onLink);
    case PostHogInAppMessageFormat.bottomSheet:
      return _showBottomSheet(context, message, onLink);
    case PostHogInAppMessageFormat.fullScreen:
      return _showFullScreen(context, message, onLink);
    case PostHogInAppMessageFormat.banner:
      return _showBanner(context, message, onLink);
    case PostHogInAppMessageFormat.tooltip:
    case PostHogInAppMessageFormat.inline:
    case PostHogInAppMessageFormat.unknown:
      return null;
  }
}

/// Shows [message] in a dialog. Also used to open a message from the inbox.
Future<PostHogInAppMessageButton?> showInAppMessageDialog(
  BuildContext context,
  PostHogInAppMessage message, {
  required ValueChanged<String> onLink,
}) {
  return showDialog<PostHogInAppMessageButton>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: message.dismissible,
    builder: (dialogContext) {
      final palette = resolveInAppPalette(dialogContext, message);
      final radius = inAppCornerRadius(message);
      return PopScope(
        canPop: message.dismissible,
        child: Dialog(
          backgroundColor: palette.background,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: InAppMessageView(
              message: message,
              onButton: (button) => Navigator.of(dialogContext).pop(button),
              onLink: onLink,
              onClose: message.dismissible
                  ? () => Navigator.of(dialogContext).pop()
                  : null,
            ),
          ),
        ),
      );
    },
  );
}

Future<PostHogInAppMessageButton?> _showBottomSheet(
  BuildContext context,
  PostHogInAppMessage message,
  ValueChanged<String> onLink,
) {
  final radius = inAppCornerRadius(message, fallback: 16);
  return showModalBottomSheet<PostHogInAppMessageButton>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    isDismissible: message.dismissible,
    enableDrag: message.dismissible,
    backgroundColor: resolveInAppPalette(context, message).background,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(radius)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (sheetContext) => PopScope(
      canPop: message.dismissible,
      child: SafeArea(
        child: InAppMessageView(
          message: message,
          onButton: (button) => Navigator.of(sheetContext).pop(button),
          onLink: onLink,
          onClose: message.dismissible
              ? () => Navigator.of(sheetContext).pop()
              : null,
        ),
      ),
    ),
  );
}

Future<PostHogInAppMessageButton?> _showFullScreen(
  BuildContext context,
  PostHogInAppMessage message,
  ValueChanged<String> onLink,
) {
  return Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<PostHogInAppMessageButton>(
      fullscreenDialog: true,
      builder: (routeContext) => PopScope(
        canPop: message.dismissible,
        child: Scaffold(
          backgroundColor:
              resolveInAppPalette(routeContext, message).background,
          body: SafeArea(
            child: InAppMessageView(
              message: message,
              expand: true,
              padding: const EdgeInsets.fromLTRB(24, 48, 24, 24),
              onButton: (button) => Navigator.of(routeContext).pop(button),
              onLink: onLink,
              onClose: message.dismissible
                  ? () => Navigator.of(routeContext).pop()
                  : null,
            ),
          ),
        ),
      ),
    ),
  );
}

Future<PostHogInAppMessageButton?>? _showBanner(
  BuildContext context,
  PostHogInAppMessage message,
  ValueChanged<String> onLink,
) {
  final overlay = Navigator.of(context, rootNavigator: true).overlay;
  if (overlay == null) return null;
  final completer = Completer<PostHogInAppMessageButton?>();
  late final OverlayEntry entry;
  void close([PostHogInAppMessageButton? button]) {
    if (completer.isCompleted) return;
    entry.remove();
    completer.complete(button);
  }

  final atTop = message.position == 'top';
  entry = OverlayEntry(
    builder: (entryContext) {
      final palette = resolveInAppPalette(entryContext, message);
      return Positioned(
        top: atTop ? 0 : null,
        bottom: atTop ? null : 0,
        left: 0,
        right: 0,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Material(
              key: const ValueKey('posthog-in-app-banner'),
              color: palette.background,
              elevation: 6,
              borderRadius: BorderRadius.circular(inAppCornerRadius(message)),
              clipBehavior: Clip.antiAlias,
              child: InAppMessageView(
                message: message,
                carouselHeight: 180,
                padding: const EdgeInsets.all(16),
                onButton: close,
                onLink: onLink,
                onClose: message.dismissible ? close : null,
              ),
            ),
          ),
        ),
      );
    },
  );
  overlay.insert(entry);
  return completer.future;
}
