import 'package:flutter/foundation.dart';
// ignore: unnecessary_import
import 'package:meta/meta.dart';

import 'package:posthog_flutter/src/error_tracking/posthog_error_tracking_autocapture_integration.dart';
import 'package:posthog_flutter/src/error_tracking/posthog_exception.dart';
import 'feature_flag_result.dart';
import 'feature_flags_listeners.dart';
import 'feature_flags_loaded.dart';
import 'logs/posthog_log_record.dart';
import 'logs/posthog_log_severity.dart';
import 'logs/posthog_logger.dart';
import 'posthog_config.dart';
import 'posthog_flutter_io.dart';
import 'posthog_flutter_platform_interface.dart';
import 'posthog_internal_events.dart';
import 'posthog_observer.dart';
import 'replay/mask/posthog_mask_controller.dart';
import 'replay/network_capture_queue.dart';
import 'replay/network_capture_state.dart';
import 'util/logging.dart';
import 'utils/project_token.dart';

/// Entry point for the PostHog Flutter SDK.
///
/// Use the singleton returned by [Posthog] to set up the SDK, capture events,
/// identify users, evaluate feature flags, and control session replay.
class Posthog {
  static PosthogFlutterPlatformInterface get _posthog =>
      PosthogFlutterPlatformInterface.instance;

  static final _instance = Posthog._internal();

  PostHogConfig? _config;

  /// Set when [optOut] stops an in-progress Flutter replay. [optIn] consumes
  /// it to re-arm Flutter capture for the recording native opt-in restarts,
  /// and a replay the caller already stopped is left stopped.
  bool _restartSessionReplayOnEnable = false;

  /// `PosthogFlutterIO` owns mirror updates on mobile; `Posthog` only mirrors
  /// lifecycle transitions for non-IO test fakes and never on Web/Desktop.
  static bool get _shouldSyncMirrorInFacade =>
      !kIsWeb &&
      _posthog is! PosthogFlutterIO &&
      _posthog is! UnsupportedNetworkReplayPlatform;

  /// Returns the singleton PostHog client instance.
  factory Posthog() {
    return _instance;
  }

  String? _currentScreen;

  String? _appLanguageFromApp;
  String? _resolvedAppLanguage;
  String? _sentAppLanguage;

  /// Initializes the PostHog SDK.
  ///
  /// This method sets up the connection to your PostHog instance and prepares
  /// the SDK for tracking events and feature flags.
  ///
  /// The [config] object contains your project token, host, and other settings.
  /// To listen for feature flag load events, call [onFeatureFlags] before this
  /// method.
  ///
  /// Repeated setup reapplies Dart-side settings such as the error-tracking
  /// hooks. Most native settings still require [close] before setup because
  /// the native SDKs ignore repeated setup.
  ///
  /// Returns a [Future] that completes when platform setup has finished.
  ///
  /// **Example:**
  /// ```dart
  /// final config = PostHogConfig('YOUR_PROJECT_TOKEN');
  /// config.host = 'YOUR_POSTHOG_HOST';
  /// Posthog().onFeatureFlags((loaded) {
  ///   // Feature flags are now loaded, you can read flag values here
  /// });
  /// await Posthog().setup(config);
  /// ```
  ///
  /// For Android and iOS, if you are performing a manual setup,
  /// ensure `com.posthog.posthog.AUTO_INIT: false` is set in your native
  /// configuration.
  ///
  /// On Android, add this to the `<application>` element of
  /// `android/app/src/main/AndroidManifest.xml`:
  ///
  /// ```xml
  /// <meta-data android:name="com.posthog.posthog.AUTO_INIT" android:value="false" />
  /// ```
  ///
  /// On iOS, add this to the top-level `<dict>` of `ios/Runner/Info.plist`:
  ///
  /// ```xml
  /// <key>com.posthog.posthog.AUTO_INIT</key>
  /// <false/>
  /// ```
  Future<void> setup(PostHogConfig config) async {
    if (!isUsableProjectToken(config.projectToken)) {
      return Future<void>.value();
    }

    if (!config.enableWindowsAndLinux &&
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux)) {
      return Future<void>.value();
    }

    _config = config; // Store the config
    _restartSessionReplayOnEnable = false;
    if (_shouldSyncMirrorInFacade) {
      PostHogNetworkCaptureState.instance.onSetup(optOut: config.optOut);
      PostHogNetworkCaptureQueue.instance.resetCallbackErrorLog();
    }

    // The mask controller singleton may predate this setup() (or a previous
    // setup() built it with different masking flags); without a refresh the
    // stale parser map would keep deciding what replay masks on every platform.
    PostHogMaskController.instance.refreshParsers(config.sessionReplayConfig);

    if (config.sessionReplay) {
      PostHogInternalEvents.sessionRecordingActive.value = true;
    }

    _installFlutterIntegrations(config);

