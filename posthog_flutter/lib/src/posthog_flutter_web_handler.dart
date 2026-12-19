// ignore_for_file: avoid_dynamic_calls, avoid_annotating_with_dynamic

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:posthog_flutter/src/posthog_flutter_version.dart';
import 'package:posthog_flutter/src/util/logging.dart';

import 'package:web/web.dart' as web;

// Definition of the JS interface for PostHog
@JS()
@staticInterop
class PostHog {}

extension PostHogExtension on PostHog {
  external JSAny? identify(
    JSAny userId,
    JSAny properties,
    JSAny propertiesSetOnce,
  );
  external JSAny? capture(JSAny eventName, JSAny? properties, JSAny? options);
  // Routes through posthog-js's error pipeline so required metadata and
  // $exception_steps attach. The call site guards with try/catch.
  external JSAny? captureException(JSAny? error, JSAny? additionalProperties);
  // May be absent on older posthog-js builds; the call site guards with try/catch.
  external void captureLog(JSAny options);
  // May be absent on older posthog-js builds; the call site guards with try/catch.
  external void addExceptionStep(JSAny message, JSAny? properties);
  external JSAny? alias(JSAny alias);
  // ignore: non_constant_identifier_names
  external JSAny? get_distinct_id();
  external void reset();
  external void debug(JSAny debug);
  external JSAny? isFeatureEnabled(JSAny key, [JSAny? options]);
  external void group(JSAny type, JSAny key, JSAny properties);
  external void reloadFeatureFlags();
  external void setPersonProperties(
    JSAny? userPropertiesToSet,
    JSAny? userPropertiesToSetOnce,
  );
  external void setPersonPropertiesForFlags(
    JSAny properties,
    JSAny reloadFeatureFlags,
  );
  external void resetPersonPropertiesForFlags();
  external void setGroupPropertiesForFlags(
    JSAny properties,
    JSAny reloadFeatureFlags,
  );
  external void resetGroupPropertiesForFlags(JSAny? groupType);
  // ignore: non_constant_identifier_names
  external void opt_in_capturing();
  // ignore: non_constant_identifier_names
  external void opt_out_capturing();
  // ignore: non_constant_identifier_names
  external bool has_opted_out_capturing();
  external JSAny? getFeatureFlag(JSAny key, [JSAny? options]);
  external JSAny? getFeatureFlagResult(JSAny key, [JSAny? options]);
  // Added in posthog-js 1.395.0; the call site guards with try/catch.
  external JSAny? getAllFeatureFlags();
  external void register(JSAny properties);
  external void unregister(JSAny key);
  // ignore: non_constant_identifier_names
  external JSAny? get_session_id();
  // ignore: non_constant_identifier_names
  external JSAny? get_property(JSAny name);
  // The loader snippet's stub returns undefined until posthog-js loads.
  external JSFunction? onFeatureFlags(JSFunction callback);
  external void startSessionRecording();
  external void stopSessionRecording();
  external bool sessionRecordingStarted();
  // ignore: non_constant_identifier_names
  external void set_config(JSAny config);
  external JSObject? get config;
  external SessionManager? get sessionManager;
  external FeatureFlags? get featureFlags;
  // ignore: non_constant_identifier_names
  external void _overrideSDKInfo(JSAny sdkName, JSAny sdkVersion);
}

// Feature flags JS interop
@JS()
@staticInterop
class FeatureFlags {}

extension FeatureFlagsExtension on FeatureFlags {
  external JSObject getFlagVariants();
}

// SessionManager JS interop
@JS()
@staticInterop
class SessionManager {}

extension SessionManagerExtension on SessionManager {
  external void resetSessionId();
}

// Accessing PostHog from the window object
@JS('window.posthog')
external PostHog? get posthog;

// Conversion functions
JSAny stringToJSAny(String value) {
  return value.toJS;
}

JSAny boolToJSAny(bool value) {
  return value.toJS;
}

JSAny mapToJSAny(Map<dynamic, dynamic> map) {
  return map.jsify() ?? JSObject();
}

// Function for safely converting maps
Map<String, dynamic> safeMapConversion(dynamic mapData) {
  if (mapData == null) {
    return {};
  }

  if (mapData is Map) {
    return Map<String, dynamic>.from(
      mapData.map((key, value) => MapEntry(key.toString(), value)),
    );
  }

  return {};
}

// An absent sendEvent leaves send_event unset so posthog-js applies its own
// default.
JSAny? _flagOptions(Map<dynamic, dynamic> args) {
  final sendEvent = args['sendEvent'] as bool?;
  return {if (sendEvent != null) 'send_event': sendEvent}.jsify();
}

