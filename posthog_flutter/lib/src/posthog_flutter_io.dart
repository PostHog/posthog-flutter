import 'dart:async';

import 'util/platform_io_stub.dart'
    if (dart.library.io) 'util/platform_io_real.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:posthog_flutter/src/surveys/survey_service.dart';
import 'package:posthog_flutter/src/util/logging.dart';
import 'surveys/models/posthog_display_survey.dart' as models;
import 'surveys/models/survey_callbacks.dart';
import 'error_tracking/dart_exception_processor.dart';
import 'utils/before_send.dart';
import 'utils/call_order.dart';
import 'utils/capture_utils.dart';
import 'utils/channel_serialization.dart';
import 'utils/event_options.dart';
import 'utils/flutter_version.dart';
import 'utils/property_normalizer.dart';

import 'feature_flag_result.dart';
import 'feature_flags_listeners.dart';
import 'feature_flags_loaded.dart';
import 'logs/posthog_log_severity.dart';
import 'posthog.dart';
import 'posthog_config.dart';
import 'posthog_constants.dart';
import 'posthog_event.dart';
import 'posthog_flutter_platform_interface.dart';
import 'posthog_internal_events.dart';
import 'replay/network_capture_queue.dart';
import 'replay/network_capture_state.dart';
import 'replay/network_payload_cleaner.dart';
import 'replay/posthog_captured_network_request.dart';

/// An implementation of [PosthogFlutterPlatformInterface] that uses method channels.
class PosthogFlutterIO extends PosthogFlutterPlatformInterface {
  PosthogFlutterIO() {
    _installMethodCallHandler();
  }

  static const _handlerRetryInterval = Duration(milliseconds: 500);
  static const _maxHandlerRetries = 120;

  /// The method channel used to interact with the native platform.
  final _methodChannel = const MethodChannel('posthog_flutter');

  /// Native replay state pushes. Flutter buffers one message per channel until
  /// a handler is installed, so on [_methodChannel] a push would evict a
  /// waiting flags load.
  final _replayStateChannel =
      const MethodChannel('posthog_flutter/replay_state');

  bool _handlerInstalled = false;
  Timer? _handlerRetry;

  PushIdentityProvider? _pushIdentityProvider;

  /// Stored configuration for accessing inAppIncludes and other settings
  PostHogConfig? _config;

  /// Stored beforeSend callbacks for dropping/modifying events
  List<BeforeSendCallback> _beforeSendCallbacks = [];

  /// Starts with `$` so the native SDKs treat it like `$screen` in every other
  /// respect. Never sent: sendBuiltEvent sets the event's real name.
  static const _capturedScreenBuildName = r'$captured_screen';

  final _order = CallOrder();

  Future<dynamic> _invoke(String method, [Object? arguments]) =>
      _inOrder(method, () => _methodChannel.invokeMethod(method, arguments));

  Future<dynamic> _inOrder(String method, Future<dynamic> Function() call) {
    if (!_installMethodCallHandler()) {
      // Callers already fall back on a PlatformException. Waiting for the
      // binding instead would hang an app awaiting setup() before creating it.
      return Future<dynamic>.error(_bindingNotInitialized(method));
    }
    return _order.run(call);
  }

  static PlatformException _bindingNotInitialized(String method) =>
      PlatformException(
        code: 'binding_not_initialized',
        message: 'Skipped $method: the Flutter binding is not initialized.',
      );

  /// Returns whether the channels are ready. Without a binding they aren't, and
  /// the timer covers apps whose native SDK auto-inits and that make no later
  /// call. The latest native message sent on each channel in the meantime waits
  /// in that channel's buffer.
  bool _installMethodCallHandler() {
    if (_handlerInstalled) return true;
    try {
      _methodChannel.setMethodCallHandler(_handleMethodCall);
      _replayStateChannel.setMethodCallHandler(_handleReplayStateCall);
      _handlerInstalled = true;
      _handlerRetry?.cancel();
    } catch (_) {
      if (_handlerRetry == null) {
        debugPrint(
          '[PostHog] Call WidgetsFlutterBinding.ensureInitialized() before '
          'setup(). SDK calls are skipped until the binding is initialized.',
        );
        _handlerRetry = Timer.periodic(_handlerRetryInterval, (timer) {
          if (timer.tick >= _maxHandlerRetries) timer.cancel();
          _installMethodCallHandler();
        });
      }
    }
    return _handlerInstalled;
  }

  /// Builds the event in the native SDK, runs the beforeSend callbacks on
  /// the built event, then has the native SDK send what they return, so the
  /// callbacks see what the SDK adds. [build] holds the `buildEvent`
  /// arguments.
  ///
  /// Returns the native send result (the uuid on the AI lane), or null when
  /// the native SDK skips the event or a callback drops it.
  Future<Object?> _buildRunBeforeSendAndSend(
    Map<String, Object?> build, {
    bool ai = false,
    String? eventName,
  }) async {
    if (!_installMethodCallHandler()) {
      throw _bindingNotInitialized('buildEvent');
    }
    // setup() replaces the callbacks at once but reaches native after this
    // event, which must not run under the next setup's filters.
    final callbacks = _beforeSendCallbacks;
    final disableGeoIp = _config?.disableGeoIp ?? false;
    Object? result;
    await _order.event<({String uuid, Map<String, Object?>? send})?>(
      () =>
          _buildAndRunBeforeSend(build, ai, callbacks, eventName, disableGeoIp),
      (built) async {
        if (built == null) return;
        final send = built.send;
        if (send == null) {
          await _methodChannel
              .invokeMethod('discardBuiltEvent', {'uuid': built.uuid});
          return;
        }
        result = await _methodChannel.invokeMethod<Object?>(
          'sendBuiltEvent',
          {...send, 'uuid': built.uuid, 'ai': ai},
        );
      },
    );
    return result;
  }

