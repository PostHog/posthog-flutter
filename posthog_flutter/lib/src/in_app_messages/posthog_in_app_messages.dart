import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
// ignore: unnecessary_import
import 'package:meta/meta.dart';

import '../posthog.dart';
import '../posthog_config.dart';
import '../posthog_flutter_platform_interface.dart';
import '../util/logging.dart';
import 'in_app_message.dart';
import 'in_app_message_presenter.dart';
import 'in_app_message_selection.dart';
import 'platform/in_app_platform.dart';

/// Called with each message before the SDK shows it as a popup. Return false
/// to show it yourself instead.
typedef PostHogInAppMessageHandler = bool Function(PostHogInAppMessage message);

/// Called when a link or deep link button is tapped. Return true when the app
/// handled the link, so the SDK does not open it.
typedef PostHogInAppButtonHandler = FutureOr<bool> Function(
  PostHogInAppMessage message,
  PostHogInAppMessageButton button,
);

/// Shows [message] and completes with the tapped button, or null when the
/// person closed it. Returns null right away when nothing could be shown.
@internal
typedef InAppMessagePresenter = Future<PostHogInAppMessageButton?>? Function(
  PostHogInAppMessage message,
  PostHogInAppMessages controller,
);

/// What the controller needs from the SDK and the platform, so tests can
/// replace it.
@internal
class InAppMessagesHost {
  const InAppMessagesHost();

  Future<InAppHttpResponse> request(Uri url,
          {Map<String, Object?>? jsonBody}) =>
      inAppHttpRequest(url, jsonBody: jsonBody);

  Future<String?> readCache(String key) => inAppReadCache(key);

  Future<void> writeCache(String key, String value) =>
      inAppWriteCache(key, value);

  Future<String> distinctId() => Posthog().getDistinctId();

  String? currentScreen() => Posthog().currentScreen;

  Future<void> capture(String event, Map<String, Object> properties) =>
      Posthog().capture(eventName: event, properties: properties);

  Future<void> flush() => Posthog().flush();

  Future<void> openUrl(String url) async {
    if (!await inAppOpenInBrowser(url)) {
      await PosthogFlutterPlatformInterface.instance.openUrl(url);
    }
  }

  DateTime now() => DateTime.now();
}

/// In-app messages sent to this person by workflows.
///
/// The SDK fetches messages when the app starts, comes back after a minute in
/// the background, changes screen, or identifies a new person. It shows the
/// newest popup message it has not shown on this device yet. Popups need
/// [PosthogObserver] in the app's `navigatorObservers`.
///
/// Access it with `Posthog().inAppMessages`.
class PostHogInAppMessages with WidgetsBindingObserver {
  /// Creates a standalone controller. Apps use `Posthog().inAppMessages`.
  @visibleForTesting
  PostHogInAppMessages({
    InAppMessagesHost host = const InAppMessagesHost(),
    InAppMessagePresenter presenter = presentInAppMessage,
  })  : _host = host,
        _presenter = presenter;

  /// The instance behind `Posthog().inAppMessages`.
  static final instance = PostHogInAppMessages();

  final InAppMessagesHost _host;
  final InAppMessagePresenter _presenter;

  /// Called before each popup. Return false to suppress the built-in popup.
  PostHogInAppMessageHandler? onMessage;

  /// Called when a link or deep link button is tapped, before the SDK opens
  /// it. Return true when the app handled it.
  PostHogInAppButtonHandler? onButtonAction;

  final _messages = ValueNotifier<List<PostHogInAppMessage>>(const []);
  final _seenOnDevice = <String>{};
  final _dismissedOnDevice = <String>{};
  final _shownThisSession = <String>{};
  final _callbackDecisions = <String, bool>{};

  String? _apiHost;
  String? _token;
  bool _enabled = false;
  int _generation = 0;
  bool _observingLifecycle = false;

  String? _distinctId;
  String? _identityToken;
  bool _identityRequired = false;
  bool _identityRequiredLogged = false;

  Future<List<PostHogInAppMessage>>? _inFlight;
  bool _presenting = false;
  Timer? _delayTimer;
  DateTime? _backgroundedAt;

  /// Messages for the current person, newest first.
  List<PostHogInAppMessage> getMessages() => _messages.value;

  /// Notifies when the message list changes. Used by the inbox and slot
  /// widgets.
  ValueListenable<List<PostHogInAppMessage>> get messages => _messages;

  /// Whether the project has in-app messages turned on and the SDK is
  /// fetching them.
  bool get isEnabled => _enabled;

  /// Whether a message was dismissed on this device.
  bool isDismissed(String messageId) => _dismissedOnDevice.contains(messageId);