Object? readFeatureFlagResult(String key, {bool? sendEvent}) {
  return posthog
      ?.getFeatureFlagResult(
        stringToJSAny(key),
        {if (sendEvent != null) 'send_event': sendEvent}.jsify(),
      )
      ?.dartify();
}

bool _sdkInfoOverridden = false;

void _maybeOverrideSDKInfo() {
  if (_sdkInfoOverridden) return;
  _sdkInfoOverridden = true;
  try {
    posthog?._overrideSDKInfo(
      stringToJSAny(postHogFlutterSdkName),
      stringToJSAny(postHogFlutterVersion),
    );
  } catch (error) {
    // The JS SDK version may not support _overrideSDKInfo yet
    printIfDebug(
        'Warning: Unable to override SDK info. Please ensure you are using posthog-js version 1.361.1 or later for better Flutter Web support., error: $error');
  }
}

// Flutter 3.47+ compiles the pubspec `version` into every build as these
// defines (flutter/flutter#187935). They are empty on older Flutter versions.
const _flutterBuildName = String.fromEnvironment('FLUTTER_BUILD_NAME');
const _flutterBuildNumber = String.fromEnvironment('FLUTTER_BUILD_NUMBER');

/// Returns the `$app_version` and `$app_build` properties the native SDKs
/// attach to every event, omitting any that are empty.
///
/// posthog-js has no notion of an app version, and the server-hosted
/// `version.json` describes the latest deploy rather than the bundle actually
/// running, so the compile-time build name and number are the only reliable
/// source on web.
@visibleForTesting
Map<String, String> appVersionProperties({
  String buildName = _flutterBuildName,
  String buildNumber = _flutterBuildNumber,
}) {
  return {
    if (buildName.isNotEmpty) '\$app_version': buildName,
    if (buildNumber.isNotEmpty) '\$app_build': buildNumber,
  };
}

void _addAppVersionProperties(Map<String, dynamic> properties) {
  appVersionProperties().forEach(
    (key, value) => properties.putIfAbsent(key, () => value),
  );
}

/// Page URL and app version attached to web events.
///
/// [PosthogFlutterWeb] applies this before `beforeSend`. The handler applies
/// it only for callers that have not, so a callback can redact the values.
void stampWebAutomaticProperties(Map<String, dynamic> properties) {
  properties.addAll(_getLocationProperties());
  _addAppVersionProperties(properties);
}

bool _automaticPropertiesApplied(Object? args) =>
    args is Map && args['automaticPropertiesApplied'] == true;

const _pageLocationKeys = [r'$current_url', r'$host', r'$pathname'];

/// posthog-js copies `window.location` onto a property it did not receive.
/// It leaves an explicit null in place, so a key `beforeSend` removed has to
/// be sent as null or the page URL comes back.
void _preserveRedactedPageLocation(Map<String, dynamic> properties) {
  for (final key in _pageLocationKeys) {
    properties.putIfAbsent(key, () => null);
  }
}

Map<String, String> _getLocationProperties() {
  try {
    final location = web.window.location;
    return {
      '\$current_url': location.href,
      '\$host': location.host,
      '\$pathname': location.pathname,
    };
  } catch (_) {
    return {};
  }
}

// The human-readable message used only as the posthog-js captureException
// trigger; its parse is overridden by the Dart-built properties we pass as
// additionalProperties. Read from the exception list the Dart side builds.
String _exceptionMessage(Map<String, Object?> properties) {
  final exceptionList = properties[r'$exception_list'];
  if (exceptionList is List && exceptionList.isNotEmpty) {
    final first = exceptionList.first;
    if (first is Map) {
      final value = first['value'];
      if (value is String && value.isNotEmpty) {
        return value;
      }
    }
  }
  return 'Exception';
}

/// posthog-js's pause between `/flags` retries.
const _flagsRetryDelayMs = 500;

