import 'dart:async';

import 'package:flutter/material.dart';

import '../in_app_message.dart';
import '../in_app_message_selection.dart';
import '../posthog_in_app_messages.dart';
import 'in_app_message_view.dart';

/// Renders the newest inline in-app message targeted at the slot [id], and
/// nothing when there is none. Stays until the person dismisses it.
class PosthogInAppSlot extends StatefulWidget {
  const PosthogInAppSlot({
    super.key,
    required this.id,
    this.padding = const EdgeInsets.all(12),
    this.controller,
  });

  /// The slot id a workflow's in-app step targets, such as `home_top`.
  final String id;
  final EdgeInsets padding;

  /// Defaults to `Posthog().inAppMessages`.
  final PostHogInAppMessages? controller;

  @override
  State<PosthogInAppSlot> createState() => _PosthogInAppSlotState();
}

class _PosthogInAppSlotState extends State<PosthogInAppSlot> {
  PostHogInAppMessages get _messages =>
      widget.controller ?? PostHogInAppMessages.instance;

  PostHogInAppMessage? _pick(List<PostHogInAppMessage> all) {
    final now = DateTime.now();
    final matching = all
        .where((m) =>
            m.format == PostHogInAppMessageFormat.inline &&
            m.slotId == widget.id &&
            !m.isExpired(now) &&
            !_messages.isDismissed(m.id))
        .toList()
      ..sort(newestFirst);
    return matching.isEmpty ? null : matching.first;
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<PostHogInAppMessage>>(
      valueListenable: _messages.messages,
      builder: (context, all, _) {
        final message = _pick(all);
        if (message == null) return const SizedBox.shrink();
        if (message.shownAt == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) unawaited(_messages.markShown(message));
          });
        }
        final palette = resolveInAppPalette(context, message);
        return Padding(
          padding: widget.padding,
          child: Material(
            key: ValueKey('posthog-in-app-slot-${widget.id}'),
            color: palette.background,
            borderRadius: BorderRadius.circular(inAppCornerRadius(message)),
            clipBehavior: Clip.antiAlias,
            elevation: 1,
            child: InAppMessageView(
              message: message,
              carouselHeight: 200,
              padding: const EdgeInsets.all(16),
              onButton: (button) =>
                  unawaited(_messages.handleButton(message, button)),
              onLink: (url) => unawaited(
                _messages.openLink(url, action: PostHogInAppButtonAction.url),
              ),
              onClose: message.dismissible
                  ? () => unawaited(_messages.dismiss(message))
                  : null,
            ),
          ),
        );
      },
    );
  }
}