    await _posthog.setup(config);
    // A new desktop client starts without it.
    if (_sentAppLanguage != null) {
      await _posthog.setAppLanguage(_sentAppLanguage);
    }
  }

  void _installFlutterIntegrations(PostHogConfig config) {
    _uninstallFlutterIntegrations();

    if (config.errorTrackingConfig.captureFlutterErrors ||
        config.errorTrackingConfig.capturePlatformDispatcherErrors ||
        config.errorTrackingConfig.captureIsolateErrors) {
      PostHogErrorTrackingAutoCaptureIntegration.install(
        config: config.errorTrackingConfig,
        posthog: _posthog,
      );
    }
  }

  void _uninstallFlutterIntegrations() {
    // Uninstall exception autocapture integration
    PostHogErrorTrackingAutoCaptureIntegration.uninstall();
  }

  /// The active SDK configuration, if [setup] has completed.
  ///
  /// For internal use by Flutter integrations.
  @internal
  PostHogConfig? get config => _config;

  /// Returns the current screen name or route name.
  ///
  /// Only returns a value if [PosthogObserver] is used.
  @internal
  String? get currentScreen => _currentScreen;

  /// Associates events with a specific user.
  ///
  /// The [userId] is a unique identifier for your user, typically their email or
  /// database ID.
  ///
  /// The optional [userProperties] are person properties set with `$set`.
  ///
  /// The optional [userPropertiesSetOnce] are person properties set with
  /// `$set_once`.
  ///
  /// The optional [options] tell PostHog how to process the `$identify` or
  /// `$set` event this call sends, as described on [capture].
  ///
  /// Returns a [Future] that completes when the identify call has been queued.
  ///
  /// Note that identifying a user reloads feature flags, which issues a
  /// `/flags` request even when [PostHogConfig.preloadFeatureFlags] is `false`.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().identify(
  ///   userId: emailController.text,
  ///   userProperties: {"name": "Peter Griffin", "email": "peter@familyguy.com"},
  ///   userPropertiesSetOnce: {"date_of_first_log_in": "2024-03-01"}
  /// );
  /// ```
  Future<void> identify({
    required String userId,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) =>
      _posthog.identify(
        userId: userId,
        userProperties: userProperties,
        userPropertiesSetOnce: userPropertiesSetOnce,
        options: options,
      );

  /// Sets person properties for the current user without requiring identify.
  ///
  /// This method sends person property updates without changing the current
  /// distinct ID.
  ///
  /// The optional [userPropertiesToSet] values are set with `$set` and overwrite
  /// existing values.
  ///
  /// The optional [userPropertiesToSetOnce] values are set with `$set_once` and
  /// do not overwrite existing values.
  ///
  /// The optional [options] tell PostHog how to process the `$set` event this
  /// call sends, as described on [capture].
  ///
  /// Returns a [Future] that completes when the update has been queued.
  /// If both property maps are null or empty, no event is queued.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().setPersonProperties(
  ///   userPropertiesToSet: {"name": "John Doe", "email": "john@example.com"},
  ///   userPropertiesToSetOnce: {"date_of_first_login": "2024-03-01"}
  /// );
  /// ```
  Future<void> setPersonProperties({
    Map<String, Object>? userPropertiesToSet,
    Map<String, Object>? userPropertiesToSetOnce,
    Map<String, Object?>? options,
  }) =>
      _posthog.setPersonProperties(
        userPropertiesToSet: userPropertiesToSet,
        userPropertiesToSetOnce: userPropertiesToSetOnce,
        options: options,
      );

  /// Captures a custom event.
  ///
  /// Docs: https://posthog.com/docs/product-analytics/user-properties
  ///
  /// We recommend using an `[object] [verb]` format for [eventName], where the
  /// object is the entity that the behavior relates to and the verb is the
  /// behavior itself. For example: `project created`, `user signed up`, or
  /// `invite sent`.
  ///
  /// The optional [properties] are event properties.
  ///
  /// The optional [userProperties] are person properties set with `$set`.
  ///
  /// The optional [userPropertiesSetOnce] are person properties set with
  /// `$set_once`.
  ///
  /// The optional [options] tell PostHog how to process this event and are
  /// sent apart from its properties. Known keys:
  /// - `process_person_profile` (`bool`): whether PostHog creates or updates a
  ///   person profile for this event.
  /// - `cookieless_mode` (`bool`): whether PostHog processes this event in
  ///   cookieless mode.
  /// - `disable_skew_correction` (`bool`): whether PostHog keeps the event
  ///   timestamp as sent instead of correcting it for device clock skew.
  /// - `product_tour_id` (`String`): the product tour the event belongs to.
  ///
  /// These replace the `$process_person_profile`, `$cookieless_mode`,
  /// `$ignore_sent_at` and `$product_tour_id` properties, and an option wins
  /// over its property. A null value means unset. [PostHogConfig.beforeSend]
  /// can change them through [PostHogEvent.options].
  ///
  /// On iOS, macOS, Android, Windows and Linux, other keys are sent
  /// unchanged. On web, the known keys are sent as their legacy properties
  /// and other keys are dropped. On web, posthog-js sets
  /// `$process_person_profile` itself, so `process_person_profile` has no
  /// effect there, and the options of [identify], [setPersonProperties],
  /// [alias] and [group] are dropped because posthog-js sends those events
  /// without event properties.
  ///
  /// Returns a [Future] that completes when the event has been queued.
  ///
  /// On Android and Apple platforms, events captured offline are queued in
  /// device file storage and sent when the device is online. Queued events
  /// survive app restarts and are sent after restart when the device is online.
  /// [PostHogConfig.maxQueueSize] limits the queue. When full, it drops the
  /// oldest event first.
  ///
  /// **Example**
  /// ```dart
  ///   await Posthog().capture(
  ///    eventName: 'user_signed_up',
  ///    properties: {
  ///      'login_type': 'email',
  ///      'is_free_trial': true
  ///    }
  ///   );
  /// ```
  Future<void> capture({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    return _posthog.capture(
      eventName: eventName,
      properties: _withCurrentScreen(properties),
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
      options: options,
    );
  }

  /// Captures an AI observability event, such as `$ai_generation`,
  /// `$ai_span`, `$ai_trace` or `$ai_embedding`, and sends it to PostHog's AI
  /// endpoint, which accepts much larger events than [capture].
  ///
  /// Takes the same arguments as [capture] and goes through the same
  /// [PostHogConfig.beforeSend] callbacks. The event is queued separately from
  /// other events and sent unchanged: the SDK doesn't redact or truncate
  /// prompts, outputs or media. On Windows and Linux, an event too large for
  /// PostHog is the exception: it is sent without its content. On iOS, macOS
  /// and Android the native SDK drops it instead (see
  /// [PostHogConfig.captureAiMaxEventBytes]). PostHog drops an event sent
  /// here whose name doesn't start with `$ai_`. [capture] never sends events
  /// here, even ones named `$ai_*`.
  ///
  /// Returns the event's UUID once the SDK has admitted it to the AI queue.
  /// `null` means the event was not admitted and will not be sent:
  /// - a [PostHogConfig.beforeSend] callback dropped it,
  /// - it is over the size limit, and on Windows and Linux still over it
  ///   without its content (see [PostHogConfig.captureAiMaxEventBytes]),
  /// - the SDK is disabled, not set up or opted out, or
  /// - the platform is web (see below).
  ///
  /// **Platforms:** supported on iOS, macOS, Android, Windows and Linux. On
  /// web, `captureAi` is a no-op: it sends nothing, logs a debug message and
  /// returns `null`.
  ///
  /// **Example**
  /// ```dart
  ///   await Posthog().captureAi(
  ///     eventName: r'$ai_generation',
  ///     properties: {
  ///       r'$ai_trace_id': traceId,
  ///       r'$ai_model': 'gpt-4o',
  ///       r'$ai_provider': 'openai',
  ///     },
  ///   );
  /// ```
  Future<String?> captureAi({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    return _posthog.captureAi(
      eventName: eventName,
      properties: _withCurrentScreen(properties),
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
      options: options,
    );
  }

  Map<String, Object>? _withCurrentScreen(Map<String, Object>? properties) {
    final propertiesCopy = properties == null ? null : {...properties};

    final currentScreen = _currentScreen;
    if (propertiesCopy != null &&
        !propertiesCopy.containsKey('\$screen_name') &&
        currentScreen != null) {
      propertiesCopy['\$screen_name'] = currentScreen;
    }
    return propertiesCopy;
  }

  /// Captures a screen view event.
  ///
  /// The [screenName] is the screen title or route name.
  ///
  /// The optional [properties] are additional screen event properties.
  ///
  /// The optional [options] tell PostHog how to process the `$screen` event, as described on [capture].
  ///
  /// Returns a [Future] that completes when the screen event has been queued.
  Future<void> screen({
    required String screenName,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) {
    _currentScreen = screenName;
    return _posthog.screen(
      screenName: screenName,
      properties: properties,
      options: options,
    );
  }

  /// Captures a structured log record.
  ///
  /// Docs: https://posthog.com/docs/logs
  ///
  /// `captureLog` is not gated by remote config.
  ///
  /// The [body] is the log message. A blank body is dropped before
  /// [PostHogLogsConfig.beforeSend] runs.
  ///
  /// The optional [level] is the severity, defaulting to
  /// [PostHogLogSeverity.info].
  ///
  /// The optional [attributes] are per-record attributes (e.g. request id,
  /// duration). Values must be supported by the platform channel serializer.
  ///
  /// The optional [traceId], [spanId], and [traceFlags] are W3C distributed
  /// tracing fields used to correlate a log with a trace. [traceId] is a
  /// 32-character lowercase hex string, [spanId] is 16 characters, and
  /// [traceFlags] is a bitfield whose bit 0 is the `sampled` flag (an explicit
  /// `0` is emitted; `null` omits the field). They pass through unchanged and
  /// are not visible to [PostHogLogsConfig.beforeSend].
  ///
  /// Auto-captured context (distinct id, session id, screen name, app state,
  /// active feature flags) is added by the native SDK.
  ///
  /// Records are passed through [PostHogLogsConfig.beforeSend] before being
  /// forwarded to the native SDK; a callback may modify or drop them.
  ///
  /// Returns a [Future] that completes when the record has been forwarded.
  ///
  /// **Windows/Linux:** not supported.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().captureLog(
  ///   body: 'checkout completed',
  ///   level: PostHogLogSeverity.info,
  ///   attributes: {'order_id': 'ord_789'},
  /// );
  /// ```
  Future<void> captureLog({
    required String body,
    PostHogLogSeverity level = PostHogLogSeverity.info,
    Map<String, Object>? attributes,
    String? traceId,
    String? spanId,
    int? traceFlags,
  }) async {
    if (body.trim().isEmpty) {
      return;
    }

    var record = PostHogLogRecord(
      body: body,
      level: level,
      attributes: attributes == null ? null : {...attributes},
    );

    final callbacks =
        _config?.logsConfig.beforeSend ?? const <BeforeSendLogCallback>[];
    for (final callback in callbacks) {
      try {
        final result = callback(record);
        if (result == null) {
          debugPrint('[PostHog] Log dropped by beforeSend');
          return;
        }
        record = result;
      } catch (e) {
        debugPrint('[PostHog] beforeSend threw, dropping log: $e');
        return;
      }
    }

    // A beforeSend callback may have blanked the body, which drops the record.
    if (record.body.trim().isEmpty) {
      return;
    }

    return _posthog.captureLog(
      body: record.body,
      level: record.level,
      attributes: record.attributes,
      traceId: traceId,
      spanId: spanId,
      traceFlags: traceFlags,
    );
  }

  PostHogLogger? _logger;

  /// Per-level logger facade for capturing structured logs.
  ///
  /// Each helper delegates to [captureLog] with the matching severity. Built
  /// once on first access and cached.
  ///
  /// **Example:**
  /// ```dart
  /// Posthog().logger.info('user signed in', {'method': 'google'});
  /// Posthog().logger.error('payment failed', {'error_code': 'E001'});
  /// ```
  PostHogLogger get logger => _logger ??= PostHogLogger(
        (body, level, attributes) =>
            captureLog(body: body, level: level, attributes: attributes),
      );

  /// Creates an alias for the current user.
  ///
  /// Docs:
  /// https://posthog.com/docs/product-analytics/identify#alias-assigning-multiple-distinct-ids-to-the-same-user
  ///
  /// The [alias] is the additional distinct ID to associate with the user.
  ///
  /// The optional [options] tell PostHog how to process the `$create_alias`
  /// event, as described on [capture].
  ///
  /// Returns a [Future] that completes when the alias call has been queued.
  Future<void> alias({required String alias, Map<String, Object?>? options}) =>
      _posthog.alias(alias: alias, options: options);

  /// Returns the registered `distinctId` property.
  ///
  /// Returns an empty string if the platform cannot provide a distinct ID.
  Future<String> getDistinctId() => _posthog.getDistinctId();

  /// Resets all cached properties including the `distinctId`.
  ///
  /// The SDK will behave as if it has been [setup] for the first time.
  ///
  /// Returns a [Future] that completes when the reset request has been queued.
  Future<void> reset() async {
    // Bumped before the platform call because native rotates inside that round
    // trip.
    PostHogInternalEvents.requestReplaySessionReset();
    final syncMirror = _shouldSyncMirrorInFacade;
    final opSeq =
        syncMirror ? PostHogNetworkCaptureState.instance.onReset() : null;
    FeatureFlagsListeners.instance.clear();
    try {
      await _posthog.reset();
    } finally {
      if (syncMirror && opSeq != null) {
        PostHogNetworkCaptureState.instance.onResetSettled(opSeq: opSeq);
      }
    }
  }

  /// Opts the current user out of data collection.
  ///
  /// Also stops session replay and uninstalls Flutter error autocapture.
  ///
  /// Returns a [Future] that completes when the opt-out request has been queued.
  Future<void> optOut() async {
    final syncMirror = _shouldSyncMirrorInFacade;
    final opSeq =
        syncMirror ? PostHogNetworkCaptureState.instance.onOptOut() : null;
    // Uninstall Flutter-specific integrations when opting out
    _uninstallFlutterIntegrations();
    // Skipped on web: posthog-js drops replay while opted out, and restarting
    // it on optIn would override a replay disabled in posthog.init.
    if (!kIsWeb && PostHogInternalEvents.sessionRecordingActive.value) {
      _restartSessionReplayOnEnable = true;
      PostHogInternalEvents.sessionRecordingActive.value = false;
    }

    // Native opt-out stops replay itself. A native stopSessionRecording() here
    // would record that the app stopped replay, so native opt-in would not
    // restart it.
    try {
      await _posthog.optOut();
    } finally {
      if (syncMirror && opSeq != null) {
        PostHogNetworkCaptureState.instance.onOptOutSettled(opSeq: opSeq);
      }
    }
  }

  /// Opts the current user back in to data collection.
  ///
  /// Reinstalls Flutter error autocapture. If [optOut] stopped session replay,
  /// this starts a new recording.
  ///
  /// Returns a [Future] that completes when the opt-in request has been queued.
  Future<void> optIn() async {
    if (_shouldSyncMirrorInFacade) {
      PostHogNetworkCaptureState.instance.onOptIn();
    }
    final config = _config;
    if (config != null) {
      _installFlutterIntegrations(config);
    }

    await _posthog.optIn();
    final restartReplay = _restartSessionReplayOnEnable;
    _restartSessionReplayOnEnable = false;
    if (restartReplay) {
      PostHogInternalEvents.requestReplaySessionReset();
      PostHogInternalEvents.sessionRecordingActive.value = true;
    }
  }

  /// Returns whether the current user has opted out of data collection.
  Future<bool> isOptOut() => _posthog.isOptOut();

  /// Enables or disables verbose logs about the inner workings of the SDK.
  ///
  /// Set [enabled] to `true` to enable debug logs, or `false` to disable them.
  ///
  /// Returns a [Future] that completes when the debug setting has been applied.
  Future<void> debug(bool enabled) => _posthog.debug(enabled);

  /// Registers a super property sent with all following events.
  ///
  /// The property remains active until [unregister] is called with the same
  /// [key]. The [value] must be supported by the platform channel serializer.
  ///
  /// Returns a [Future] that completes when the property has been registered.
  Future<void> register(String key, Object value) =>
      _posthog.register(key, value);

  /// Unregisters a previously registered super property.
  ///
  /// The [key] identifies the property to stop sending with future events.
  ///
  /// Returns a [Future] that completes when the property has been removed.
  Future<void> unregister(String key) => _posthog.unregister(key);

  /// Registers capture options sent with all following events, such as
  /// `cookieless_mode` or `disable_skew_correction`. See [capture] for the
  /// known keys.
  ///
  /// An event's own `options` win over registered ones key by key. On iOS,
  /// macOS, Android, Windows and Linux, [PostHogConfig.beforeSend] callbacks
  /// see and can change the result. New values overwrite registered ones for
  /// the same keys. They persist across
  /// app restarts until [unregisterOptions] removes them or [reset] clears
  /// them. A `null` value is ignored.
  ///
  /// Use this instead of registering a legacy option property such as
  /// `$cookieless_mode`.
  ///
  /// On web, posthog-js has no options: known keys are registered as their
  /// legacy properties, with the limits described on [capture], and other
  /// keys are dropped. posthog-js adds them to every event it sends, including
  /// the ones it captures itself, after [PostHogConfig.beforeSend] runs, so
  /// the callbacks don't see them, as for properties added with [register].
  ///
  /// ```dart
  /// await Posthog().registerOptions({'cookieless_mode': true});
  /// ```
  ///
  /// Returns a [Future] that completes when the options have been registered.
  Future<void> registerOptions(Map<String, Object?> options) =>
      _posthog.registerOptions(options);

  /// Removes an option registered with [registerOptions]. Events captured
  /// afterwards no longer get it, unless they pass it in their own `options`.
  ///
  /// ```dart
  /// await Posthog().unregisterOptions('cookieless_mode');
  /// ```
  ///
  /// Returns a [Future] that completes when the option has been removed.
  Future<void> unregisterOptions(String key) => _posthog.unregisterOptions(key);

  /// Sets the `$app_language` property: the language your app displays, sent
  /// with every event.
  ///
  /// Default: [PosthogObserver] reports the locale your `MaterialApp` resolved
  /// each time a route changes, which is `en-US` if you declare no
  /// `supportedLocales`. Call this if you don't use the observer, translate
  /// outside `Localizations`, or want to report a different value.
  ///
  /// Your value wins over the observer's and survives [reset]. It's kept in
  /// memory, so call it again on the next launch. Compare `$locale`, which is
  /// the device language, or on iOS and macOS a language picked for the app in
  /// Settings.
  ///
  /// The [language] is a BCP 47 tag, such as `de` or `pt-BR`. Pass `null` to go
  /// back to the observer's value.
  ///
  /// Not sent on web yet, because posthog-js doesn't support `$app_language`.
  /// To send it there now, use [register].
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().setAppLanguage('de');
  /// ```
  Future<void> setAppLanguage(String? language) async {
    final normalized = language?.trim().replaceAll('_', '-');
    _appLanguageFromApp = normalized?.isEmpty == true ? null : normalized;
    await _syncAppLanguage();
  }

  /// For internal use only. Called by [PosthogObserver] as routes change.
  @internal
  Future<void> reportResolvedAppLanguage(String? language) async {
    _resolvedAppLanguage = language;
    await _syncAppLanguage();
  }

  Future<void> _syncAppLanguage() async {
    final language = _appLanguageFromApp ?? _resolvedAppLanguage;
    if (language != _sentAppLanguage) {
      _sentAppLanguage = language;
      await _posthog.setAppLanguage(language);
    }
  }

  /// Returns whether a boolean feature flag is enabled.
  ///
  /// Docs: https://posthog.com/docs/feature-flags and
  /// https://posthog.com/docs/experiments
  ///
  /// The [key] is the feature flag key.
  ///
  /// [sendFeatureFlagEvent] controls whether this call captures the
  /// `$feature_flag_called` event. Defaults to `null`, which follows
  /// [PostHogConfig.sendFeatureFlagEvent]. Pass `false` to skip the event for
  /// this call, or `true` to capture it even when the config turns it off.
  ///
  /// [defaultValue] is what this call returns when the flag has no value.
  /// Defaults to `null`, which returns `false`. A flag has no value when flags
  /// have not loaded yet, the flags request failed, or no flag has this key. A
  /// flag that has a value always wins, including `false` and variants, and
  /// `$feature_flag_called` never reports [defaultValue] as the flag's value.
  ///
  /// Returns `false` when the flag is disabled or set to an empty variant, and
  /// `true` when it is enabled or set to a non-empty variant.
  ///
  /// **Example:**
  /// ```dart
  /// if (await Posthog().isFeatureEnabled('new-checkout',
  ///     sendFeatureFlagEvent: false)) {
  ///   // show the new checkout without recording a flag exposure
  /// }
  ///
  /// // Keep the feature on until the flag says otherwise.
  /// final showCheckout =
  ///     await Posthog().isFeatureEnabled('new-checkout', defaultValue: true);
  /// ```
  Future<bool> isFeatureEnabled(String key,
          {bool? sendFeatureFlagEvent, bool? defaultValue}) =>
      _posthog.isFeatureEnabled(key,
          sendFeatureFlagEvent: sendFeatureFlagEvent,
          defaultValue: defaultValue);

  /// Reloads feature flags for the current user.
  ///
  /// Returns a [Future] that completes when the reload finishes, with the
  /// enabled flags and whether loading failed. When it failed,
  /// [PostHogFeatureFlagsLoaded.errorsLoading] is `true` and the flags are the
  /// last known values.
  ///
  /// **Flutter web:** with posthog-js 1.438.2 or later, completes once this
  /// reload's request settles; if posthog-js skips it (flags disabled,
  /// reloading paused, or after repeated network failures), it completes right
  /// away with the current flags and `errorsLoading: true`. Older posthog-js
  /// completes with the next flags it reports, and when it skips the request,
  /// with `errorsLoading: true` once every request attempt posthog-js may
  /// make could have timed out: `feature_flag_request_max_retries + 2` times
  /// its `feature_flag_request_timeout_ms`, plus 500 ms per retry (9.5 s with
  /// the defaults; right away when flags are disabled).
  ///
  /// **Example:**
  /// ```dart
  /// final loaded = await Posthog().reloadFeatureFlags();
  /// if (!loaded.errorsLoading && loaded.flags.contains('new-checkout')) {
  ///   // The flag is enabled.
  /// }
  /// ```
  Future<PostHogFeatureFlagsLoaded> reloadFeatureFlags() =>
      _posthog.reloadFeatureFlags();

  /// Registers a [callback] that's invoked whenever feature flags are loaded
  /// or updated.
  ///
  /// It's invoked after the SDK loads flags at startup (including from
  /// bootstrap values), after [reloadFeatureFlags], and after calls that
  /// reload flags such as [identify], [group] or [reset]. If a load fails,
  /// [PostHogFeatureFlagsLoaded.errorsLoading] is `true` and the values are
  /// the last known flags. If flags have already loaded when you register,
  /// it's also invoked with the current values shortly afterwards.
  ///
  /// You can register before [setup], even before
  /// `WidgetsFlutterBinding.ensureInitialized()`, and the callback stays
  /// registered across [close] and [setup]. Treat each invocation as "flags may have
  /// changed", not as an exactly-once event.
  ///
  /// Returns a subscription; call
  /// [PostHogFeatureFlagsSubscription.unsubscribe] to stop receiving updates.
  ///
  /// **Example:**
  /// ```dart
  /// final subscription = Posthog().onFeatureFlags((loaded) {
  ///   if (loaded.variants['new-checkout'] == 'test') {
  ///     // Show the test variant.
  ///   }
  /// });
  ///
  /// // Later, stop listening.
  /// subscription.unsubscribe();
  /// ```
  PostHogFeatureFlagsSubscription onFeatureFlags(
      OnFeatureFlagsCallback callback) {
    // Creating the platform installs the channel handler native loads arrive
    // on. With native auto-init this can be the app's only Dart SDK call.
    _posthog;
    return FeatureFlagsListeners.instance.add(callback);
  }

  /// Sets person properties that are used only for feature flag evaluation.
  ///
  /// Docs: https://posthog.com/docs/feature-flags
  ///
  /// Unlike [setPersonProperties], this does **not** enqueue a `$set` event. The
  /// properties are sent inline with the next feature flag evaluation request,
  /// so flags that target these properties can be evaluated immediately without
  /// waiting for the `$set` event to be ingested into the person store.
  ///
  /// The [userProperties] are merged with any previously set values; matching
  /// keys are overwritten. If [userProperties] is empty, this is a no-op.
  ///
  /// Set [reloadFeatureFlags] to `false` to skip reloading flags after updating
  /// the properties (defaults to `true`). When `true`, the returned [Future]
  /// awaits the reload before completing, so the next [getFeatureFlag] /
  /// [getFeatureFlagResult] reflects the updated properties. On web, see
  /// [Posthog.reloadFeatureFlags] for which posthog-js versions wait for it.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().setPersonPropertiesForFlags({
  ///   "storefront_country": "US",
  ///   "superwall_demand_score": 88,
  /// });
  /// final result = await Posthog().getFeatureFlagResult("my_flag");
  /// ```
  Future<void> setPersonPropertiesForFlags(
    Map<String, Object> userProperties, {
    bool reloadFeatureFlags = true,
  }) async {
    if (userProperties.isEmpty) {
      return;
    }
    await _posthog.setPersonPropertiesForFlags(userProperties);
    if (reloadFeatureFlags) {
      await this.reloadFeatureFlags();
    }
  }

  /// Clears all person properties that were set for feature flag evaluation via
  /// [setPersonPropertiesForFlags].
  ///
  /// Set [reloadFeatureFlags] to `false` to skip reloading flags after clearing
  /// the properties (defaults to `true`). When `true`, the returned [Future]
  /// awaits the reload before completing. On web, see
  /// [Posthog.reloadFeatureFlags] for which posthog-js versions wait for it.
  Future<void> resetPersonPropertiesForFlags({
    bool reloadFeatureFlags = true,
  }) async {
    await _posthog.resetPersonPropertiesForFlags();
    if (reloadFeatureFlags) {
      await this.reloadFeatureFlags();
    }
  }

  /// Sets properties for a specific [groupType] that are used only for feature
  /// flag evaluation.
  ///
  /// The properties are sent inline with the next feature flag evaluation
  /// request, so flags that target group properties can be evaluated without
  /// waiting for ingestion.
  ///
  /// The [groupProperties] are merged with any previously set values for the
  /// same [groupType]; matching keys are overwritten. If [groupProperties] is
  /// empty, this is a no-op.
  ///
  /// Set [reloadFeatureFlags] to `false` to skip reloading flags after updating
  /// the properties (defaults to `true`). When `true`, the returned [Future]
  /// awaits the reload before completing. On web, see
  /// [Posthog.reloadFeatureFlags] for which posthog-js versions wait for it.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().setGroupPropertiesForFlags(
  ///   "organization",
  ///   {"name": "ACME Corp", "is_enterprise": true},
  /// );
  /// ```
  Future<void> setGroupPropertiesForFlags(
    String groupType,
    Map<String, Object> groupProperties, {
    bool reloadFeatureFlags = true,
  }) async {
    if (groupProperties.isEmpty) {
      return;
    }
    await _posthog.setGroupPropertiesForFlags(groupType, groupProperties);
    if (reloadFeatureFlags) {
      await this.reloadFeatureFlags();
    }
  }

  /// Clears group properties that were set for feature flag evaluation via
  /// [setGroupPropertiesForFlags].
  ///
  /// If [groupType] is provided, only properties for that group type are
  /// cleared; otherwise all group properties are cleared.
  ///
  /// Set [reloadFeatureFlags] to `false` to skip reloading flags after clearing
  /// the properties (defaults to `true`). When `true`, the returned [Future]
  /// awaits the reload before completing. On web, see
  /// [Posthog.reloadFeatureFlags] for which posthog-js versions wait for it.
  Future<void> resetGroupPropertiesForFlags({
    String? groupType,
    bool reloadFeatureFlags = true,
  }) async {
    await _posthog.resetGroupPropertiesForFlags(groupType: groupType);
    if (reloadFeatureFlags) {
      await this.reloadFeatureFlags();
    }
  }

  /// Associates the current user with a group.
  ///
  /// Docs: https://posthog.com/docs/product-analytics/group-analytics
  ///
  /// The [groupType] is the group type, such as `company`.
  ///
  /// The [groupKey] is the unique key for the group.
  ///
  /// The optional [groupProperties] are group properties set with `$group_set`.
  ///
  /// The optional [options] tell PostHog how to process the `$groupidentify`
  /// event, as described on [capture].
  ///
  /// Returns a [Future] that completes when the group call has been queued.
  ///
  /// Note that setting a group reloads feature flags, which issues a `/flags`
  /// request even when [PostHogConfig.preloadFeatureFlags] is `false`.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().group(
  ///  groupType: "company",
  ///  groupKey: "company_id_in_your_db",
  ///  groupProperties: {
  ///    "name": "ACME Corp"
  /// });
  /// ```
  Future<void> group({
    required String groupType,
    required String groupKey,
    Map<String, Object>? groupProperties,
    Map<String, Object?>? options,
  }) =>
      _posthog.group(
        groupType: groupType,
        groupKey: groupKey,
        groupProperties: groupProperties,
        options: options,
      );

  /// Registers this device's push token or Firebase Installation ID (FID) so
  /// PostHog Workflows can target it.
  ///
  /// Both platforms register automatically at startup when
  /// [PostHogConfig.capturePushNotificationSubscriptions] is enabled, so the
  /// main reason to call this is a later Firebase registration or token refresh,
  /// which that startup fetch cannot see.
  ///
  /// [appId] identifies the app the identifier belongs to: the Firebase
  /// `project_id` for an FCM token or FID, the APNs bundle id for an APNs token.
  /// It tells PostHog which provider to deliver through — the platform is
  /// only recorded alongside it. Leave it `null` and iOS falls back to the
  /// bundle id while Android falls back to the default `FirebaseApp`'s project
  /// id, so pass it explicitly if your app does not use Firebase or registers
  /// for a non-default Firebase project. Android cannot register without one
  /// and reports the skip as a `PlatformException`, logged in debug builds.
  ///
  /// **The default is APNs on iOS and FCM on Android**, matching what
  /// [PostHogConfig.capturePushNotificationSubscriptions] registers on its own.
  /// On Android, enabling `firebase_messaging_installation_id_enabled` in the
  /// app's manifest switches automatic registration to FIDs. Pass the FID to
  /// this method unchanged; no identifier type parameter is needed.
  ///
  /// With `firebase_messaging` 17+, enable that manifest flag and forward
  /// `onRegistered` after [setup] completes, then register with Firebase:
  ///
  /// ```dart
  /// if (Platform.isAndroid) {
  ///   FirebaseMessaging.instance.onRegistered.listen(
  ///     (fid) => Posthog().registerPushNotificationToken(fid),
  ///   );
  ///   await FirebaseMessaging.instance.register();
  /// }
  /// ```
  ///
  /// On Android, explicit calls refresh the subscription even when the FID
  /// hasn't changed; automatic startup registration still deduplicates it.
  /// For older `firebase_messaging` versions, forward `onTokenRefresh` instead
  /// and leave FID mode disabled. Neither Firebase callback should be forwarded
  /// unguarded on iOS: pairing a Firebase identifier with the default APNs
  /// bundle id causes delivery to fail.
  ///
  /// **Using FCM on both platforms** is supported — pass the Firebase
  /// `project_id` as [appId] on iOS too — but you must set
  /// [PostHogConfig.capturePushNotificationSubscriptions] to `false` first.
  /// PostHog stores one subscription per app id, so leaving automatic
  /// registration on gives an iOS device two: an APNs one under the bundle id
  /// and an FCM one under the project id. A Workflow configured with both
  /// integrations then delivers to that device twice, and
  /// [unregisterPushNotificationToken] only clears the most recently registered
  /// of the two.
  ///
  /// Registration also fails server-side if your PostHog project has no
  /// Firebase or APNs integration configured for [appId].
  ///
  /// Call this only after [setup] has completed: the native SDKs silently drop
  /// a token registered before they are initialized, and this method still
  /// completes without an error.
  ///
  /// Not supported on Flutter web, macOS, Windows or Linux.
  Future<void> registerPushNotificationToken(
    String deviceToken, {
    String? appId,
  }) =>
      _posthog.registerPushNotificationToken(deviceToken, appId: appId);

  /// Unregisters this device's push token so Workflows stop targeting it — for
  /// example from your logout flow.
  ///
  /// The intent is durable: if the request fails or the device is offline, the
  /// native SDK retries it on the next flush or app launch. [reset] already
  /// moves a registered token to the new anonymous identity on its own, so this
  /// is only needed when you manage subscriptions yourself.
  ///
  /// Not supported on Flutter web, macOS, Windows or Linux.
  Future<void> unregisterPushNotificationToken() =>
      _posthog.unregisterPushNotificationToken();

  /// Captures `$push_notification_opened` when a user opens a push
  /// notification.
  ///
  /// Call this only for opens [PostHogConfig.capturePushNotificationOpened]
  /// cannot see itself — local notifications on either platform, notifications
  /// you display yourself from a foreground message, and push delivered outside
  /// FCM on Android. That doc has the full coverage matrix.
  ///
  /// Do not wire this to `FirebaseMessaging.onMessageOpenedApp` or
  /// `getInitialMessage()`: the SDK already captures those taps. On both
  /// platforms a second report of a PostHog-sent notification within 5 minutes
  /// of the first is skipped; an open of a push PostHog did not send carries
  /// nothing to match on, so it is counted twice.
  ///
  /// That dedupe also means a manual call cannot enrich an automatic capture.
  /// The Android tray intent carries no notification text, so its automatic
  /// event has no `$notification_title` or `$notification_body`, and
  /// re-reporting the tap with them is skipped rather than merged.
  ///
  /// ```dart
  /// // A notification you built and displayed yourself.
  /// Posthog().capturePushNotificationOpened(
  ///   title: 'Your order shipped',
  ///   body: 'Track it in the app',
  ///   payload: {'order_id': '1234'},
  /// );
  /// ```
  ///
  /// The event is built natively, so [PostHogConfig.beforeSend] callbacks do
  /// not run on it — redact anything sensitive before passing it here.
  ///
  /// Keys of [payload]'s `posthog` entry become `$notification_<key>`
  /// properties; it is decoded natively whether it arrives as a map or as a
  /// JSON string. Leave [action] `null` for a plain tap — only action-button
  /// taps carry an identifier.
  ///
  /// [subtitle] is iOS only and ignored on Android, which has no such field.
  ///
  /// Not supported on Flutter web, Windows or Linux.
  Future<void> capturePushNotificationOpened({
    String? title,
    String? subtitle,
    String? body,
    Map<String, Object?>? payload,
    String? action,
  }) =>
      _posthog.capturePushNotificationOpened(
        title: title,
        subtitle: subtitle,
        body: body,
        payload: payload,
        action: action,
      );

  /// Returns the feature flag value for [key].
  ///
  /// Returns `null` if the flag does not exist or cannot be loaded. For boolean
  /// flags, returns `true` or `false`. For multivariate flags, returns the
  /// variant key.
  ///
  /// [sendFeatureFlagEvent] controls whether this call captures the
  /// `$feature_flag_called` event. Defaults to `null`, which follows
  /// [PostHogConfig.sendFeatureFlagEvent]. Pass `false` to skip the event for
  /// this call, or `true` to capture it even when the config turns it off.
  ///
  /// **Example:**
  /// ```dart
  /// final variant = await Posthog().getFeatureFlag('button-color',
  ///     sendFeatureFlagEvent: false);
  /// if (variant == 'red') {
  ///   // show the red button without recording a flag exposure
  /// }
  /// ```
  Future<Object?> getFeatureFlag(String key, {bool? sendFeatureFlagEvent}) =>
      _posthog.getFeatureFlag(
          key: key, sendFeatureFlagEvent: sendFeatureFlagEvent);

  /// Returns the full feature flag result for [key], including value and
  /// payload.
  ///
  /// This is the canonical method for getting feature flag data.
  /// Returns `null` if the flag does not exist or cannot be loaded.
  ///
  /// [sendFeatureFlagEvent] controls whether this call captures the
  /// `$feature_flag_called` event. Defaults to `null`, which follows
  /// [PostHogConfig.sendFeatureFlagEvent]. Pass `false` when you only need the
  /// payload, or `true` to capture the event even when the config turns it off.
  ///
  /// **Example:**
  /// ```dart
  /// final result = await Posthog().getFeatureFlagResult('my-flag');
  /// if (result != null && result.enabled) {
  ///   final variant = result.variant; // For multivariate flags
  ///   final payload = result.payload; // Associated payload data
  /// }
  /// ```
  Future<PostHogFeatureFlagResult?> getFeatureFlagResult(
    String key, {
    bool? sendFeatureFlagEvent,
  }) =>
      _posthog.getFeatureFlagResult(
          key: key, sendFeatureFlagEvent: sendFeatureFlagEvent);

  /// Returns the results of all currently loaded feature flags.
  ///
  /// Each [PostHogFeatureFlagResult] carries the flag's key, enabled state,
  /// variant (for multivariate flags), and payload. This reads the flags from
  /// the last load without a network request; call [reloadFeatureFlags] first
  /// to refresh them. Unlike [getFeatureFlag], it never captures the
  /// `$feature_flag_called` event.
  ///
  /// Returns `null` when no flags have been loaded yet or the SDK is disabled.
  /// On web, posthog-js returns an empty list before flags load, and this
  /// returns `null` when the loaded posthog-js predates `getAllFeatureFlags`
  /// (1.395.0).
  ///
  /// **Example:**
  /// ```dart
  /// final flags = await Posthog().getAllFeatureFlags() ?? [];
  /// for (final flag in flags) {
  ///   print('${flag.key}: ${flag.variant ?? flag.enabled}');
  /// }
  /// ```
  Future<List<PostHogFeatureFlagResult>?> getAllFeatureFlags() =>
      _posthog.getAllFeatureFlags();

  /// Captures a `$feature_view` event when the user sees the feature behind
  /// the feature flag [flag].
  ///
  /// The event carries `feature_flag` and, for multivariate flags,
  /// `feature_flag_variant`, and sets the person property
  /// `$feature_view/<flag>` to the variant.
  ///
  /// [flagVariant] defaults to `null`, which uses the flag's current value
  /// without capturing `$feature_flag_called`. When the flag has no value
  /// (not loaded or unknown), Android falls back to `true`, while iOS, macOS,
  /// web, Windows, and Linux skip the event.
  ///
  /// **Example:**
  /// ```dart
  /// await Posthog().captureFeatureView('new-checkout');
  /// await Posthog().captureFeatureView('button-color', flagVariant: 'red');
  /// ```
  Future<void> captureFeatureView(String flag, {String? flagVariant}) =>
      _posthog.captureFeatureView(flag: flag, flagVariant: flagVariant);

  /// Captures a `$feature_interaction` event when the user interacts with the
  /// feature behind the feature flag [flag].
  ///
  /// The event carries `feature_flag` and, for multivariate flags,
  /// `feature_flag_variant`, and sets the person property
  /// `$feature_interaction/<flag>` to the variant.
  ///
  /// [flagVariant] defaults to `null`, which uses the flag's current value
  /// without capturing `$feature_flag_called`. When the flag has no value
  /// (not loaded or unknown), Android falls back to `true`, while iOS, macOS,
  /// web, Windows, and Linux skip the event.
  ///
  /// **Example:**
  /// ```dart
  /// ElevatedButton(
  ///   onPressed: () => Posthog().captureFeatureInteraction('new-checkout'),
  ///   child: const Text('Checkout'),
  /// );
  /// ```
  Future<void> captureFeatureInteraction(String flag, {String? flagVariant}) =>
      _posthog.captureFeatureInteraction(flag: flag, flagVariant: flagVariant);

  /// Flushes queued events immediately where supported by the platform.
  ///
  /// Returns a [Future] that completes when the flush request has finished.
  Future<void> flush() => _posthog.flush();

  /// Captures an exception with optional custom properties.
  ///
  /// The [error] is the error or exception to capture.
  ///
  /// The optional [stackTrace] is attached to the exception. If omitted, the
  /// current stack trace is used by the exception processor where possible.
  ///
  /// The optional [properties] are added to the `$exception` event.
  ///
  /// The optional [options] tell PostHog how to process the `$exception` event, as described on [capture].
  ///
  /// Returns a [Future] that completes when the exception event has been queued.
  Future<void> captureException({
    required Object error,
    StackTrace? stackTrace,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) =>
      _posthog.captureException(
        error: error,
        stackTrace: stackTrace,
        properties: properties,
        options: options,
      );

  /// Captures a `runZonedGuarded` error with optional custom properties.
  ///
  /// See: https://api.flutter.dev/flutter/dart-async/runZonedGuarded.html
  ///
  /// The [error] is the error or exception received by `runZonedGuarded`.
  ///
  /// The optional [stackTrace] is attached to the exception. If omitted, the
  /// current stack trace is used by the exception processor where possible.
  ///
  /// The optional [properties] are added to the `$exception` event.
  ///
  /// Returns a [Future] that completes when the exception event has been queued.
  Future<void> captureRunZonedGuardedError({
    required Object error,
    StackTrace? stackTrace,
    Map<String, Object>? properties,
  }) async {
    final wrappedError = PostHogException(
      source: error,
      mechanism: 'runZonedGuarded',
      handled: false,
    );
    await _posthog.captureException(
      error: wrappedError,
      stackTrace: stackTrace,
      properties: properties,
    );
  }

  /// Records an exception step (breadcrumb-style context record).
  ///
  /// Steps accumulate in a rolling, byte-bounded buffer and are attached to
  /// every captured `$exception` event as `$exception_steps`, giving the
  /// PostHog error-tracking UI a timeline of recent activity leading up to each
  /// error. The buffer rotates only by byte-budget eviction (see
  /// [PostHogExceptionStepsConfig.maxBytes]) and is not cleared by a capture or
  /// an identity change.
  ///
  /// The buffer is owned by the embedded native SDK, so steps also survive
  /// native fatal crashes and attach to the crash `$exception` reported on the
  /// next launch.
  ///
  /// The [message] is a short, non-empty description of what happened; an empty
  /// or whitespace-only message is ignored. The optional [properties] are
  /// additional context. The reserved keys `$message` and `$timestamp` are
  /// stripped — the SDK sets the canonical values, including a timestamp
  /// captured when the step is recorded.
  ///
  /// Recording never throws into your app and does not block the caller.
  ///
  /// **Note:**
  /// - Flutter web: forwarded to posthog-js. Steps attach to exceptions
  ///   captured by posthog-js, but not to exceptions captured via
  ///   [captureException] on web.
  /// - Windows/Linux: the buffer is kept in memory by the Dart
  ///   implementation, and no native crashes are captured on desktop.
  ///
  /// **Example:**
  /// ```dart
  /// Posthog().addExceptionStep(
  ///   'User tapped Checkout',
  ///   properties: {'screen': 'cart'},
  /// );
  /// ```
  Future<void> addExceptionStep(
    String message, {
    Map<String, Object>? properties,
  }) {
    if (message.trim().isEmpty) {
      debugPrint('[PostHog] addExceptionStep called with an empty message.');
      return Future<void>.value();
    }
    // Honor the documented no-op contract on every platform: native enforces
    // `enabled` via the config forwarded at setup, but on web `setup` doesn't
    // push it to posthog-js, so guard here too.
    if (_config?.errorTrackingConfig.exceptionSteps.enabled == false) {
      return Future<void>.value();
    }
    return _posthog.addExceptionStep(message, properties: properties);
  }

  /// Closes the PostHog SDK and cleans up resources.
  ///
  /// This is also the entry point for reconfiguring: the native SDKs ignore a
  /// repeated [setup], so changing the project token, host, or native session
  /// replay settings means calling [close] first and then [setup] again.
  ///
  /// Whatever session replay records after the next [setup] starts as a fresh
  /// recording. Whether the platform also changes the *session* here differs by
  /// platform, so do not rely on a [close]/[setup] pair rotating the session id.
  ///
  /// Returns a [Future] that completes when platform resources have been closed.
  ///
  /// **Windows/Linux:** first makes one attempt to send the queued events and
  /// waits for it for up to two seconds, and for the queue's files for up to
  /// two more. Events left unsent go out with the next [setup], or are lost
  /// when the application support directory is unavailable and state is kept
  /// in memory.
  ///
  /// **Note:** After calling `close()`, surveys will not be rendered until the
  /// SDK is re-initialized and the next navigation event occurs.
  Future<void> close() {
    _config = null;
    _currentScreen = null;
    _restartSessionReplayOnEnable = false;
    PostHogInternalEvents.sessionRecordingActive.value = false;
    if (_shouldSyncMirrorInFacade) {
      PostHogNetworkCaptureState.instance.onClose();
      PostHogNetworkCaptureQueue.instance.clear();
    }
    // Forced rather than keyed on observing a new session id, because the
    // platforms disagree on whether close() rotates the session at all — the
    // recording that follows must start clean either way.
    PostHogInternalEvents.requestReplaySessionReset();
    PosthogObserver.clearCurrentContext();
    FeatureFlagsListeners.instance.clear();

    // Uninstall Flutter integrations
    _uninstallFlutterIntegrations();

    return _posthog.close();
  }

  /// Returns the session ID if a session is active.
  ///
  /// Returns `null` when no session is active or the platform cannot provide a
  /// session ID.
  Future<String?> getSessionId() => _posthog.getSessionId();

  /// Returns the PostHog tracing headers for a request to [url], or an empty
  /// map when its host isn't in [PostHogConfig.tracingHeaders], the user is
  /// opted out, or the IDs aren't read within 100 ms.
  ///
  /// On web, the map is also empty for hosts that posthog-js's own
  /// `tracing_headers` option covers, because posthog-js adds the headers.
  ///
  /// `posthog_dio`, `posthog_http` and `PostHogHttpOverrides` call this for
  /// you. With any other HTTP client, call it for each request and set the
  /// returned headers, replacing existing values. Never throws.
  Future<Map<String, String>> getTracingHeaders(Uri url) async {
    try {
      final hosts = _config?.tracingHeaders ?? const <String>[];
      final host = url.host.toLowerCase();
      if (host.isEmpty ||
          !hosts.any((entry) => entry.trim().toLowerCase() == host)) {
        return const {};
      }
      if (_posthog.sendsTracingHeaders(url)) return const {};
      final (:distinctId, :sessionId) =
          await _posthog.getTracingIds().timeout(_tracingIdsTimeout);
      // Sending the session ID alone would hide the person from the backend,
      // so send neither.
      if (!_isHeaderValue(distinctId)) return const {};
      return {
        if (distinctId.isNotEmpty) 'X-POSTHOG-DISTINCT-ID': distinctId,
        if (sessionId != null &&
            sessionId.isNotEmpty &&
            _isHeaderValue(sessionId))
          'X-POSTHOG-SESSION-ID': sessionId,
      };
    } catch (e) {
      printIfDebug('Exception on getTracingHeaders: $e');
      return const {};
    }
  }

  // The app's request waits for the IDs, so a slow read must not hold it back.
  static const _tracingIdsTimeout = Duration(milliseconds: 100);

  // dart:io throws on header values with control or non-ASCII characters.
  static bool _isHeaderValue(String value) =>
      value.codeUnits.every((unit) => unit >= 0x20 && unit <= 0x7E);

  /// Starts session recording.
  ///
  /// This method will have no effect if PostHog is not enabled, or if session
  /// replay is disabled in your project settings.
  ///
  /// Set [resumeCurrent] to `true` (the default) to resume recording the current
  /// session. Set it to `false` to start a new session and begin recording —
  /// though a new session is not guaranteed while recording is already active,
  /// so call [stopSessionRecording] first if you need one. Either way, `false`
  /// restarts the recording even when the platform keeps the current session id.
  ///
  /// Returns a [Future] that completes when the start request has been sent.
  ///
  /// **Windows/Linux:** not supported.
  Future<void> startSessionRecording({bool resumeCurrent = true}) async {
    if (!resumeCurrent) {
      // The new recording must send its own meta event rather than inherit the
      // previous session's latch, even where the platform keeps the same id.
      PostHogInternalEvents.requestReplaySessionReset();
    }
    final syncMirror = _shouldSyncMirrorInFacade;
    final opSeq = syncMirror
        ? PostHogNetworkCaptureState.instance.onManagedStartSessionRecording()
        : null;
    await _posthog.startSessionRecording(resumeCurrent: resumeCurrent);
    if (syncMirror) {
      PostHogNetworkCaptureState.instance
          .onManagedStartSessionRecordingSettled(opSeq: opSeq);
    }
    PostHogInternalEvents.sessionRecordingActive.value = true;
  }

  /// Stops the current session recording if one is in progress.
  ///
  /// This method will have no effect if PostHog is not enabled.
  ///
  /// Returns a [Future] that completes when the stop request has been sent.
  ///
  /// **Windows/Linux:** not supported.
  Future<void> stopSessionRecording() async {
    final syncMirror = _shouldSyncMirrorInFacade;
    final opSeq = syncMirror
        ? PostHogNetworkCaptureState.instance.onManagedStopSessionRecording()
        : null;
    try {
      await _posthog.stopSessionRecording();
    } finally {
      if (syncMirror) {
        PostHogNetworkCaptureState.instance
            .onManagedStopSessionRecordingSettled(opSeq: opSeq);
      }
    }
    PostHogInternalEvents.sessionRecordingActive.value = false;
  }

  /// Returns whether session replay is currently active.
  ///
  /// Returns `false` when session replay is inactive or unsupported by the
  /// current platform.
  ///
  /// **Windows/Linux:** not supported.
  Future<bool> isSessionReplayActive() => _posthog.isSessionReplayActive();

  /// Records one network request into the session replay Network tab.
  ///
  /// Call it from a network adapter or around your own HTTP client. Pass a null
  /// [statusCode] when there was no response, and a null [transferSize] when
  /// the size is unknown. Never throws and does not block the caller.
  ///
  /// The call is dropped when:
  /// - [PostHogSessionReplayConfig.captureNetworkTelemetry] is off.
  /// - The project's "Capture network requests" replay setting is off, or has
  ///   not loaded yet on a first launch.
  /// - Session replay is not active.
  /// - The URL is not `http` or `https`, or is one of PostHog's own ingestion
  ///   endpoints on [PostHogConfig.host].
  /// - The request started before a replay stop, [reset], [optOut] or [close],
  ///   or before replay or the SDK started again after it.
  /// - [setup] is called again while the record waits to be processed or sent. A
  ///   request that starts before a repeated [setup] completes can be dropped
  ///   too.
  /// - The record has headers or a body, or
  ///   [PostHogSessionReplayConfig.maskCapturedNetworkRequest] is set, and too
  ///   many records or too many bytes of bodies already wait to be processed, or
  ///   too many bytes of headers and bodies wait to be sent.
  /// - [PostHogSessionReplayConfig.maskCapturedNetworkRequest] is set, or
  ///   replaced by a different function, while the request waits to be sent.
  /// - [PostHogSessionReplayConfig.maskCapturedNetworkRequest] is set and the SDK
  ///   does not know yet whether session replay is active.
  /// - This Flutter engine did not call [setup], and another engine called it with
  ///   [PostHogSessionReplayConfig.captureNetworkTelemetry] off or
  ///   [PostHogSessionReplayConfig.maskCapturedNetworkRequest] set.
  ///
  /// Any other request that started before replay first became active is recorded
  /// without headers and bodies.
  ///
  /// Optional [requestHeaders], [responseHeaders], [requestBody], and
  /// [responseBody] are recorded only when the matching local option
  /// ([PostHogSessionReplayConfig.captureNetworkHeaders] /
  /// [PostHogSessionReplayConfig.captureNetworkBodies]) is enabled, and session
  /// replay and the project's "Capture network requests" and "Header capture" or
  /// "Capture body" settings have all been on since [startTime].
  ///
  /// Credentials (`user:password@`, `user@`) and `#fragment` are removed from
  /// the URL. The rest is recorded as given, query string included, so strip
  /// secrets before passing it or use
  /// [PostHogSessionReplayConfig.maskCapturedNetworkRequest].
  ///
  /// **Web, Windows, Linux and macOS:** not supported, the call does nothing.
  void captureNetworkRequest({
    required Uri url,
    required String method,
    int? statusCode,
    required DateTime startTime,
    required Duration duration,
    int? transferSize,
    Map<String, String>? requestHeaders,
    Map<String, String>? responseHeaders,
    String? requestBody,
    String? responseBody,
  }) {
    try {
      _posthog.captureNetworkRequest(
        url: url,
        method: method,
        statusCode: statusCode,
        startTime: startTime,
        duration: duration,
        transferSize: transferSize,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeaders,
        requestBody: requestBody,
        responseBody: responseBody,
      );
    } catch (e) {
      printIfDebug('Exception on captureNetworkRequest: $e');
    }
  }

  Posthog._internal();
}