/// Reloads feature flags and completes with the flags that reload loaded.
///
/// posthog-js 1.438.2+ has `reloadFeatureFlagsAsync()`, which settles after
/// this reload's own request, even when another request is already in flight.
/// Anything but a successful load reports the current flags with
/// `errorsLoading` set.
///
/// Older posthog-js completes with the next flags posthog-js reports. It skips
/// the request without calling back when flags are disabled (completes right
/// away), and while reloading is paused or after repeated network failures
/// (completes once every request attempt posthog-js may make, including its
/// retries, would have timed out, plus one more request timeout).
Future<Map<String, Object?>> _reloadFeatureFlags(PostHog? ph) async {
  final featureFlags = ph?.featureFlags;
  if (ph == null || featureFlags == null) {
    return {'variants': null, 'errorsLoading': true};
  }
  Map<String, Object?> currentFlags({required bool errorsLoading}) => {
        'variants': featureFlags.getFlagVariants().dartify(),
        'errorsLoading': errorsLoading
      };

  final flagsObject = featureFlags as JSObject;
  if (flagsObject.has('reloadFeatureFlagsAsync')) {
    final result = await flagsObject
        .callMethod<JSPromise<JSObject?>>('reloadFeatureFlagsAsync'.toJS)
        .toDart;
    final status = result?.getProperty<JSString?>('status'.toJS)?.toDart;
    return currentFlags(errorsLoading: status != 'loaded');
  }

  final config = ph.config;
  if (config
          ?.getProperty<JSAny?>('advanced_disable_feature_flags'.toJS)
          ?.dartify() ==
      true) {
    return currentFlags(errorsLoading: true);
  }

  final reloaded = Completer<Map<String, Object?>>();
  var subscribed = false;
  final unsubscribe = ph
      .onFeatureFlags((JSArray flags, JSObject variants, [JSObject? context]) {
    // onFeatureFlags replays the current flags synchronously: skip them.
    if (!subscribed || reloaded.isCompleted) return;
    reloaded.complete({
      'variants': variants.dartify(),
      'errorsLoading': (context?.dartify() as Map?)?['errorsLoading'] == true,
    });
  }.toJS);
  subscribed = true;
  ph.reloadFeatureFlags();

  int? configInt(String key) =>
      (config?.getProperty<JSAny?>(key.toJS)?.dartify() as num?)?.toInt();
  final requestTimeoutMs = configInt('feature_flag_request_timeout_ms') ?? 3000;
  // posthog-js retries a timed-out /flags request within the same reload,
  // 500 ms apart, so a successful retry can land well after one timeout.
  final retries = max(0, configInt('feature_flag_request_max_retries') ?? 1);
  try {
    return await reloaded.future.timeout(
      Duration(
          milliseconds:
              (retries + 2) * requestTimeoutMs + retries * _flagsRetryDelayMs),
      onTimeout: () => currentFlags(errorsLoading: true),
    );
  } finally {
    unsubscribe?.callAsFunction();
  }
}

/// The user posthog-js would send an event as right now.
String? currentWebDistinctId() =>
    posthog?.get_distinct_id()?.dartify() as String?;

/// Whether posthog-js's current user is identified.
bool currentWebUserIdentified() =>
    posthog?.get_property(r'$user_state'.toJS)?.dartify() == 'identified';

/// Whether posthog-js's own option covers [url]. It patches XMLHttpRequest,
/// whose `setRequestHeader` appends, so adding the headers here too would send
/// each ID twice.
///
/// Matches hosts the way posthog-js does: exact entries, or every host for any
/// other truthy value.
bool webSendsTracingHeaders(Uri url) {
  try {
    final config = posthog?.config;
    final hostnames = config?.getProperty<JSAny?>('tracing_headers'.toJS) ??
        config?.getProperty<JSAny?>('addTracingHeaders'.toJS) ??
        config?.getProperty<JSAny?>('__add_tracing_headers'.toJS);
    if (!hostnames.isA<JSArray>()) return hostnames.isTruthy.toDart;
    final hostname = web.URL(url.toString(), web.window.location.href).hostname;
    return (hostnames as JSObject)
        .callMethod<JSBoolean>('includes'.toJS, hostname.toJS)
        .toDart;
  } catch (_) {
    return false;
  }
}

/// posthog-js capture options carrying `$set` and `$set_once`.
/// See: https://github.com/PostHog/posthog-js/blob/main/packages/types/src/capture.ts
Map<String, Object> _personCaptureOptions(Map args) {
  final userProperties = safeMapConversion(args['userProperties']);
  final userPropertiesSetOnce = safeMapConversion(
    args['userPropertiesSetOnce'],
  );
  return {
    if (userProperties.isNotEmpty) '\$set': userProperties,
    if (userPropertiesSetOnce.isNotEmpty) '\$set_once': userPropertiesSetOnce,
  };
}

