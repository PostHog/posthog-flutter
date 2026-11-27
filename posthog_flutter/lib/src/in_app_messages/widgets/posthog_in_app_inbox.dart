import 'dart:async';

import 'package:flutter/material.dart';

import '../in_app_message.dart';
import '../in_app_message_presenter.dart';
import '../posthog_in_app_messages.dart';
import 'in_app_message_view.dart';

/// Lists in-app messages sent to the inbox, newest first, with unread ones
/// marked. Tapping a message marks it read and opens it.
class PosthogInAppInbox extends StatelessWidget {
  const PosthogInAppInbox({
    super.key,
    this.onMessageTap,
    this.emptyBuilder,
    this.controller,
  });

  /// Called instead of opening the message in a dialog.
  final ValueChanged<PostHogInAppMessage>? onMessageTap;

  /// Shown when there are no messages. Defaults to a short note.
  final WidgetBuilder? emptyBuilder;

  /// Defaults to `Posthog().inAppMessages`.
  final PostHogInAppMessages? controller;

  @override
  Widget build(BuildContext context) {
    final messages = controller ?? PostHogInAppMessages.instance;
    return ValueListenableBuilder<List<PostHogInAppMessage>>(
      valueListenable: messages.messages,
      builder: (context, all, _) {
        final now = DateTime.now();
        final inbox = all
            .where((m) =>
                m.placement.showsInInbox &&
                !m.isExpired(now) &&
                !messages.isDismissed(m.id))
            .toList(growable: false);
        if (inbox.isEmpty) {
          return emptyBuilder?.call(context) ??
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('No messages yet'),
                ),
              );
        }
        return ListView.separated(
          itemCount: inbox.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (context, index) => _InboxRow(
            message: inbox[index],
            onTap: () => _open(context, messages, inbox[index]),
          ),
        );
      },
    );
  }

  Future<void> _open(
    BuildContext context,
    PostHogInAppMessages messages,
    PostHogInAppMessage message,
  ) async {
    if (!message.isRead) unawaited(messages.markRead(message));
    final onTap = onMessageTap;
    if (onTap != null) {
      onTap(message);
      return;
    }
    final button = await showInAppMessageDialog(
      context,
      message,
      onLink: (url) => unawaited(
        messages.openLink(url, action: PostHogInAppButtonAction.url),
      ),
    );
    if (button != null) await messages.handleButton(message, button);
  }
}

class _InboxRow extends StatelessWidget {
  const _InboxRow({required this.message, required this.onTap});

  final PostHogInAppMessage message;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final page = message.pages.first;
    final unread = !message.isRead;
    final body = page.body;
    return ListTile(
      key: ValueKey('posthog-in-app-inbox-${message.id}'),
      onTap: onTap,
      leading: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: unread
              ? Theme.of(context).colorScheme.primary
              : Colors.transparent,
        ),
      ),
      title: Text(
        page.title ?? body ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontWeight: unread ? FontWeight.w600 : null),
      ),
      subtitle: page.title != null && body != null
          ? Text(
              parseInAppBodyHtml(body)
                  .map((line) => line.map((run) => run.text).join())
                  .join(' '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            )
          : null,
    );
  }
}
