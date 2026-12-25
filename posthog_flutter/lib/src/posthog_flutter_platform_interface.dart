import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'feature_flag_result.dart';
import 'feature_flags_loaded.dart';
import 'logs/posthog_log_severity.dart';
import 'posthog_config.dart';
import 'posthog_flutter_io.dart';

/// Defines the callback signature for when feature flags are loaded.
///
/// The callback receives the enabled flags and whether loading failed. See
/// [PostHogFeatureFlagsLoaded].
typedef OnFeatureFlagsCallback = void Function(
    PostHogFeatureFlagsLoaded loaded);

abstract class PosthogFlutterPlatformInterface extends PlatformInterface {
  /// Constructs a PosthogFlutterPlatform.
  PosthogFlutterPlatformInterface() : super(token: _token);

  static final Object _token = Object();

  static PosthogFlutterPlatformInterface _instance = PosthogFlutterIO();

  /// The default instance of [PosthogFlutterPlatformInterface] to use.
  ///
  /// Defaults to [PosthogFlutterIO].
  static PosthogFlutterPlatformInterface get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [PosthogFlutterPlatformInterface] when
  /// they register themselves.
  static set instance(PosthogFlutterPlatformInterface instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<void> setup(PostHogConfig config) {
    throw UnimplementedError('setup() has not been implemented.');
  }

  /// Applies a runtime [PostHogSessionReplayConfig.captureNativeScreens]
  /// change by starting or stopping the native occlusion detector.
  ///
  /// A no-op by default: only the mobile platforms have a detector, and web
  /// must not throw when the config setter fires.
  Future<void> setCaptureNativeScreens(bool enabled) async {}

  Future<void> identify({
    required String userId,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('identify() has not been implemented.');
  }

  Future<void> setPersonProperties({
    Map<String, Object>? userPropertiesToSet,
    Map<String, Object>? userPropertiesToSetOnce,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('setPersonProperties() has not been implemented.');
  }

  Future<void> capture({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('capture() has not been implemented.');
  }

  /// Captures an AI observability event on the AI lane. Returns the event's
  /// UUID, or null when the event was not queued.
  Future<String?> captureAi({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('captureAi() has not been implemented.');
  }

  Future<void> screen({
    required String screenName,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('screen() has not been implemented.');
  }

  Future<void> captureLog({
    required String body,
    PostHogLogSeverity level = PostHogLogSeverity.info,
    Map<String, Object>? attributes,
    String? traceId,
    String? spanId,
    int? traceFlags,
  }) {
    throw UnimplementedError('captureLog() has not been implemented.');
  }

  /// Opens a URL using the platform's default browser
  Future<void> openUrl(String url) {
    throw UnimplementedError('openUrl() has not been implemented.');
  }

  Future<void> registerPushNotificationToken(
    String deviceToken, {
    String? appId,
  }) {
    throw UnimplementedError(
      'registerPushNotificationToken() has not been implemented.',
    );
  }

  Future<void> unregisterPushNotificationToken() {
    throw UnimplementedError(
      'unregisterPushNotificationToken() has not been implemented.',
    );
  }

  Future<void> capturePushNotificationOpened({
    String? title,
    String? subtitle,
    String? body,
    Map<String, Object?>? payload,
    String? action,
  }) {
    throw UnimplementedError(
      'capturePushNotificationOpened() has not been implemented.',
    );
  }

  Future<void> alias({required String alias, Map<String, Object?>? options}) {
    throw UnimplementedError('alias() has not been implemented.');
  }

  Future<void> captureFeatureView({
    required String flag,
    String? flagVariant,
  }) {
    throw UnimplementedError('captureFeatureView() has not been implemented.');
  }

  Future<void> captureFeatureInteraction({
    required String flag,
    String? flagVariant,
  }) {
    throw UnimplementedError(
      'captureFeatureInteraction() has not been implemented.',
    );
  }

  Future<String> getDistinctId() {
    throw UnimplementedError('getDistinctId() has not been implemented.');
  }

  Future<void> reset() {
    throw UnimplementedError('reset() has not been implemented.');
  }

  Future<void> optOut() {
    throw UnimplementedError('optOut() has not been implemented.');
  }

  Future<void> optIn() {
    throw UnimplementedError('optIn() has not been implemented.');
  }

  Future<bool> isOptOut() {
    throw UnimplementedError('isOptOut() has not been implemented.');
  }

  Future<void> debug(bool enabled) {
    throw UnimplementedError('debug() has not been implemented.');
  }

  Future<void> register(String key, Object value) {
    throw UnimplementedError('register() has not been implemented.');
  }

  Future<void> unregister(String key) {
    throw UnimplementedError('unregister() has not been implemented.');
  }

  /// Registers capture options sent with all following events. See
  /// [Posthog.registerOptions].
  ///
  /// Throws [UnimplementedError] unless overridden.
  Future<void> registerOptions(Map<String, Object?> options) {
    throw UnimplementedError('registerOptions() has not been implemented.');
  }

  /// Removes an option registered with [registerOptions]. See
  /// [Posthog.unregisterOptions].
  ///
  /// Throws [UnimplementedError] unless overridden.
  Future<void> unregisterOptions(String key) {
    throw UnimplementedError('unregisterOptions() has not been implemented.');
  }

  /// Sets or, with `null`, clears the `$app_language` event property. Does
  /// nothing by default, because [PosthogObserver] calls it during navigation.
  Future<void> setAppLanguage(String? language) async {}

  Future<bool> isFeatureEnabled(String key,
      {bool? sendFeatureFlagEvent, bool? defaultValue}) {
    throw UnimplementedError('isFeatureEnabled() has not been implemented.');
  }

  Future<PostHogFeatureFlagsLoaded> reloadFeatureFlags() {
    throw UnimplementedError('reloadFeatureFlags() has not been implemented.');
  }

  Future<void> setPersonPropertiesForFlags(Map<String, Object> userProperties) {
    throw UnimplementedError(
      'setPersonPropertiesForFlags() has not been implemented.',
    );
  }

  Future<void> resetPersonPropertiesForFlags() {
    throw UnimplementedError(
      'resetPersonPropertiesForFlags() has not been implemented.',
    );
  }

  Future<void> setGroupPropertiesForFlags(
    String groupType,
    Map<String, Object> groupProperties,
  ) {
    throw UnimplementedError(
      'setGroupPropertiesForFlags() has not been implemented.',
    );
  }

  Future<void> resetGroupPropertiesForFlags({String? groupType}) {
    throw UnimplementedError(
      'resetGroupPropertiesForFlags() has not been implemented.',
    );
  }

  Future<void> showSurvey(Map<String, dynamic> survey) {
    throw UnimplementedError('showSurvey() has not been implemented.');
  }

  Future<void> group({
    required String groupType,
    required String groupKey,
    Map<String, Object>? groupProperties,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('group() has not been implemented.');
  }

  Future<Object?> getFeatureFlag({
    required String key,
    bool? sendFeatureFlagEvent,
  }) {
    throw UnimplementedError('getFeatureFlag() has not been implemented.');
  }

  Future<PostHogFeatureFlagResult?> getFeatureFlagResult({
    required String key,
    bool? sendFeatureFlagEvent,
  }) {
    throw UnimplementedError(
      'getFeatureFlagResult() has not been implemented.',
    );
  }

  Future<List<PostHogFeatureFlagResult>?> getAllFeatureFlags() {
    throw UnimplementedError('getAllFeatureFlags() has not been implemented.');
  }

  Future<void> flush() {
    throw UnimplementedError('flush() has not been implemented.');
  }

  Future<void> captureException({
    required Object error,
    StackTrace? stackTrace,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) {
    throw UnimplementedError('captureException() has not been implemented.');
  }

  Future<void> addExceptionStep(
    String message, {
    Map<String, Object>? properties,
  }) {
    throw UnimplementedError('addExceptionStep() has not been implemented.');
  }

  Future<void> close() {
    throw UnimplementedError('close() has not been implemented.');
  }

  Future<String?> getSessionId() async {
    throw UnimplementedError('getSessionId() not implemented');
  }

  /// The distinct ID and session ID read together, so platforms that answer
  /// over a method channel can do it in one round trip. Returns empty IDs when
  /// the user is opted out.
  Future<({String distinctId, String? sessionId})> getTracingIds() async {
    final (optedOut, distinctId, sessionId) =
        await (isOptOut(), getDistinctId(), getSessionId()).wait;
    return optedOut
        ? (distinctId: '', sessionId: null)
        : (distinctId: distinctId, sessionId: sessionId);
  }

  /// Whether the platform already adds tracing headers to requests to [url].
  bool sendsTracingHeaders(Uri url) => false;

  /// Starts session recording.
  ///
  /// [resumeCurrent] - If true, resumes recording of the current session.
  /// If false, starts a new session and begins recording.
  /// Defaults to true.
  Future<void> startSessionRecording({bool resumeCurrent = true}) {
    throw UnimplementedError(
      'startSessionRecording() has not been implemented.',
    );
  }

  /// Stops the current session recording if one is in progress.
  Future<void> stopSessionRecording() {
    throw UnimplementedError(
      'stopSessionRecording() has not been implemented.',
    );
  }

  /// Returns whether session replay is currently active.
  Future<bool> isSessionReplayActive() {
    throw UnimplementedError(
      'isSessionReplayActive() has not been implemented.',
    );
  }

  /// Records one network request into session replay. Drops the call when
  /// unsupported.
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
  }) {}

  // TODO: missing capture with more parameters
}