  /// Has the native SDK build the event and runs the beforeSend callbacks on
  /// it. Returns null when the native SDK skips the event; `send` is null when
  /// a callback drops it.
  Future<({String uuid, Map<String, Object?>? send})?> _buildAndRunBeforeSend(
    Map<String, Object?> build,
    bool ai,
    List<BeforeSendCallback> callbacks,
    String? eventName,
    bool disableGeoIp,
  ) async {
    final built = await _methodChannel.invokeMapMethod<String, Object?>(
      'buildEvent',
      {...build, 'ai': ai},
    );
    final uuid = built?['uuid'];
    if (built == null || uuid is! String) return null;

    Map<String, Object?>? send;
    try {
      final processed = applyBeforeSend(
        callbacks,
        _eventFromNative(built, eventName: eventName),
        disableGeoIp: disableGeoIp,
      );
      if (processed == null) {
        printIfDebug(
            '[PostHog] Event dropped by beforeSend: ${eventName ?? built['event']}');
      } else {
        send = _eventToNative(processed);
      }
    } catch (e) {
      printIfDebug('[PostHog] Event dropped, it could not be read: $e');
    }
    return (uuid: uuid, send: send);
  }

  static PostHogEvent _eventFromNative(
    Map<String, Object?> built, {
    String? eventName,
  }) {
    final properties = _stringKeyedMap(built['properties']) ?? {};
    final userProperties = _stringKeyedMap(properties.remove(r'$set'));
    final userPropertiesSetOnce =
        _stringKeyedMap(properties.remove(r'$set_once'));
    final timestampMs = built['timestamp'] as int?;
    return PostHogEvent(
      event: eventName ?? built['event'] as String? ?? '',
      properties: properties,
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
      options: (built['options'] as Map?)?.cast<String, Object?>(),
      uuid: built['uuid'] as String?,
      distinctId: built['distinctId'] as String?,
      timestamp: timestampMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestampMs, isUtc: true),
    );
  }

  static Map<String, Object?> _eventToNative(PostHogEvent event) {
    final extracted = CaptureUtils.extractUserProperties(
      properties: event.properties,
      userProperties: event.userProperties,
      userPropertiesSetOnce: event.userPropertiesSetOnce,
    );
    final properties = <String, Object>{
      ...?extracted.properties,
      if (extracted.userProperties != null) r'$set': extracted.userProperties!,
      if (extracted.userPropertiesSetOnce != null)
        r'$set_once': extracted.userPropertiesSetOnce!,
    };
    return {
      'event': event.event,
      'properties': PropertyNormalizer.normalize(properties),
      if (event.distinctId?.trim().isNotEmpty == true)
        'distinctId': event.distinctId,
      if (event.timestamp != null)
        'timestamp': event.timestamp!.millisecondsSinceEpoch,
      'options': cleanEventOptions(event.options) ?? const <String, Object?>{},
    };
  }

  /// Copies a map from the channel with its string keys and non-null values.
  static Map<String, Object>? _stringKeyedMap(Object? value) {
    if (value is! Map) return null;
    return {
      for (final entry in value.entries)
        if (entry.key is String && entry.value != null)
          entry.key as String: copyForBeforeSend(entry.value) as Object,
    };
  }

  /// Native plugin calls to Flutter
  ///
  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'showSurvey':
        final survey = Map<String, dynamic>.from(call.arguments);
        return showSurvey(survey);
      case 'hideSurveys':
        await cleanupSurveys();
        return null;
      case 'onFeatureFlagsCallback':
        final arguments = call.arguments;
        // Sent before the native SDK got the latest reset() or close(), so
        // these may be the previous user's flags.
        if (arguments is! Map ||
            arguments['generation'] !=
                FeatureFlagsListeners.instance.generation) {
          break;
        }
        FeatureFlagsListeners.instance
            .deliver(featureFlagsLoadedFromMap(call.arguments));
        break;
      case 'pushIdentityProvider':
        // Returning a value here is the reply the native SDK awaits.
        final provider = _pushIdentityProvider;
        if (provider == null) {
          printIfDebug(
              'pushIdentityProvider invoked but no provider is configured; push subscription will be sent unauthenticated.');
          return null;
        }
        try {
          final arguments = Map<String, Object?>.from(call.arguments as Map);
          return await provider(
            arguments['distinctId'] as String? ?? '',
            arguments['appId'] as String? ?? '',
          );
        } catch (exception) {
          printIfDebug('Exception on pushIdentityProvider: $exception');
          return null;
        }
      case 'onNativeOcclusionChanged':
        final arguments = Map<String, dynamic>.from(call.arguments as Map);
        PostHogInternalEvents.nativeOcclusionActive =
            arguments['occluded'] == true;
        PostHogInternalEvents.nativeOcclusionEpisode =
            arguments['episode'] as int? ?? 0;
        PostHogInternalEvents.nativeBridgeFailed =
            arguments['bridgeFailed'] == true;
        PostHogInternalEvents.nativeOcclusionEvent.value++;
        break;
      default:
        printIfDebug(
          '[PostHog] ${call.method} not implemented in PosthogFlutterPlatformInterface',
        );
        return null;
    }
  }

  Future<Object?> _handleReplayStateCall(MethodCall call) async {
    final arguments = call.arguments;
    if (call.method == 'onSessionReplayStateChanged' && arguments is Map) {
      PostHogNetworkCaptureState.instance.applyNativeStateMap(arguments);
    }
    return null;
  }

  @override
  Future<void> showSurvey(Map<String, dynamic> survey) async {
    if (!isSupportedPlatform()) {
      printIfDebug('Cannot show survey: Platform is not supported');
      return;
    }

    final widget = PosthogFlutterPlatformInterface.instance;
    if (widget is! PosthogFlutterIO) {
      printIfDebug(
        'Cannot show survey: PosthogFlutterPlatformInterface instance is not PosthogFlutterIO',
      );
      return;
    }

    final displaySurvey = models.PostHogDisplaySurvey.fromDict(survey);

    // Try to show using SurveyService
    // This will work if the user has set up the PosthogObserver correctly in their app
    await SurveyService().showSurvey(
      displaySurvey,
      (survey) async {
        // onShown
        try {
          await _invoke('surveyAction', {
            'type': 'shown',
            'presentationId': survey.presentationId,
          });
        } on PlatformException catch (exception) {
          printIfDebug('Exception on surveyAction(shown): $exception');
        }
      },
      (survey, index, response) async {
        // onResponse
        try {
          final result = await _invoke('surveyAction', {
            'type': 'response',
            'presentationId': survey.presentationId,
            'index': index,
            'response': response,
          }) as Map?;
          if (result == null) return null;
          return PostHogSurveyNextQuestion(
            questionIndex: (result['nextIndex'] as num).toInt(),
            isSurveyCompleted: result['isSurveyCompleted'] as bool,
          );
        } on PlatformException catch (exception) {
          printIfDebug('Exception on surveyAction(response): $exception');
          if (exception.code == 'SurveyInvalidated') {
            SurveyService().hideSurvey(survey: survey);
          }
        }

        return null;
      },
      (survey) async {
        // onClose
        try {
          await _invoke('surveyAction', {
            'type': 'closed',
            'presentationId': survey.presentationId,
          });
        } on PlatformException catch (exception) {
          printIfDebug('Exception on surveyAction(closed): $exception');
        }
      },
    );
  }

  /// Cleans up any active surveys when the survey feature is stopped
  Future<void> cleanupSurveys() async {
    if (!isSupportedPlatform()) {
      printIfDebug('Cannot cleanup surveys: Platform is not supported');
      return;
    }

    SurveyService().hideSurvey();
  }

  Map<String, Object> _flagsGenerationArguments() =>
      {'flagsGeneration': FeatureFlagsListeners.instance.generation};

  /// Flutter to Native Calls
  ///
  @override
  Future<void> setup(PostHogConfig config) async {
    // Store config for later use in exception processing
    _config = config;
    final opSeq = PostHogNetworkCaptureState.instance.onSetup(
      optOut: config.optOut,
      holdAfterClose: supportsMobileNetworkReplay,
    );
    PostHogNetworkCaptureQueue.instance.resetCallbackErrorLog();

    if (!isSupportedPlatform()) {
      return;
    }

    _pushIdentityProvider = config.pushIdentityProvider;
    _beforeSendCallbacks = config.beforeSend;

    try {
      await _invoke('setup', {
        ...config.toMap(),
        ...flutterVersionSetupArguments(),
        ..._flagsGenerationArguments(),
        // Native drops the records of engines without a config while this is set.
        'restrictsNetworkRecords':
            config.sessionReplayConfig.maskCapturedNetworkRequest != null ||
                !config.sessionReplayConfig.captureNetworkTelemetry,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on setup: $exception');
    } finally {
      // Awaited so requests that start after setup() see a known state.
      final reconciled =
          PostHogNetworkCaptureState.instance.needsSetupReconcile(opSeq)
              ? await _fetchNativeReplayState(inOrder: false)
              : null;
      PostHogNetworkCaptureState.instance
          .onSetupSettled(opSeq: opSeq, reconciledState: reconciled);
    }
  }

  @override
  Future<void> setCaptureNativeScreens(bool enabled) async {
    if (!isSupportedPlatform()) {
      return;
    }
    try {
      await _invoke(
        'setCaptureNativeScreens',
        {'enabled': enabled},
      );
    } on PlatformException catch (exception) {
      printIfDebug('Exception on setCaptureNativeScreens: $exception');
    }
  }

  @override
  Future<void> identify({
    required String userId,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final cleanedOptions = cleanEventOptions(options);
      final normalizedUserProperties = userProperties != null
          ? PropertyNormalizer.normalize(userProperties)
          : null;
      final normalizedUserPropertiesSetOnce = userPropertiesSetOnce != null
          ? PropertyNormalizer.normalize(userPropertiesSetOnce)
          : null;

      await _invoke('identify', {
        'userId': userId,
        if (normalizedUserProperties != null)
          'userProperties': normalizedUserProperties,
        if (normalizedUserPropertiesSetOnce != null)
          'userPropertiesSetOnce': normalizedUserPropertiesSetOnce,
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on identify: $exception');
    }
  }

  @override
  Future<void> setPersonProperties({
    Map<String, Object>? userPropertiesToSet,
    Map<String, Object>? userPropertiesToSetOnce,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final cleanedOptions = cleanEventOptions(options);
      final normalizedUserPropertiesToSet = userPropertiesToSet != null
          ? PropertyNormalizer.normalize(userPropertiesToSet)
          : null;
      final normalizedUserPropertiesToSetOnce = userPropertiesToSetOnce != null
          ? PropertyNormalizer.normalize(userPropertiesToSetOnce)
          : null;

      await _invoke('setPersonProperties', {
        if (normalizedUserPropertiesToSet != null)
          'userPropertiesToSet': normalizedUserPropertiesToSet,
        if (normalizedUserPropertiesToSetOnce != null)
          'userPropertiesToSetOnce': normalizedUserPropertiesToSetOnce,
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on setPersonProperties: $exception');
    }
  }

  @override
  Future<void> capture({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) async {
    await _captureEvent(
      'capture',
      eventName: eventName,
      properties: properties,
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
      options: options,
    );
  }

  @override
  Future<String?> captureAi({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) async {
    final uuid = await _captureEvent(
      'captureAi',
      eventName: eventName,
      properties: properties,
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
      options: options,
    );
    return uuid is String ? uuid : null;
  }

  /// Runs beforeSend and sends the event through [method], `capture` or
  /// `captureAi`. Returns what the native SDK returned, or null when the
  /// event was dropped.
  Future<Object?> _captureEvent(
    String method, {
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return null;
    }

    if (_beforeSendCallbacks.isNotEmpty) {
      final ai = method == 'captureAi';
      try {
        return await _buildRunBeforeSendAndSend(
          {
            ..._captureArguments(
              eventName: eventName,
              properties: properties,
              userProperties: userProperties,
              userPropertiesSetOnce: userPropertiesSetOnce,
              options: options,
            ),
            // The native builders treat `$screen` as a screen() call: it needs
            // a `$screen_name` and, on iOS, loses person properties. A plain
            // capture has neither rule, so it builds under another name.
            if (!ai && eventName == PostHogEventName.screen)
              'eventName': _capturedScreenBuildName,
          },
          ai: ai,
          eventName: eventName,
        );
      } on PlatformException catch (exception) {
        printIfDebug('Exeption on $method: $exception');
        return null;
      }
    }

    try {
      return await _invoke(
        method,
        _captureArguments(
          eventName: eventName,
          properties: _withGeoIpDisable(properties),
          userProperties: userProperties,
          userPropertiesSetOnce: userPropertiesSetOnce,
          options: options,
        ),
      );
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on $method: $exception');
      return null;
    }
  }

  /// [properties] with `$geoip_disable: true` when [PostHogConfig.disableGeoIp]
  /// is set. posthog-ios adds it before the event's own properties, so a
  /// caller's `false` would otherwise win there.
  Map<String, Object>? _withGeoIpDisable(Map<String, Object>? properties) =>
      _config?.disableGeoIp == true
          ? {...?properties, r'$geoip_disable': true}
          : properties;

  /// The `capture`, `captureAi` and `buildEvent` arguments, with `$set` and
  /// `$set_once` moved out of [properties] and the values normalized.
  static Map<String, Object?> _captureArguments({
    required String eventName,
    Map<String, Object>? properties,
    Map<String, Object>? userProperties,
    Map<String, Object>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    final extracted = CaptureUtils.extractUserProperties(
      properties: properties,
      userProperties: userProperties,
      userPropertiesSetOnce: userPropertiesSetOnce,
    );
    final extractedProperties = extracted.properties;
    final extractedUserProperties = extracted.userProperties;
    final extractedUserPropertiesSetOnce = extracted.userPropertiesSetOnce;
    final cleanedOptions = cleanEventOptions(options);
    return {
      'eventName': eventName,
      if (extractedProperties != null)
        'properties': PropertyNormalizer.normalize(extractedProperties),
      if (extractedUserProperties != null)
        'userProperties': PropertyNormalizer.normalize(extractedUserProperties),
      if (extractedUserPropertiesSetOnce != null)
        'userPropertiesSetOnce':
            PropertyNormalizer.normalize(extractedUserPropertiesSetOnce),
      if (cleanedOptions != null) 'options': cleanedOptions,
    };
  }

  @override
  Future<void> screen({
    required String screenName,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    if (_beforeSendCallbacks.isNotEmpty) {
      try {
        final cleanedOptions = cleanEventOptions(options);
        await _buildRunBeforeSendAndSend({
          'eventName': PostHogEventName.screen,
          // The screen name argument wins over a properties `$screen_name`.
          'properties': PropertyNormalizer.normalize({
            ...?properties,
            PostHogPropertyName.screenName: screenName,
          }),
          if (cleanedOptions != null) 'options': cleanedOptions,
        });
      } on PlatformException catch (exception) {
        printIfDebug('Exeption on screen: $exception');
      }
      return;
    }

    try {
      // The native SDK adds the screen name back as `$screen_name`.
      final screenProperties = <String, Object>{
        ...?_withGeoIpDisable(properties)
      }..remove(PostHogPropertyName.screenName);
      final cleanedOptions = cleanEventOptions(options);

      await _invoke('screen', {
        'screenName': screenName,
        if (screenProperties.isNotEmpty)
          'properties': PropertyNormalizer.normalize(screenProperties),
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on screen: $exception');
    }
  }

  @override
  Future<void> captureLog({
    required String body,
    PostHogLogSeverity level = PostHogLogSeverity.info,
    Map<String, Object>? attributes,
    String? traceId,
    String? spanId,
    int? traceFlags,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final normalizedAttributes =
          attributes != null ? PropertyNormalizer.normalize(attributes) : null;

      // Trace fields are camelCase here; the web handler remaps them to
      // snake_case for posthog-js.
      await _invoke('captureLog', {
        'body': body,
        'level': level.name,
        if (normalizedAttributes != null) 'attributes': normalizedAttributes,
        if (traceId != null) 'traceId': traceId,
        if (spanId != null) 'spanId': spanId,
        // traceFlags 0 is meaningful (W3C sampled-false); only omit when null.
        if (traceFlags != null) 'traceFlags': traceFlags,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on captureLog: $exception');
    }
  }

  @override
  Future<void> alias({
    required String alias,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final cleanedOptions = cleanEventOptions(options);
      await _invoke('alias', {
        'alias': alias,
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on alias: $exception');
    }
  }

  @override
  Future<void> captureFeatureView({
    required String flag,
    String? flagVariant,
  }) =>
      _invokeFeatureEvent('captureFeatureView', flag, flagVariant);

  @override
  Future<void> captureFeatureInteraction({
    required String flag,
    String? flagVariant,
  }) =>
      _invokeFeatureEvent('captureFeatureInteraction', flag, flagVariant);

  Future<void> _invokeFeatureEvent(
    String method,
    String flag,
    String? flagVariant,
  ) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke(method, {
        'flag': flag,
        if (flagVariant != null) 'flagVariant': flagVariant,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on $method: $exception');
    }
  }

  @override
  Future<String> getDistinctId() async {
    if (!isSupportedPlatform()) {
      return "";
    }

    try {
      return await _invoke('distinctId');
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on getDistinctId: $exception');
      return "";
    }
  }

  /// Whether this platform supports Android/iOS mobile session replay network
  /// capture.
  @internal
  bool get supportsMobileNetworkReplay => isSupportedPlatform() && !isMacOS();

  /// With [inOrder] false the read doesn't wait for events captured earlier.
  Future<Map<Object?, Object?>?> _fetchNativeReplayState({
    bool inOrder = true,
  }) async {
    if (!supportsMobileNetworkReplay) return null;
    try {
      const method = 'getSessionReplayState';
      final Object? state = inOrder
          ? await _invoke(method)
          : await _methodChannel.invokeMethod<Object?>(method);
      return state is Map ? state : null;
    } catch (e) {
      printIfDebug('Exception on getSessionReplayState: $e');
      return null;
    }
  }

  @override
  Future<void> reset() async {
    final opSeq = PostHogNetworkCaptureState.instance.onReset();
    if (!isSupportedPlatform()) {
      PostHogNetworkCaptureState.instance.onResetSettled(opSeq: opSeq);
      return;
    }

    try {
      await _invoke('reset', _flagsGenerationArguments());
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on reset: $exception');
    } finally {
      final reconciled = await _fetchNativeReplayState();
      PostHogNetworkCaptureState.instance
          .onResetSettled(opSeq: opSeq, reconciledState: reconciled);
    }
  }

  @override
  Future<void> optOut() async {
    final opSeq = PostHogNetworkCaptureState.instance.onOptOut();
    if (!isSupportedPlatform()) {
      PostHogNetworkCaptureState.instance.onOptOutSettled(opSeq: opSeq);
      return;
    }

    try {
      await _invoke('disable');
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on disable: $exception');
    } finally {
      final reconciled = await _fetchNativeReplayState();
      PostHogNetworkCaptureState.instance
          .onOptOutSettled(opSeq: opSeq, reconciledState: reconciled);
    }
  }

  @override
  Future<void> optIn() async {
    final opSeq = PostHogNetworkCaptureState.instance.onOptIn();
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('enable');
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on enable: $exception');
    } finally {
      final reconciled = await _fetchNativeReplayState();
      PostHogNetworkCaptureState.instance
          .onOptInSettled(opSeq: opSeq, reconciledState: reconciled);
    }
  }

  @override
  Future<bool> isOptOut() async {
    if (!isSupportedPlatform()) {
      return true;
    }

    try {
      final result = await _invoke('isOptOut');
      return result as bool? ?? true;
    } on PlatformException catch (exception) {
      printIfDebug('Exception on isOptOut: $exception');
      return true;
    }
  }

  @override
  Future<void> debug(bool enabled) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('debug', {'debug': enabled});
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on debug: $exception');
    }
  }

  @override
  Future<bool> isFeatureEnabled(String key,
      {bool? sendFeatureFlagEvent, bool? defaultValue}) async {
    if (defaultValue != null) {
      // Native isFeatureEnabled returns a plain Bool, which can't tell a missing
      // flag from a disabled one. Both call the same native flag read.
      final result = await getFeatureFlagResult(
          key: key, sendFeatureFlagEvent: sendFeatureFlagEvent);
      return result?.enabled ?? defaultValue;
    }

    if (!isSupportedPlatform()) {
      return false;
    }

    try {
      return await _invoke('isFeatureEnabled', {
        'key': key,
        if (sendFeatureFlagEvent != null) 'sendEvent': sendFeatureFlagEvent,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on isFeatureEnabled: $exception');
      return false;
    }
  }

  @override
  Future<PostHogFeatureFlagsLoaded> reloadFeatureFlags() async {
    if (!isSupportedPlatform()) {
      return featureFlagsLoadedFromMap(null);
    }

    try {
      return featureFlagsLoadedFromMap(await _invoke('reloadFeatureFlags'));
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on reloadFeatureFlags: $exception');
      return featureFlagsLoadedFromMap(null);
    }
  }

  @override
  Future<void> setPersonPropertiesForFlags(
    Map<String, Object> userProperties,
  ) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final normalizedUserProperties =
          PropertyNormalizer.normalize(userProperties);

      await _invoke('setPersonPropertiesForFlags', {
        'userProperties': normalizedUserProperties,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on setPersonPropertiesForFlags: $exception');
    }
  }

  @override
  Future<void> resetPersonPropertiesForFlags() async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('resetPersonPropertiesForFlags');
    } on PlatformException catch (exception) {
      printIfDebug('Exception on resetPersonPropertiesForFlags: $exception');
    }
  }

  @override
  Future<void> setGroupPropertiesForFlags(
    String groupType,
    Map<String, Object> groupProperties,
  ) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final normalizedGroupProperties =
          PropertyNormalizer.normalize(groupProperties);

      await _invoke('setGroupPropertiesForFlags', {
        'groupType': groupType,
        'groupProperties': normalizedGroupProperties,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on setGroupPropertiesForFlags: $exception');
    }
  }

  @override
  Future<void> resetGroupPropertiesForFlags({String? groupType}) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('resetGroupPropertiesForFlags', {
        if (groupType != null) 'groupType': groupType,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on resetGroupPropertiesForFlags: $exception');
    }
  }

  @override
  Future<void> group({
    required String groupType,
    required String groupKey,
    Map<String, Object>? groupProperties,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final cleanedOptions = cleanEventOptions(options);
      final normalizedGroupProperties = groupProperties != null
          ? PropertyNormalizer.normalize(groupProperties)
          : null;

      await _invoke('group', {
        'groupType': groupType,
        'groupKey': groupKey,
        if (normalizedGroupProperties != null)
          'groupProperties': normalizedGroupProperties,
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on group: $exception');
    }
  }

  @override
  Future<Object?> getFeatureFlag({
    required String key,
    bool? sendFeatureFlagEvent,
  }) async {
    if (!isSupportedPlatform()) {
      return null;
    }

    try {
      return await _invoke('getFeatureFlag', {
        'key': key,
        if (sendFeatureFlagEvent != null) 'sendEvent': sendFeatureFlagEvent,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on getFeatureFlag: $exception');
      return null;
    }
  }

  @override
  Future<PostHogFeatureFlagResult?> getFeatureFlagResult({
    required String key,
    bool? sendFeatureFlagEvent,
  }) async {
    if (!isSupportedPlatform()) {
      return null;
    }

    try {
      final result = await _invoke('getFeatureFlagResult', {
        'key': key,
        if (sendFeatureFlagEvent != null) 'sendEvent': sendFeatureFlagEvent,
      });

      // Native returns: { key, enabled, variant, payload }
      return featureFlagResultFromMap(result, key);
    } on PlatformException catch (exception) {
      printIfDebug('Exception on getFeatureFlagResult: $exception');
      return null;
    }
  }

  @override
  Future<List<PostHogFeatureFlagResult>?> getAllFeatureFlags() async {
    if (!isSupportedPlatform()) {
      return null;
    }

    try {
      final results = await _invoke('getAllFeatureFlags') as List<Object?>?;
      return results
          ?.map((result) => featureFlagResultFromMap(result, ''))
          .nonNulls
          .toList();
    } on PlatformException catch (exception) {
      printIfDebug('Exception on getAllFeatureFlags: $exception');
      return null;
    }
  }

  @override
  Future<void> register(String key, Object value) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      return await _invoke('register', {
        'key': key,
        'value': value,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on register: $exception');
    }
  }

  @override
  Future<void> unregister(String key) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      return await _invoke('unregister', {'key': key});
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on unregister: $exception');
    }
  }

  @override
  Future<void> registerOptions(Map<String, Object?> options) async {
    if (!isSupportedPlatform()) {
      return;
    }
    final cleaned = cleanEventOptions(options);
    if (cleaned == null) return;

    try {
      return await _invoke('registerOptions', {'options': cleaned});
    } on PlatformException catch (exception) {
      printIfDebug('Exception on registerOptions: $exception');
    }
  }

  @override
  Future<void> unregisterOptions(String key) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      return await _invoke('unregisterOptions', {'key': key});
    } on PlatformException catch (exception) {
      printIfDebug('Exception on unregisterOptions: $exception');
    }
  }

  @override
  Future<void> setAppLanguage(String? language) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('setAppLanguage', {'language': language});
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on setAppLanguage: $exception');
    }
  }

  @override
  Future<void> flush() async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      return await _invoke('flush');
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on flush: $exception');
    }
  }

  @override
  Future<void> captureException({
    required Object error,
    StackTrace? stackTrace,
    Map<String, Object>? properties,
    Map<String, Object?>? options,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final exceptionProps = DartExceptionProcessor.processException(
        error: error,
        stackTrace: stackTrace,
        properties: properties,
        inAppIncludes: _config?.errorTrackingConfig.inAppIncludes,
        inAppExcludes: _config?.errorTrackingConfig.inAppExcludes,
        inAppByDefault: _config?.errorTrackingConfig.inAppByDefault ?? true,
      );

      if (_beforeSendCallbacks.isNotEmpty) {
        final cleanedOptions = cleanEventOptions(options);
        await _buildRunBeforeSendAndSend({
          'eventName': PostHogEventName.exception,
          'properties': PropertyNormalizer.normalize(
            exceptionProps.cast<String, Object>(),
          ),
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          if (cleanedOptions != null) 'options': cleanedOptions,
        });
        return;
      }

      // Add timestamp from Flutter side (will be used and removed from native plugins)
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final normalizedData = PropertyNormalizer.normalize(
        _withGeoIpDisable(exceptionProps.cast<String, Object>())!,
      );
      final cleanedOptions = cleanEventOptions(options);

      await _invoke('captureException', {
        'timestamp': timestamp,
        'properties': normalizedData,
        if (cleanedOptions != null) 'options': cleanedOptions,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception in captureException: $exception');
    }
  }

  @override
  Future<void> addExceptionStep(
    String message, {
    Map<String, Object>? properties,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      final normalizedProperties =
          properties != null ? PropertyNormalizer.normalize(properties) : null;

      await _invoke('addExceptionStep', {
        'message': message,
        if (normalizedProperties != null) 'properties': normalizedProperties,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on addExceptionStep: $exception');
    }
  }

  @override
  Future<void> close() async {
    _config = null;
    PostHogNetworkCaptureState.instance.onClose();
    PostHogNetworkCaptureQueue.instance.clear();
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      return await _invoke('close', _flagsGenerationArguments());
    } on PlatformException catch (exception) {
      printIfDebug('Exeption on close: $exception');
    }
  }

  @override
  Future<String?> getSessionId() async {
    if (!isSupportedPlatform()) {
      return null;
    }

    try {
      final sessionId = await _invoke('getSessionId');
      return sessionId;
    } on PlatformException catch (exception) {
      printIfDebug('Exception on getSessionId: $exception');
      return null;
    }
  }

  @override
  Future<({String distinctId, String? sessionId})> getTracingIds() async {
    if (!isSupportedPlatform()) {
      return (distinctId: '', sessionId: null);
    }

    try {
      final ids = await _invoke('getTracingIds') as Map?;
      if (ids == null || ids['optedOut'] != false) {
        return (distinctId: '', sessionId: null);
      }
      return (
        distinctId: ids['distinctId'] as String? ?? '',
        sessionId: ids['sessionId'] as String?,
      );
    } on PlatformException catch (exception) {
      printIfDebug('Exception on getTracingIds: $exception');
      return (distinctId: '', sessionId: null);
    }
  }

  // For internal use
  @override
  Future<void> openUrl(String url) async {
    if (!isSupportedPlatform()) {
      printIfDebug('Cannot open url $url: Platform is not supported');
      return;
    }

    try {
      await _invoke('openUrl', url);
    } on PlatformException catch (exception) {
      printIfDebug('Exception on openUrl: $exception');
    }
  }

  @override
  Future<void> registerPushNotificationToken(
    String deviceToken, {
    String? appId,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }
    if (isMacOS()) {
      // The native macOS handler is a no-op (posthog-ios push is iOS-only).
      printIfDebug(
          'registerPushNotificationToken is not supported on macOS; token not registered.');
      return;
    }

    try {
      await _invoke('registerPushNotificationToken', {
        'deviceToken': deviceToken,
        if (appId != null) 'appId': appId,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on registerPushNotificationToken: $exception');
    }
  }

  @override
  Future<void> unregisterPushNotificationToken() async {
    if (!isSupportedPlatform()) {
      return;
    }
    if (isMacOS()) {
      // The native macOS handler is a no-op (posthog-ios push is iOS-only).
      printIfDebug(
          'unregisterPushNotificationToken is not supported on macOS; nothing to unregister.');
      return;
    }

    try {
      await _invoke('unregisterPushNotificationToken');
    } on PlatformException catch (exception) {
      printIfDebug('Exception on unregisterPushNotificationToken: $exception');
    }
  }

  @override
  Future<void> capturePushNotificationOpened({
    String? title,
    String? subtitle,
    String? body,
    Map<String, Object?>? payload,
    String? action,
  }) async {
    if (!isSupportedPlatform()) {
      return;
    }

    try {
      await _invoke('capturePushNotificationOpened', {
        if (title != null) 'title': title,
        if (subtitle != null) 'subtitle': subtitle,
        if (body != null) 'body': body,
        if (payload != null) 'payload': PropertyNormalizer.normalize(payload),
        if (action != null) 'action': action,
      });
    } on PlatformException catch (exception) {
      printIfDebug('Exception on capturePushNotificationOpened: $exception');
    }
  }

  @override
  Future<void> startSessionRecording({bool resumeCurrent = true}) async {
    if (!supportsMobileNetworkReplay) {
      return;
    }
    final opSeq =
        PostHogNetworkCaptureState.instance.onManagedStartSessionRecording();

    try {
      await _invoke('startSessionRecording', resumeCurrent);
    } on PlatformException catch (exception) {
      printIfDebug('Exception on startSessionRecording: $exception');
    } finally {
      final reconciled = await _fetchNativeReplayState();
      PostHogNetworkCaptureState.instance.onManagedStartSessionRecordingSettled(
        opSeq: opSeq,
        reconciledState: reconciled,
      );
    }
  }

  @override
  Future<void> stopSessionRecording() async {
    final opSeq =
        PostHogNetworkCaptureState.instance.onManagedStopSessionRecording();
    if (!supportsMobileNetworkReplay) {
      PostHogNetworkCaptureState.instance
          .onManagedStopSessionRecordingSettled(opSeq: opSeq);
      return;
    }

    try {
      await _invoke('stopSessionRecording');
    } on PlatformException catch (exception) {
      printIfDebug('Exception on stopSessionRecording: $exception');
    } finally {
      final reconciled = await _fetchNativeReplayState();
      PostHogNetworkCaptureState.instance.onManagedStopSessionRecordingSettled(
        opSeq: opSeq,
        reconciledState: reconciled,
      );
    }
  }

  @override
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
    if (!supportsMobileNetworkReplay) {
      return;
    }
    final config = _config ?? Posthog().config;
    final replayConfig = config?.sessionReplayConfig;
    if (replayConfig?.captureNetworkTelemetry == false) {
      return;
    }
    if (!isHttpOrHttpsUrl(url)) {
      return;
    }
    if (isOwnIngestionUrl(url, config?.host)) {
      return;
    }

    final startSnapshot = PostHogNetworkCaptureState.instance.snapshotAtStart();
    if (startSnapshot.optedOut ||
        (startSnapshot.mirrorState ==
                PostHogNetworkReplayMirrorState.knownInactive &&
            startSnapshot.explicitlyStopped) ||
        !PostHogNetworkCaptureState.instance
            .isManualStartTimeAllowed(startTime)) {
      return;
    }

    final allowPayloadsAtStart =
        startSnapshot.mirrorState == PostHogNetworkReplayMirrorState.active &&
            !startSnapshot.explicitlyStopped &&
            !startSnapshot.optedOut &&
            startSnapshot.remoteNetworkTiming;
    final allowHeadersAtStart = allowPayloadsAtStart &&
        (replayConfig?.captureNetworkHeaders ?? false) &&
        startSnapshot.remoteNetworkHeaders &&
        PostHogNetworkCaptureState.instance
            .isManualHeaderCaptureAllowed(startTime);
    final allowBodiesAtStart = allowPayloadsAtStart &&
        (replayConfig?.captureNetworkBodies ?? false) &&
        startSnapshot.remoteNetworkBodies &&
        PostHogNetworkCaptureState.instance
            .isManualBodyCaptureAllowed(startTime);
    final hasCallback = replayConfig?.maskCapturedNetworkRequest != null;

    final requestPayload = allowBodiesAtStart
        ? _cleanDirectPayload(
            body: requestBody,
            headers: requestHeaders,
            url: url,
            method: method,
            isResponse: false,
          )
        : null;
    final responsePayload = allowBodiesAtStart
        ? _cleanDirectPayload(
            body: responseBody,
            headers: responseHeaders,
            url: url,
            method: method,
            isResponse: true,
            statusCode: statusCode,
          )
        : null;
    final hasHeaders = allowHeadersAtStart &&
        ((requestHeaders?.isNotEmpty ?? false) ||
            (responseHeaders?.isNotEmpty ?? false));
    final hasBody = requestPayload != null || responsePayload != null;

    // Timing-only calls (no headers, no bodies, no callback) bypass the
    // 32-record post-copy queue so ordinary bursts do not drop timing records.
    if (!hasHeaders && !hasBody && !hasCallback) {
      final gates = PostHogNetworkCaptureState.instance.evaluateGates(
        start: startSnapshot,
        localTimingEnabled: replayConfig?.captureNetworkTelemetry ?? true,
        localHeadersEnabled: false,
        localBodiesEnabled: false,
        hasMaskCallback: false,
      );
      if (!gates.allowRecord) return;
      sendCleanedNetworkRequest(
        PostHogCapturedNetworkRequest(
          url: stripUrlCredentialsAndFragment(url).toString(),
          method: method,
          statusCode: statusCode,
          startTime: startTime,
          duration: duration.isNegative ? Duration.zero : duration,
          transferSize:
              (transferSize != null && transferSize > 0) ? transferSize : null,
        ),
        startSnapshot,
      );
      return;
    }

    PostHogNetworkCaptureQueue.instance.enqueue(
      PendingNetworkCaptureItem(
        url: url,
        method: method,
        statusCode: statusCode,
        startTime: startTime,
        duration: duration,
        transferSize: transferSize,
        startSnapshot: startSnapshot,
        configProvider: () => _config ?? Posthog().config,
        // Copied because the queue reads them after the app may change them.
        singleValueRequestHeaders: allowHeadersAtStart && requestHeaders != null
            ? Map.of(requestHeaders)
            : null,
        singleValueResponseHeaders:
            allowHeadersAtStart && responseHeaders != null
                ? Map.of(responseHeaders)
                : null,
        requestBody: requestPayload,
        responseBody: responsePayload,
        emitter: sendCleanedNetworkRequest,
      ),
    );
  }

  /// Sends a cleaned network request across `MethodChannel('sendNetworkEvent')`
  /// along with its start mirror & lifecycle tokens for synchronous native
  /// gate validation.
  ///
  /// [maskedBy] is the mask that processed [record], if any. Completes, never
  /// with an error, once the call is settled or dropped.
  @internal
  Future<void> sendCleanedNetworkRequest(
    PostHogCapturedNetworkRequest record,
    NetworkCaptureStartSnapshot startSnapshot, [
    NetworkRequestMask? maskedBy,
  ]) {
    if (!isSupportedPlatform() || isMacOS()) {
      return Future<void>.value();
    }

    final arguments = <String, Object?>{
      'url': record.url,
      'method': record.method,
      if (record.statusCode != null) 'statusCode': record.statusCode,
      'startTimestampMs': record.startTime.millisecondsSinceEpoch,
      'durationMs':
          record.duration.isNegative ? 0 : record.duration.inMilliseconds,
      if (record.transferSize != null && record.transferSize! > 0)
        'transferSize': record.transferSize,
      if (record.requestHeaders != null && record.requestHeaders!.isNotEmpty)
        'requestHeaders': record.requestHeaders,
      if (record.responseHeaders != null && record.responseHeaders!.isNotEmpty)
        'responseHeaders': record.responseHeaders,
      if (record.requestBody != null) 'requestBody': record.requestBody,
      if (record.responseBody != null) 'responseBody': record.responseBody,
      'startMirrorState': startSnapshot.mirrorStateWireValue,
      if (startSnapshot.replayActivationGeneration != null)
        'replayActivationGeneration': startSnapshot.replayActivationGeneration,
      if (startSnapshot.stopGeneration != null)
        'stopGeneration': startSnapshot.stopGeneration,
      if (startSnapshot.nativeLifecycleGeneration != null)
        'lifecycleGeneration': startSnapshot.nativeLifecycleGeneration,
      if (startSnapshot.nativeHeadersDisableGeneration != null)
        'headersDisableGeneration':
            startSnapshot.nativeHeadersDisableGeneration,
      if (startSnapshot.nativeBodyDisableGeneration != null)
        'bodyDisableGeneration': startSnapshot.nativeBodyDisableGeneration,
      'hasConfig': (_config ?? Posthog().config) != null,
    };

    Future<void> send() async {
      // An event can hold this call back while the app opts out, stops replay,
      // turns an option off or sets a mask that never saw this record.
      final replayConfig = (_config ?? Posthog().config)?.sessionReplayConfig;
      final mask = replayConfig?.maskCapturedNetworkRequest;
      // Not identical(): each tear-off of a method can be a new object.
      if (mask != null && mask != maskedBy) return;
      final gates = PostHogNetworkCaptureState.instance.evaluateGates(
        start: startSnapshot,
        localTimingEnabled: replayConfig?.captureNetworkTelemetry ?? true,
        localHeadersEnabled: replayConfig?.captureNetworkHeaders ?? false,
        localBodiesEnabled: replayConfig?.captureNetworkBodies ?? false,
      );
      if (!gates.allowRecord) return;
      if (!gates.allowHeaders) {
        arguments
          ..remove('requestHeaders')
          ..remove('responseHeaders');
      }
      if (!gates.allowBodies) {
        arguments
          ..remove('requestBody')
          ..remove('responseBody');
      }
      await _methodChannel.invokeMethod<Object?>('sendNetworkEvent', arguments);
    }

    // A request started in beforeSend keeps the turn marker, and so does the
    // queue drain that it schedules, which also sends unrelated records.
    return _order
        .outsideTurn(() => _inOrder('sendNetworkEvent', send))
        .catchError((Object e) {
      printIfDebug('Exception on captureNetworkRequest: $e');
    });
  }

  CapturedBodyPayload? _cleanDirectPayload({
    required String? body,
    required Map<String, String>? headers,
    required Uri url,
    required String method,
    required bool isResponse,
    int? statusCode,
  }) {
    if (body == null) return null;
    final cleaned = cleanDirectTextBody(
      body: body,
      url: url,
      method: method,
      isResponse: isResponse,
      statusCode: statusCode,
      contentType: firstSingleHeaderValue(headers, 'content-type'),
    );
    if (cleaned.value == null) return null;
    return cleaned.isPlaceholder
        ? CapturedBodyPayload.placeholder(cleaned.value!)
        : CapturedBodyPayload.text(cleaned.value!);
  }

  @override
  Future<bool> isSessionReplayActive() async {
    if (!isSupportedPlatform() || isMacOS()) {
      return false;
    }

    try {
      final result = await _invoke('isSessionReplayActive');
      return result as bool? ?? false;
    } on PlatformException catch (exception) {
      printIfDebug('Exception on isSessionReplayActive: $exception');
      return false;
    }
  }
}