  /// Sets the token that proves who the current person is, when the project
  /// requires one. Pass null to clear it.
  Future<void> setIdentityToken(String? token) async {
    _identityToken = (token == null || token.isEmpty) ? null : token;
    _identityRequired = false;
    _identityRequiredLogged = false;
    if (_identityToken != null) await reload();
  }

  /// Fetches messages now. Concurrent calls share one request.
  Future<List<PostHogInAppMessage>> reload() {
    if (!_enabled) return Future.value(_messages.value);
    final existing = _inFlight;
    if (existing != null) return existing;
    late final Future<List<PostHogInAppMessage>> request;
    request = _fetch().whenComplete(() {
      if (identical(_inFlight, request)) _inFlight = null;
    });
    return _inFlight = request;
  }

  /// Records that [message] was shown. Only the first call per message counts.
  Future<void> markShown(PostHogInAppMessage message) async {
    if (!_shownThisSession.add(message.id)) return;
    _seenOnDevice.add(message.id);
    _setTimestamp(message.id, 'shown_at');
    unawaited(_saveCache());
    await _track(message, 'shown');
  }

  /// Records a tap on [message], optionally on one of its buttons.
  Future<void> markClicked(
    PostHogInAppMessage message, {
    PostHogInAppMessageButton? button,
  }) async {
    _setTimestamp(message.id, 'clicked_at');
    await _track(message, 'clicked', {
      if (button != null) r'$in_app_button_id': button.id,
      if (button != null) r'$in_app_button_action': button.action.wireName,
    });
  }

  /// Records that [message] was dismissed and hides it on this device.
  Future<void> dismiss(PostHogInAppMessage message) async {
    _seenOnDevice.add(message.id);
    _dismissedOnDevice.add(message.id);
    _messages.value = List.of(_messages.value);
    unawaited(_saveCache());
    await _track(message, 'dismissed');
  }

  /// Records that [message] was read in the inbox.
  Future<void> markRead(PostHogInAppMessage message) async {
    _setTimestamp(message.id, 'read_at');
    unawaited(_saveCache());
    await _track(message, 'read');
  }

  /// Handles a button tap: records the click, then dismisses or opens the
  /// button's link.
  Future<void> handleButton(
    PostHogInAppMessage message,
    PostHogInAppMessageButton button,
  ) async {
    await markClicked(message, button: button);
    if (button.action == PostHogInAppButtonAction.dismiss) {
      await dismiss(message);
      return;
    }
    await openLink(button.url,
        action: button.action, message: message, button: button);
  }

  /// Opens a link from a button or from message text, unless the app's
  /// [onButtonAction] handles it.
  @internal
  Future<void> openLink(
    String? url, {
    required PostHogInAppButtonAction action,
    PostHogInAppMessage? message,
    PostHogInAppMessageButton? button,
  }) async {
    final handler = onButtonAction;
    if (handler != null && message != null && button != null) {
      try {
        if (await handler(message, button)) return;
      } catch (e) {
        printIfDebug('[PostHog] In-app message button handler threw: $e');
      }
    }
    if (!isOpenableLink(action, url)) {
      printIfDebug('[PostHog] Not opening in-app message link: $url');
      return;
    }
    try {
      await _host.openUrl(url!.trim());
    } catch (e) {
      printIfDebug('[PostHog] Could not open in-app message link: $e');
    }
  }

  /// Starts fetching for [config]. Called by `Posthog().setup()`.
  @internal
  Future<void> start(PostHogConfig config) async {
    stop();
    if (!config.inAppMessages) return;
    final generation = _generation;
    _apiHost = config.host.replaceAll(RegExp(r'/+$'), '');
    _token = config.projectToken;
    _observeLifecycle();
    await _loadCache();
    if (generation != _generation) return;
    final enabled = await _fetchEnabled();
    if (generation != _generation) return;
    _enabled = enabled;
    if (enabled) await reload();
  }

  /// Stops fetching and forgets the in-memory state. Called on `close()`.
  @internal
  void stop() {
    _generation++;
    _enabled = false;
    _inFlight = null;
    _delayTimer?.cancel();
    _delayTimer = null;
    _messages.value = const [];
    _seenOnDevice.clear();
    _dismissedOnDevice.clear();
    _shownThisSession.clear();
    _callbackDecisions.clear();
    _distinctId = null;
    _identityRequired = false;
    _identityRequiredLogged = false;
    if (_observingLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
      _observingLifecycle = false;
    }
  }

  /// Called after identify, alias and reset, which may change the person.
  @internal
  void onPersonChanged({bool reset = false}) {
    if (reset) {
      _identityToken = null;
      _identityRequired = false;
      _identityRequiredLogged = false;
    }
    if (_enabled) unawaited(reload());
  }

