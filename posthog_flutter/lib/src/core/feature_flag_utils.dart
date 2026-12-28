import 'feature_flags.dart';
import 'flags_response_v4.dart';

/// Converts rich and legacy responses to [PostHogFlagsResponse].
///
/// [onUntypedFlags] is called when a flag came without the typed value of a
/// `/flags/?v=4` record, which a server that does not serve `v=4` sends.
PostHogFlagsResponse parseFlagsResponse(
  Map<String, Object?> response, {
  required void Function(String key, Object error) onMalformedFlag,
  required void Function() onUntypedFlags,
}) {
  final Map<String, PostHogFeatureFlagDetail> flags;
  if (response.containsKey('flags')) {
    final raw = response['flags'] as Map<String, Object?>? ?? {};
    if (raw.values.any(isUntypedFlagRecord)) onUntypedFlags();
    flags = PostHogFeatureFlagDetail.parseAll(
      {
        for (final MapEntry(:key, :value) in raw.entries)
          key: isUntypedFlagRecord(value)
              ? value
              : readTypedFlagRecord(key, value,
                  onUnreadable: (e) => onMalformedFlag(key, e)),
      },
      onMalformed: onMalformedFlag,
    );
  } else {
    flags = _parseLegacyFlags(response, onMalformedFlag: onMalformedFlag);
    if (flags.isNotEmpty) onUntypedFlags();
  }

  return PostHogFlagsResponse(
    flags: flags,
    errorsWhileComputingFlags:
        response['errorsWhileComputingFlags'] as bool? ?? false,
    quotaLimited: (response['quotaLimited'] as List<Object?>?)
        ?.map((e) => e as String)
        .toList(),
    requestId: response['requestId'] as String?,
    evaluatedAt: response['evaluatedAt'] as int?,
    // Anything but an explicit true keeps full events.
    minimalFlagCalledEvents: response['minimalFlagCalledEvents'] == true,
  );
}

/// The v1 shape, without `flags`. PostHog answers `/flags/?v=4` with `flags`;
/// this keeps servers that ignore `v` working, as the other PostHog SDKs do.
Map<String, PostHogFeatureFlagDetail> _parseLegacyFlags(
  Map<String, Object?> response, {
  required void Function(String key, Object error) onMalformedFlag,
}) {
  final values = response['featureFlags'] as Map<String, Object?>? ?? {};
  final payloads = response['featureFlagPayloads'] as Map<String, Object?>?;
  final flags = <String, PostHogFeatureFlagDetail>{};
  for (final entry in values.entries) {
    final value = entry.value;
    if (value is! bool && value is! String) {
      onMalformedFlag(entry.key,
          const FormatException('Feature flag value must be bool or String'));
      continue;
    }

    final rawPayload = payloads?[entry.key];
    if (rawPayload != null && rawPayload is! String) {
      onMalformedFlag(
          entry.key,
          const FormatException(
              'Feature flag payload must be serialized JSON'));
    }
    flags[entry.key] = PostHogFeatureFlagDetail(
      key: entry.key,
      enabled: value is String || value == true,
      variant: value is String ? value : null,
      metadata: rawPayload is String
          ? PostHogFeatureFlagMetadata(payload: rawPayload)
          : null,
    );
  }
  return flags;
}

/// Properties a minimal `$feature_flag_called` event keeps. The server asks
/// for minimal events per project, and they are only sent for flags that are
/// verifiably not linked to an experiment. Everything else - super
/// properties, `$feature/<key>`, `$active_feature_flags`, debug properties -
/// is dropped.
const minimalFeatureFlagCalledProperties = <String>{
  r'$feature_flag',
  r'$feature_flag_response',
  r'$feature_flag_has_experiment',
  r'$feature_flag_id',
  r'$feature_flag_version',
  r'$feature_flag_reason',
  r'$feature_flag_request_id',
  r'$feature_flag_evaluated_at',
  r'$feature_flag_error',
  r'$groups',
  r'$process_person_profile',
  // Converted to capture v1 options when the request is built.
  r'$cookieless_mode',
  r'$ignore_sent_at',
  r'$product_tour_id',
  r'$geoip_disable',
  r'$session_id',
  r'$window_id',
  r'$lib',
  r'$lib_version',
  r'$device_id',
  r'$os_name',
  r'$os_version',
  r'$app_version',
  // A minimal event can be the first event of a session, which is where the
  // server reads the session's campaign attribution from.
  r'$referring_domain',
  'utm_source',
  'utm_medium',
  'utm_campaign',
  'utm_content',
  'utm_term',
  'gad_source',
  'mc_cid',
  'gclid',
  'gclsrc',
  'dclid',
  'gbraid',
  'wbraid',
  'fbclid',
  'msclkid',
  'twclid',
  'li_fat_id',
  'igshid',
  'ttclid',
  'rdt_cid',
  'epik',
  'qclid',
  'sccid',
  'irclid',
  '_kx',
};

/// Get the value from a [PostHogFeatureFlagDetail].
///
/// Returns the variant string if present, the enabled bool otherwise.
/// Returns null if the detail is absent or its evaluation failed.
PostHogFeatureFlagValue? getFeatureFlagValue(PostHogFeatureFlagDetail? detail) {
  if (detail == null || detail.failed == true) return null;
  return detail.variant ?? detail.enabled;
}