Future<dynamic> handleWebMethodCall(MethodCall call) async {
  _maybeOverrideSDKInfo();

  final args = call.arguments;

  switch (call.method) {
    case 'setup':
      // not supported on Web
      break;
    case 'identify':
      final userId = args['userId'] as String;
      final userProperties = safeMapConversion(args['userProperties']);
      final userPropertiesSetOnce = safeMapConversion(
        args['userPropertiesSetOnce'],
      );

      posthog?.identify(
        stringToJSAny(userId),
        mapToJSAny(userProperties),
        mapToJSAny(userPropertiesSetOnce),
      );
      break;
    case 'setPersonProperties':
      final userPropertiesToSet = safeMapConversion(
        args['userPropertiesToSet'],
      );
      final userPropertiesToSetOnce = safeMapConversion(
        args['userPropertiesToSetOnce'],
      );

      posthog?.setPersonProperties(
        userPropertiesToSet.isNotEmpty ? mapToJSAny(userPropertiesToSet) : null,
        userPropertiesToSetOnce.isNotEmpty
            ? mapToJSAny(userPropertiesToSetOnce)
            : null,
      );
      break;
    case 'capture':
      final eventName = args['eventName'] as String;
      final properties = safeMapConversion(args['properties']);
      if (_automaticPropertiesApplied(args)) {
        _preserveRedactedPageLocation(properties);
      } else {
        stampWebAutomaticProperties(properties);
      }
      final options = _personCaptureOptions(args);

      posthog?.capture(
        stringToJSAny(eventName),
        properties.isNotEmpty ? mapToJSAny(properties) : null,
        options.isNotEmpty ? mapToJSAny(options) : null,
      );
      break;
    case 'screen':
      final screenName = args['screenName'] as String;
      final properties = safeMapConversion(args['properties']);
      properties['\$screen_name'] = screenName;
      if (_automaticPropertiesApplied(args)) {
        _preserveRedactedPageLocation(properties);
      } else {
        stampWebAutomaticProperties(properties);
      }

      final options = _personCaptureOptions(args);
      posthog?.capture(
        stringToJSAny('\$screen'),
        mapToJSAny(properties),
        options.isNotEmpty ? mapToJSAny(options) : null,
      );
      break;
    case 'captureLog':
      final body = args['body'] as String;
      final level = args['level'] as String? ?? 'info';
      final attributes = safeMapConversion(args['attributes']);
      final traceId = args['traceId'] as String?;
      final spanId = args['spanId'] as String?;
      final traceFlags = args['traceFlags'] as int?;

      // posthog-js captureLog options. See https://posthog.com/docs/logs
      final options = <String, Object>{
        'body': body,
        'level': level,
        if (attributes.isNotEmpty) 'attributes': attributes,
        if (traceId != null) 'trace_id': traceId,
        if (spanId != null) 'span_id': spanId,
        // trace_flags 0 is meaningful (W3C sampled-false); only omit when null.
        if (traceFlags != null) 'trace_flags': traceFlags,
      };

      try {
        posthog?.captureLog(mapToJSAny(options));
      } catch (error) {
        // Older posthog-js builds lack captureLog and throw.
        printIfDebug(
          '[PostHog] captureLog is not supported by the loaded posthog-js version: $error',
        );
      }
      break;
    case 'alias':
      final alias = args['alias'] as String;

      posthog?.alias(stringToJSAny(alias));
      break;
    case 'distinctId':
      final distinctId = posthog?.get_distinct_id();
      return distinctId?.dartify() as String?;
    case 'reset':
      posthog?.reset();
      break;
    case 'debug':
      final enabled = args['debug'] as bool;
      posthog?.debug(boolToJSAny(enabled));
      break;
    case 'isFeatureEnabled':
      final key = args['key'] as String;
      final isFeatureEnabled = posthog
              ?.isFeatureEnabled(stringToJSAny(key), _flagOptions(args))
              ?.dartify() as bool? ??
          args['defaultValue'] as bool? ??
          false;
      return isFeatureEnabled;
    case 'group':
      final groupType = args['groupType'] as String;
      final groupKey = args['groupKey'] as String;
      final groupProperties = safeMapConversion(args['groupProperties']);

      posthog?.group(
        stringToJSAny(groupType),
        stringToJSAny(groupKey),
        mapToJSAny(groupProperties),
      );
      break;
    case 'reloadFeatureFlags':
      return _reloadFeatureFlags(posthog);
    case 'setPersonPropertiesForFlags':
      final userProperties = safeMapConversion(args['userProperties']);
      // reload is orchestrated by the Dart layer, so disable it here.
      posthog?.setPersonPropertiesForFlags(
        mapToJSAny(userProperties),
        boolToJSAny(false),
      );
      break;
    case 'resetPersonPropertiesForFlags':
      posthog?.resetPersonPropertiesForFlags();
      break;
    case 'setGroupPropertiesForFlags':
      final groupType = args['groupType'] as String;
      final groupProperties = safeMapConversion(args['groupProperties']);
      // posthog-js expects an object keyed by group type.
      // reload is orchestrated by the Dart layer, so disable it here.
      posthog?.setGroupPropertiesForFlags(
        mapToJSAny({groupType: groupProperties}),
        boolToJSAny(false),
      );
      break;
    case 'resetGroupPropertiesForFlags':
      final groupType = args['groupType'] as String?;
      posthog?.resetGroupPropertiesForFlags(
        groupType != null ? stringToJSAny(groupType) : null,
      );
      break;
    case 'enable':
      posthog?.opt_in_capturing();
      break;
    case 'disable':
      posthog?.opt_out_capturing();
      break;
    case 'isOptOut':
      return posthog?.has_opted_out_capturing() ?? true;
    case 'getFeatureFlag':
      final key = args['key'] as String;

      final featureFlag =
          posthog?.getFeatureFlag(stringToJSAny(key), _flagOptions(args));
      return featureFlag?.dartify();
    case 'getFeatureFlagResult':
      return readFeatureFlagResult(
        args['key'] as String,
        sendEvent: args['sendEvent'] as bool?,
      );
    case 'getAllFeatureFlags':
      try {
        return posthog?.getAllFeatureFlags()?.dartify();
      } catch (error) {
        printIfDebug(
          '[PostHog] getAllFeatureFlags is not supported by the loaded posthog-js version: $error',
        );
        return null;
      }
    case 'register':
      final key = args['key'] as String;
      final value = args['value'];
      final properties = {key: value};

      posthog?.register(mapToJSAny(properties));
      break;
    case 'unregister':
      final key = args['key'] as String;

      posthog?.unregister(stringToJSAny(key));
      break;
    case 'getSessionId':
      final sessionId = posthog?.get_session_id()?.dartify() as String?;
      if (sessionId?.isEmpty == true) return null;
      return sessionId;
    case 'flush':
      // not supported on Web
      // analytics.callMethod('flush');
      break;
    case 'close':
      // not supported on Web
      // analytics.callMethod('close');
      break;
    case 'addExceptionStep':
      final message = args['message'] as String;
      final properties = safeMapConversion(args['properties']);

      try {
        posthog?.addExceptionStep(
          stringToJSAny(message),
          properties.isNotEmpty ? mapToJSAny(properties) : null,
        );
      } catch (error) {
        // Older posthog-js builds lack addExceptionStep and throw.
        printIfDebug(
          '[PostHog] addExceptionStep is not supported by the loaded posthog-js version: $error',
        );
      }
      break;
    case 'sendMetaEvent':
      // not supported on Web
      // Flutter Web uses the JS SDK for Session replay
      break;
    case 'sendFullSnapshot':
      // not supported on Web
      // Flutter Web uses the JS SDK for Session replay
      break;
    case 'isSessionReplayActive':
      return posthog?.sessionRecordingStarted() ?? false;
    case 'startSessionRecording':
      // The platform interface sends a Map ({'resumeCurrent': bool}). Fall back
      // to the legacy bool shape so older callers keep working.
      final bool resumeCurrent;
      if (args is Map) {
        resumeCurrent = args['resumeCurrent'] as bool? ?? true;
      } else {
        resumeCurrent = args as bool? ?? true;
      }
      if (!resumeCurrent) {
        // Reset session ID to start a new session
        posthog?.sessionManager?.resetSessionId();
      }
      posthog?.startSessionRecording();
      break;
    case 'stopSessionRecording':
      posthog?.stopSessionRecording();
      break;
    case 'openUrl':
      // not supported on Web
      break;
    case 'surveyAction':
      // not supported on Web
      break;
    case 'captureException':
      final properties = safeMapConversion(args['properties']);
      if (_automaticPropertiesApplied(args)) {
        _preserveRedactedPageLocation(properties);
      } else {
        stampWebAutomaticProperties(properties);
      }

      // Route through posthog-js's captureException so it attaches required
      // metadata and any buffered $exception_steps. posthog-js spreads the
      // additionalProperties last, so our Dart-built $exception_list (frames,
      // mechanism.handled, level) overrides its synthetic parse of `message`.
      try {
        posthog?.captureException(
          stringToJSAny(_exceptionMessage(properties)),
          mapToJSAny(properties),
        );
      } catch (error) {
        // Very old posthog-js lacks captureException; still record the event.
        printIfDebug(
          '[PostHog] captureException via posthog-js failed; falling back to capture: $error',
        );
        posthog?.capture(
          stringToJSAny('\$exception'),
          mapToJSAny(properties),
          null,
        );
      }
      break;
    default:
      throw PlatformException(
        code: 'Unimplemented',
        details:
            "The posthog plugin for web doesn't implement the method '${call.method}'",
      );
  }
}
