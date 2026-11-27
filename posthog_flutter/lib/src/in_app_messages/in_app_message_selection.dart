import 'in_app_message.dart';

/// The formats this SDK can show as a popup. Tooltips need an anchor the
/// Flutter SDK has no way to resolve, and inline messages only render in a
/// `PosthogInAppSlot`.
const popupFormats = {
  PostHogInAppMessageFormat.modal,
  PostHogInAppMessageFormat.banner,
  PostHogInAppMessageFormat.bottomSheet,
  PostHogInAppMessageFormat.fullScreen,
};

/// Whether [message]'s display trigger lets it show on [currentScreen].
bool matchesScreen(PostHogInAppMessage message, String? currentScreen) {
  switch (message.display.trigger) {
    case PostHogInAppDisplayTrigger.nextOpen:
      return true;
    case PostHogInAppDisplayTrigger.url:
      return false;
    case PostHogInAppDisplayTrigger.screen:
      final wanted = message.display.screenName?.trim();
      if (wanted == null || wanted.isEmpty || currentScreen == null) {
        return false;
      }
      // PosthogObserver reports the "/" route as "root ('/')".
      final current = currentScreen == "root ('/')" ? '/' : currentScreen;
      return wanted == current.trim();
  }
}

/// Whether [message] may still pop up on this device.
bool isPopupCandidate(
  PostHogInAppMessage message, {
  required Set<String> seenOnDevice,
  required DateTime now,
}) =>
    message.placement.showsAsPopup &&
    popupFormats.contains(message.format) &&
    message.shownAt == null &&
    !seenOnDevice.contains(message.id) &&
    !message.isExpired(now);

/// The newest message that should pop up on [currentScreen], if any.
PostHogInAppMessage? nextPopup(
  Iterable<PostHogInAppMessage> messages, {
  required Set<String> seenOnDevice,
  required String? currentScreen,
  required DateTime now,
}) {
  final candidates = messages
      .where((m) =>
          isPopupCandidate(m, seenOnDevice: seenOnDevice, now: now) &&
          matchesScreen(m, currentScreen))
      .toList()
    ..sort(newestFirst);
  return candidates.isEmpty ? null : candidates.first;
}

int newestFirst(PostHogInAppMessage a, PostHogInAppMessage b) =>
    b.createdAt.compareTo(a.createdAt);

/// How long to wait before showing [message]. Capped at one day.
Duration popupDelay(PostHogInAppMessage message) {
  final seconds = message.display.delaySeconds;
  if (seconds == null || seconds.isNaN || seconds <= 0) return Duration.zero;
  const maxDelay = Duration(days: 1);
  if (seconds >= maxDelay.inSeconds) return maxDelay;
  return Duration(milliseconds: (seconds * 1000).round());
}

/// Whether a button's link may be opened. `url` buttons open only web links;
/// `deep_link` buttons open any scheme that cannot run script.
bool isOpenableLink(PostHogInAppButtonAction action, String? url) {
  if (url == null) return false;
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme) return false;
  final scheme = uri.scheme.toLowerCase();
  switch (action) {
    case PostHogInAppButtonAction.url:
      return (scheme == 'http' || scheme == 'https') && uri.host.isNotEmpty;
    case PostHogInAppButtonAction.deepLink:
      return !const {'javascript', 'vbscript', 'data', 'file', 'blob'}
          .contains(scheme);
    case PostHogInAppButtonAction.dismiss:
      return false;
  }
}