  /// Called on every screen view.
  @internal
  void onScreen() {
    if (!_enabled) return;
    _maybePresent();
    unawaited(reload());
  }

  /// Called when [PosthogObserver] has a navigator to show popups in.
  @internal
  void onContextAvailable() {
    _observeLifecycle();
    _maybePresent();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        final since = _backgroundedAt;
        _backgroundedAt = null;
        if (since != null &&
            _host.now().difference(since) > const Duration(seconds: 60)) {
          unawaited(reload());
        }
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _backgroundedAt ??= _host.now();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _observeLifecycle() {
    if (_observingLifecycle) return;
    try {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    } catch (_) {
      // No binding yet; PosthogObserver retries once the app has a navigator.
    }
  }

  Future<bool> _fetchEnabled() async {
    try {
      final response = await _host.request(
        Uri.parse('$_apiHost/array/${Uri.encodeComponent(_token!)}/config'),
      );
      final body = response.body;
      if (response.status == 200 && body is Map) {
        final enabled = body['inAppMessages'] == true;
        _cachedEnabled = enabled;
        unawaited(_saveCache());
        return enabled;
      }
    } catch (e) {
      printIfDebug(
          '[PostHog] Could not load remote config for in-app messages: $e');
    }
    return _cachedEnabled ?? false;
  }

  bool? _cachedEnabled;

  Future<List<PostHogInAppMessage>> _fetch() async {
    final generation = _generation;
    try {
      if (_identityRequired && _identityToken == null) return _messages.value;
      final distinctId = await _host.distinctId();
      if (generation != _generation || distinctId.isEmpty) {
        return _messages.value;
      }
      if (_distinctId != null && _distinctId != distinctId) {
        _messages.value = const [];
        _delayTimer?.cancel();
        _delayTimer = null;
      }
      _distinctId = distinctId;

      final response = await _host.request(
        Uri.parse('$_apiHost/api/in_app_messages/'),
        jsonBody: {
          'token': _token,
          'distinct_id': distinctId,
          if (_identityToken != null) 'identity_token': _identityToken,
        },
      );
      if (generation != _generation || _distinctId != distinctId) {
        return _messages.value;
      }
      final body = response.body;
      if (response.status != 200 || body is! Map) {
        printIfDebug(
            '[PostHog] In-app messages request failed: ${response.status}');
        return _messages.value;
      }
      if (body['identity_required'] == true) {
        _identityRequired = true;
        if (!_identityRequiredLogged) {
          _identityRequiredLogged = true;
          printIfDebug(
            '[PostHog] In-app messages need an identity token. Call Posthog().inAppMessages.setIdentityToken().',
          );
        }
        _messages.value = const [];
        unawaited(_saveCache());
        return _messages.value;
      }
      final raw = body['messages'];
      final parsed = raw is List
          ? raw
              .map(PostHogInAppMessage.fromJson)
              .whereType<PostHogInAppMessage>()
              .toList()
          : <PostHogInAppMessage>[];
      parsed.sort(newestFirst);
      _messages.value = List.unmodifiable(parsed);
      unawaited(_saveCache());
      return _messages.value;
    } catch (e) {
      printIfDebug('[PostHog] In-app messages request failed: $e');
      return _messages.value;
    } finally {
      if (generation == _generation) _maybePresent();
    }
  }

  void _maybePresent() {
    if (!_enabled || _presenting || _delayTimer != null) return;
    final now = _host.now();
    final skipped = {
      ..._seenOnDevice,
      for (final entry in _callbackDecisions.entries)
        if (!entry.value) entry.key,
    };
    final message = nextPopup(
      _messages.value,
      seenOnDevice: skipped,
      currentScreen: _host.currentScreen(),
      now: now,
    );
    if (message == null) return;

    final handler = onMessage;
    if (handler != null && !_callbackDecisions.containsKey(message.id)) {
      var render = true;
      try {
        render = handler(message);
      } catch (e) {
        printIfDebug('[PostHog] In-app message handler threw: $e');
      }
      _callbackDecisions[message.id] = render;
      if (!render) {
        _maybePresent();
        return;
      }
    }

    final delay = popupDelay(message);
    if (delay == Duration.zero) {
      _present(message);
      return;
    }
    final generation = _generation;
    _delayTimer = Timer(delay, () {
      _delayTimer = null;
      if (generation != _generation) return;
      final stillWanted = isPopupCandidate(
            message,
            seenOnDevice: _seenOnDevice,
            now: _host.now(),
          ) &&
          matchesScreen(message, _host.currentScreen()) &&
          _messages.value.any((m) => m.id == message.id);
      if (stillWanted) {
        _present(message);
      } else {
        _maybePresent();
      }
    });
  }

  void _present(PostHogInAppMessage message) {
    final shown = _presenter(message, this);
    if (shown == null) return;
    _presenting = true;
    unawaited(markShown(message));
    unawaited(_awaitOutcome(message, shown));
  }

  Future<void> _awaitOutcome(
    PostHogInAppMessage message,
    Future<PostHogInAppMessageButton?> shown,
  ) async {
    final generation = _generation;
    try {
      final button = await shown;
      if (generation != _generation) return;
      if (button == null) {
        await dismiss(message);
      } else {
        await handleButton(message, button);
      }
    } catch (e) {
      printIfDebug('[PostHog] In-app message popup failed: $e');
    } finally {
      _presenting = false;
      if (generation == _generation) _maybePresent();
    }
  }

  void _setTimestamp(String messageId, String field) {
    final now = _host.now();
    _messages.value = List.unmodifiable(_messages.value.map(
      (m) => m.id == messageId ? m.withTimestamp(field, now) : m,
    ));
  }

  Future<void> _track(
    PostHogInAppMessage message,
    String event, [
    Map<String, Object> extra = const {},
  ]) async {
    final attribution = message.attribution;
    final properties = <String, Object>{
      r'$in_app_message_id': message.id,
      if (attribution.workflowId != null)
        r'$in_app_workflow_id': attribution.workflowId!,
      if (attribution.actionId != null)
        r'$in_app_action_id': attribution.actionId!,
      if (attribution.invocationId != null)
        r'$in_app_invocation_id': attribution.invocationId!,
      if (attribution.parentRunId != null)
        r'$in_app_parent_run_id': attribution.parentRunId!,
      r'$in_app_message_format': message.format.wireName,
      ...extra,
    };
    try {
      await _host.capture('\$in_app_message_$event', properties);
      // A link button may send the person out of the app right after this.
      await _host.flush();
    } catch (e) {
      printIfDebug('[PostHog] Could not capture in-app message event: $e');
    }
    await _sendServerEvent(message, event);
  }

  Future<void> _sendServerEvent(
      PostHogInAppMessage message, String event) async {
    final distinctId = _distinctId;
    if (_apiHost == null || _token == null || distinctId == null) return;
    try {
      final response = await _host.request(
        Uri.parse('$_apiHost/api/in_app_messages/events/'),
        jsonBody: {
          'token': _token,
          'distinct_id': distinctId,
          if (_identityToken != null) 'identity_token': _identityToken,
          'message_id': message.id,
          'event': event,
        },
      );
      if (response.status == 404) {
        _messages.value = List.unmodifiable(
          _messages.value.where((m) => m.id != message.id),
        );
        unawaited(_saveCache());
      } else if (response.status != 200 && response.status != 401) {
        printIfDebug(
            '[PostHog] In-app message event failed: ${response.status}');
      }
    } catch (e) {
      printIfDebug('[PostHog] In-app message event failed: $e');
    }
  }

  String get _cacheKey =>
      'in_app_messages_${_token!.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}';

  Future<void> _loadCache() async {
    final raw = await _host.readCache(_cacheKey);
    if (raw == null) return;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return;
      final enabled = json['enabled'];
      if (enabled is bool) _cachedEnabled = enabled;
      final distinctId = json['distinct_id'];
      if (distinctId is String) _distinctId = distinctId;
      _seenOnDevice.addAll(_strings(json['seen']));
      _dismissedOnDevice.addAll(_strings(json['dismissed']));
      final messages = json['messages'];
      if (messages is List) {
        _messages.value = List.unmodifiable(messages
            .map(PostHogInAppMessage.fromJson)
            .whereType<PostHogInAppMessage>()
            .toList()
          ..sort(newestFirst));
      }
    } catch (e) {
      printIfDebug('[PostHog] Ignoring unreadable in-app message cache: $e');
    }
  }

  Future<void> _saveCache() async {
    if (_token == null) return;
    // Keep the newest ids; the server also remembers what was shown.
    List<String> recent(Set<String> ids) =>
        ids.length <= 200 ? ids.toList() : ids.skip(ids.length - 200).toList();
    await _host.writeCache(
      _cacheKey,
      jsonEncode({
        'enabled': _cachedEnabled,
        'distinct_id': _distinctId,
        'seen': recent(_seenOnDevice),
        'dismissed': recent(_dismissedOnDevice),
        'messages': [for (final m in _messages.value) m.toJson()],
      }),
    );
  }

  static Iterable<String> _strings(Object? value) =>
      value is List ? value.whereType<String>() : const [];
}
