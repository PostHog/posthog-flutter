import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:meta/meta.dart';

import '../feature_flag_result.dart';
import '../feature_flags_loaded.dart';
import '../posthog_config.dart';
import '../posthog_flutter_version.dart';
import 'feature_flag_utils.dart';
import 'feature_flags.dart';
import 'persistence.dart';
import 'posthog_core_stateless.dart';
import 'session_manager.dart';
import 'utils/utils.dart';
import 'uuid.dart';

/// An event built by [PostHogCore.prepareEvent]: its properties, its
/// capture v1 options, the time it happened as an ISO 8601 string, its uuid,
/// the id of the person it is captured for, and whether it was captured with
/// person properties.
typedef PostHogPreparedEvent = ({
  Map<String, Object?> properties,
  Map<String, Object?>? options,
  String timestamp,
  String uuid,
  String distinctId,
  bool requestsPersonProcessing,
});

/// Stateful PostHog client with session management, identity, and feature flags.
///
/// It extends [PostHogCoreStateless] with state management for sessions,
/// identity, feature flags, and person profiles.
abstract class PostHogCore extends PostHogCoreStateless {
  final bool _sendFeatureFlagEvent;
  final PostHogPersonProfiles _personProfiles;
  final bool _disableGeoIp;
  final List<String>? _evaluationContexts;

  /// The `$feature_flag_called` values already reported, per flag key.
  final Map<String, Set<PostHogFeatureFlagValue?>> _flagCallReported = {};

  /// Whether a /flags request is in flight.
  bool _loadingFlags = false;

  /// The reload that waits for the /flags request in flight.
  Completer<void>? _pendingFlagsReload;

  /// Changes when reset ends the current user, invalidating what was requested
  /// or captured for them but has not come back yet.
  int _resetGeneration = 0;

  final _session = PostHogSessionManager();

  /// See [registerForSession].
  final Map<String, Object?> _sessionProps = {};

  /// The person properties sent last, so that a duplicate `$set` is skipped.
  String? _cachedPersonProperties;

  /// When each flag person property was last set, and when they were last
  /// reset, counted in [_personPropertyClock]. An AI event's properties
  /// apply only after the worker measured it, and must not overwrite newer
  /// values set in the meantime.
  var _personPropertyClock = 0;
  var _personPropertiesResetAt = 0;
  final _personPropertySetAt = <String, int>{};

  /// AI events with person properties the worker is still measuring. Events
  /// captured meanwhile are person-processed, as they would be after a
  /// [capture] with the same properties, even if the size limit then drops
  /// the AI event.
  var _aiEventsRequestingPerson = 0;

  Map<String, PostHogFeatureFlagValue> _bootstrappedFlags = const {};
  Map<String, Object?> _bootstrappedPayloads = const {};

  /// Whether a `/flags` request has succeeded since the client started or
  /// was reset, quota-limited or not. `$used_bootstrap_value` reports the
  /// opposite.
  bool _flagsLoadedFromRemote = false;

  /// Whether the flags listeners have been told the outcome of a `/flags`
  /// request.
  bool _flagsRequestAnnounced = false;

  PostHogCore(PostHogConfig config, {required super.storage})
      : _sendFeatureFlagEvent = config.sendFeatureFlagEvent,
        _personProfiles = config.personProfiles,
        _disableGeoIp = config.disableGeoIp,
        _evaluationContexts = config.evaluationContexts == null
            ? null
            : List.unmodifiable(config.evaluationContexts!),
        super(config) {
    final bootstrap = config.bootstrap;
    if (bootstrap != null) _seedBootstrapIdentity(bootstrap);
    // Seeded before identify() or reset() can rotate the anonymous id.
    _getDeviceId();
    if (bootstrap != null) {
      _seedBootstrapFlags(bootstrap);
      _reconcileBootstrapIdentity(bootstrap);
    }
    _announceStartupFlags();
    if (config.preloadFeatureFlags) _reloadFeatureFlags();
  }

  /// Resets the PostHog state. Clears all persisted properties except the
  /// device id, and starts a new session. Queued events are kept.
  ///
  /// The persisted opt-out is cleared too, so the next client starts from
  /// the configured default; this client keeps the current consent decision.
  void reset() {
    wrap(() {
      _resetGeneration++;
      _aiEventsRequestingPerson = 0;
      _sessionProps.clear();
      _flagCallReported.clear();
      _cachedPersonProperties = null;
      _bootstrappedFlags = const {};
      _bootstrappedPayloads = const {};
      _flagsLoadedFromRemote = false;

      clearPersistedOptOut();
      for (final property in PostHogPersistedProperty.values) {
        // Device-level flag bucketing must not change with the user, and the
        // AI event cap belongs to the project, not to the user.
        if (property != PostHogPersistedProperty.deviceId &&
            property != PostHogPersistedProperty.optedOut &&
            property != PostHogPersistedProperty.captureAiEventCaps) {
          setPersistedProperty(property, null);
        }
      }

      _session.restart();
      _reloadFeatureFlags();
    });
  }

  @override
  @override
  Map<String, Object?> getCommonEventProperties() {
    final featureFlags = _getFeatureFlags() ?? const {};
    final activeFeatureFlags = [
      for (final entry in featureFlags.entries)
        // An empty variant reads as disabled.
        if (entry.value != false && entry.value != '') entry.key,
    ];

    return {
      if (activeFeatureFlags.isNotEmpty)
        r'$active_feature_flags': activeFeatureFlags,
      for (final entry in featureFlags.entries)
        '\$feature/${entry.key}': entry.value,
      ...super.getCommonEventProperties(),
    };
  }

  @override
  @override
  bool isMinimalFlagCalledEventsEnabled() =>
      _getStoredFlagDetails()?.minimalFlagCalledEvents == true;

  /// Platform context (OS, app, device) attached to every event. Registered
  /// and event properties of the same name override it.
  @protected
  Map<String, Object?> getContextProperties();

  /// Default person properties sent with every feature flag evaluation
  /// request. Explicitly set person properties override them.
  @protected
  Map<String, Object?> getDefaultPersonPropertiesForFlags();

  /// The IANA time zone id of the device, for example `Europe/Berlin`, or
  /// null when it is unknown. Sent as `$timezone` with every event, as part
  /// of the platform context, and as `timezone` with feature flag requests.
  /// Called for every event, so it should be cheap.
  @protected
  String? getTimezone();

  /// The properties of an event: the ones the SDK sets, then the
  /// registered ones, then the event's own [properties], each winning over
  /// the ones before. A value set for an event changes that event only.
  /// `$lib` and `$lib_version` are the exception, see [_fillLibraryIdentity].
  ///
  /// Person processing is not a property: see [_eventOptions].
  Map<String, Object?> _enrichProperties(
    Map<String, Object?>? properties, {
    String? event,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final managedSessionId = _session.touch(now);
    final timezone = getTimezone();
    final enriched = {
      ...getContextProperties(),
      if (timezone != null) r'$timezone': timezone,
      ...getCommonEventProperties(),
      r'$session_id': managedSessionId,
      r'$is_identified': _isIdentified(),
      if (_disableGeoIp) r'$geoip_disable': true,
      // Null is left out when the event is queued.
      r'$sdk_debug_pending_queue_size': backedUpQueueLength,
      ..._sessionProps,
      ..._registeredProperties(event),
      ...?properties,
    };
    // An empty or non-string session id would leave the event out of its
    // session.
    final sessionId = enriched[r'$session_id'];
    if (sessionId is! String || sessionId.isEmpty) {
      enriched[r'$session_id'] = managedSessionId;
    }
    _fillLibraryIdentity(enriched);
    return enriched;
  }

  /// Fills the SDK's `$lib` and `$lib_version` as a pair, after every other
  /// layer, so another library's `$lib` never gets this SDK's version and a
  /// `$lib_version` without a `$lib` is replaced.
  static void _fillLibraryIdentity(Map<String, Object?> properties) {
    final lib = properties[r'$lib'];
    if (lib is! String || lib.isEmpty) {
      properties[r'$lib'] = postHogFlutterSdkName;
      properties[r'$lib_version'] = postHogFlutterVersion;
    } else if (lib == postHogFlutterSdkName) {
      final version = properties[r'$lib_version'];
      if (version is! String || version.isEmpty) {
        properties[r'$lib_version'] = postHogFlutterVersion;
      }
    }
  }

  /// Events that change a person or group. PostHog drops or ignores them
  /// when person processing is off, so a registered
  /// `$process_person_profile` property or `process_person_profile` option
  /// doesn't apply to them. A value set on the call still does.
  static const _identityEvents = {
    r'$identify',
    r'$create_alias',
    r'$merge_dangerously',
    r'$groupidentify',
    r'$set',
    r'$set_once',
  };

  /// The registered properties sent with [event].
  Map<String, Object?> _registeredProperties(String? event) {
    final registered = props;
    if (!_identityEvents.contains(event)) return registered;
    return {...registered}..remove(r'$process_person_profile');
  }

  /// The [options] of [event] over the registered ones.
  Map<String, Object?>? _withRegisteredOptions(
    Map<String, Object?>? options, {
    required String event,
  }) {
    var registered = registeredOptions;
    if (_identityEvents.contains(event)) {
      registered = {...registered}..remove('process_person_profile');
    }
    return registered.isEmpty ? options : {...registered, ...?options};
  }

  /// The [options] of an event with [properties] over the registered ones,
  /// with `process_person_profile: false` added when person processing is
  /// off, the event is not [requested] to update the person, and neither an
  /// option nor a `$process_person_profile` property says otherwise.
  Map<String, Object?>? _eventOptions(
    String event,
    Map<String, Object?>? eventOptions,
    Map<String, Object?> properties, {
    required bool requested,
  }) {
    final options = _withRegisteredOptions(eventOptions, event: event);
    if (requested ||
        _hasPersonProcessing() ||
        properties[r'$process_person_profile'] != null ||
        options?['process_person_profile'] != null) {
      return options;
    }
    return {...?options, 'process_person_profile': false};
  }

  /// Adds [properties] to every later event until [reset], without
  /// persisting them. Registered properties and the event's own win over
  /// them.
  void registerForSession(Map<String, Object?> properties) {
    wrap(() => _sessionProps.addAll(properties));
  }

  /// Returns the current session ID.
  ///
  /// Reading the id neither extends nor ends the session; events do. A
  /// session also ends on [reset], and when a new client is created.
  String getSessionId() => _session.id;

  String _getAnonymousId() {
    var anonId =
        getPersistedProperty<String>(PostHogPersistedProperty.anonymousId);
    if (anonId == null) {
      anonId = generateUuidV7();
      setPersistedProperty(PostHogPersistedProperty.anonymousId, anonId);
    }
    return anonId;
  }

  /// Returns the current distinct ID.
  String getDistinctId() {
    return getPersistedProperty<String>(PostHogPersistedProperty.distinctId) ??
        _getAnonymousId();
  }

  /// The id used for device-level flag bucketing: the first anonymous id,
  /// kept through identify() and reset().
  String _getDeviceId() {
    var deviceId =
        getPersistedProperty<String>(PostHogPersistedProperty.deviceId);
    if (deviceId == null) {
      deviceId = _getAnonymousId();
      setPersistedProperty(PostHogPersistedProperty.deviceId, deviceId);
    }
    return deviceId;
  }

  /// Seeds the bootstrapped identity on a fresh install only: once anything
  /// is persisted, the stored identity wins.
  void _seedBootstrapIdentity(PostHogBootstrapConfig bootstrap) {
    final distinctId = bootstrap.distinctId;
    if (distinctId == null || distinctId.trim().isEmpty) {
      if (bootstrap.isIdentifiedId) {
        logger.warn('bootstrap.isIdentifiedId is true, but distinctId is '
            'empty. The identified bootstrap is ignored.');
      }
      return;
    }
    if (getPersistedProperty<String>(PostHogPersistedProperty.anonymousId) !=
            null ||
        getPersistedProperty<String>(PostHogPersistedProperty.distinctId) !=
            null) {
      return;
    }

    if (bootstrap.isIdentifiedId) {
      // The anonymous (and so the device) id is still generated as usual:
      // device-level bucketing must never use the person's id.
      setPersistedProperty(PostHogPersistedProperty.distinctId, distinctId);
      setPersistedProperty(PostHogPersistedProperty.personMode, 'identified');
    } else {
      setPersistedProperty(PostHogPersistedProperty.anonymousId, distinctId);
    }
  }

  /// Reconciles an identified bootstrap with the user already stored on
  /// this device.
  void _reconcileBootstrapIdentity(PostHogBootstrapConfig bootstrap) {
    final distinctId = bootstrap.distinctId;
    if (!bootstrap.isIdentifiedId ||
        distinctId == null ||
        distinctId.trim().isEmpty) {
      return;
    }

    if (getDistinctId() == distinctId) {
      // Nothing to merge: the stored anonymous id already is this user.
      if (!_isIdentified()) {
        setPersistedProperty(PostHogPersistedProperty.personMode, 'identified');
      }
    } else if (_isIdentified()) {
      logger.warn('bootstrap.distinctId differs from the identified user '
          'stored on this device, which is kept. Call reset() before '
          'creating the client to switch users.');
    } else {
      identify(distinctId);
    }
  }

  /// Identifies the current user, setting [userProperties] and
  /// [userPropertiesSetOnce] on the person.
  ///
  /// - A new [distinctId] for an anonymous user sends `$identify`, linking
  ///   the anonymous history to the user, and reloads feature flags.
  /// - The current distinct id of an anonymous user marks it identified and
  ///   sends a `$set`; flags are reloaded only when properties were given.
  /// - The current distinct id of an identified user only sends the person
  ///   properties as a deduplicated `$set`, without reloading flags.
  /// - A different id while already identified is ignored: call [reset]
  ///   first to switch users.
  ///
  /// An empty [distinctId] is ignored, as are all calls when
  /// `personProfiles` is `never`. While opted out the identity, the person
  /// properties for flags and the flags themselves are still updated; only
  /// the event is left out.
  void identify(
    String distinctId, {
    Map<String, Object?>? userProperties,
    Map<String, Object?>? userPropertiesSetOnce,
    Map<String, Object?>? options,
  }) {
    wrap(() {
      if (distinctId.trim().isEmpty) {
        logger.warn('identify was called with an empty distinct id. '
            'This call will be ignored.');
        return;
      }
      if (!_requirePersonProcessing('posthog.identify')) return;

      // Opting out stops events, not identity: the distinct id, the person
      // properties for flags and the flags themselves still follow the user.
      final isOptedOut = optedOut;
      if (isOptedOut) {
        logger.info('posthog.identify was called while opted out. The '
            'identity is updated, but no event is captured.');
      }

      final previousDistinctId = getDistinctId();
      final isIdentified = _isIdentified();
      final identityChanged = distinctId != previousDistinctId;
      if (identityChanged && isIdentified) {
        logger.info('identify was called with "$distinctId", but the user is '
            'already identified as "$previousDistinctId". Call reset() '
            'before identifying another user. This call will be ignored.');
        return;
      }

      final hasUserProperties = (userProperties?.isNotEmpty ?? false) ||
          (userPropertiesSetOnce?.isNotEmpty ?? false);

      if (identityChanged) {
        setPersistedProperty(
            PostHogPersistedProperty.anonymousId, previousDistinctId);
        setPersistedProperty(PostHogPersistedProperty.distinctId, distinctId);
        setPersistedProperty(PostHogPersistedProperty.personMode, 'identified');
        _setPersonPropertiesForFlagsIfNeeded(
            userProperties, userPropertiesSetOnce);

        if (!isOptedOut) {
          final identifyProperties = _enrichProperties({
            'distinct_id': distinctId,
            r'$anon_distinct_id': previousDistinctId,
            ...maybeAdd(r'$set', userProperties),
            ...maybeAdd(r'$set_once', userPropertiesSetOnce),
          }, event: r'$identify');
          final identifyOptions =
              _withRegisteredOptions(options, event: r'$identify');
          identifyStateless(
            distinctId,
            properties: identifyProperties,
            options: identifyOptions,
          );
          // Only an event that was captured can make the next one a duplicate.
          if (userProperties != null || userPropertiesSetOnce != null) {
            _recordSentPersonProperties(
              _processPersonProfile(identifyProperties, identifyOptions),
              _personPropertiesHash(
                  distinctId, userProperties, userPropertiesSetOnce),
            );
          }
        }
        _reloadFeatureFlags();
      } else if (!isIdentified) {
        // There is no anonymous history to link: the id already is the
        // anonymous one, so the transition is recorded with a $set.
        setPersistedProperty(PostHogPersistedProperty.personMode, 'identified');
        if (isOptedOut) {
          _setPersonPropertiesForFlagsIfNeeded(
              userProperties, userPropertiesSetOnce);
        } else {
          capture(r'$set',
              properties: {
                r'$set': userProperties ?? {},
                r'$set_once': userPropertiesSetOnce ?? {},
              },
              options: options);
        }
        if (hasUserProperties) _reloadFeatureFlags();
      } else if (hasUserProperties) {
        // Person property changes are processed asynchronously by PostHog,
        // so reloading flags right away would not see them.
        if (isOptedOut) {
          _setPersonPropertiesForFlagsIfNeeded(
              userProperties, userPropertiesSetOnce);
        } else {
          setPersonProperties(
            userPropertiesToSet: userProperties,
            userPropertiesToSetOnce: userPropertiesSetOnce,
            options: options,
          );
        }
      } else {
        logger.info('identify was called with the current distinct id of an '
            'identified user and no properties. This call will be ignored.');
      }
    });
  }

  /// Captures an event.
  ///
  /// `$set` / `$set_once` maps in [properties] update the person, and ask
  /// for person processing even for an anonymous user. `$groups` in
  /// [properties] apply to this event only; use [group] to associate the
  /// user with a group.
  ///
  /// The capture v1 [options] are sent with the event as they are.
  void capture(
    String event, {
    Map<String, Object?>? properties,
    Map<String, Object?>? options,
  }) {
    wrap(() {
      final prepared =
          _prepareEvent(event, properties: properties, options: options);
      if (prepared != null) _queuePrepared(event, prepared);
    });
  }

  /// Builds the event [capture] would send, with every property and option
  /// the SDK adds, so that it can still be changed before
  /// [capturePrepared] queues it. Returns null when the client is closed
  /// or opted out.
  ///
  /// Like [capture], person properties in [properties] ask for person
  /// processing, and the event starts or extends the session. They feed
  /// flag evaluation only as [capturePrepared] queues the event.
  PostHogPreparedEvent? prepareEvent(
    String event, {
    Map<String, Object?>? properties,
    Map<String, Object?>? options,
  }) =>
      wrap<PostHogPreparedEvent?>(
          () => _prepareEvent(event, properties: properties, options: options));

  /// Queues an event built by [prepareEvent], possibly changed since.
  /// Unlike [capture], it adds nothing to it. Its `$set` / `$set_once`
  /// feed flag evaluation.
  ///
  /// Returns the event's uuid, or null when it is not queued: the client
  /// is closed or opted out.
  Future<String?> capturePrepared(String event, PostHogPreparedEvent prepared) {
    final queued = wrap<Future<String?>>(() {
      if (_ignoredWhileOptedOut('posthog.capture')) {
        return SynchronousFuture(null);
      }
      final (:uuid, :queued) = _queuePrepared(event, prepared);
      return queued.then((kept) => kept ? uuid : null);
    });
    return queued ?? SynchronousFuture(null);
  }

  /// Queues an AI event built by [prepareEvent], like [capturePrepared], on
  /// the queue of PostHog's AI endpoint, which drops a serialized event over
  /// its size limit.
  ///
  /// Completes with the event's uuid, or null when it is not queued: the
  /// client is closed or opted out, or the event is over the size limit or
  /// was evicted while waiting to be written. Its person properties apply once it is queued, unless [reset] ran since
  /// it was captured.
  Future<String?> captureAiPrepared(
    String event,
    PostHogPreparedEvent prepared,
  ) {
    final queued = wrap<Future<String?>>(() {
      if (_ignoredWhileOptedOut('posthog.capture')) {
        return SynchronousFuture(null);
      }
      final (
        :properties,
        :options,
        :timestamp,
        :uuid,
        :distinctId,
        :requestsPersonProcessing,
      ) = prepared;
      final queued = captureAiStateless(distinctId, event,
          properties: properties,
          options: options,
          timestamp: timestamp,
          uuid: uuid);
      // Sent for another distinct id, its person properties belong to that
      // person, not to the current user.
      if (distinctId != getDistinctId()) return queued;
      final generation = _resetGeneration;
      final capturedAt = ++_personPropertyClock;
      if (requestsPersonProcessing) _aiEventsRequestingPerson++;
      return queued.then((uuid) {
        if (uuid != null && generation == _resetGeneration) {
          _applyPersonProperties(properties,
              requestsPersonProcessing: requestsPersonProcessing,
              capturedAt: capturedAt);
        }
        return uuid;
      }).whenComplete(() {
        if (requestsPersonProcessing && generation == _resetGeneration) {
          _aiEventsRequestingPerson--;
        }
      });
    });
    return queued ?? SynchronousFuture(null);
  }

  PostHogPreparedEvent? _prepareEvent(
    String event, {
    Map<String, Object?>? properties,
    Map<String, Object?>? options,
  }) {
    if (_ignoredWhileOptedOut('posthog.capture')) return null;

    final allProperties = _enrichProperties(properties, event: event);
    final requestsPersonProcessing = _requestsPersonProcessing(properties);
    // Once an event is person-processed, all later ones are too. A value
    // passed for this event alone doesn't count.
    if (_hasPersonProcessing()) {
      _enablePersonProcessing();
    }
    return (
      properties: allProperties,
      options: _eventOptions(
        event,
        options,
        allProperties,
        requested: requestsPersonProcessing,
      ),
      timestamp: currentISOTime(),
      uuid: generateUuidV7(),
      distinctId: getDistinctId(),
      requestsPersonProcessing: requestsPersonProcessing,
    );
  }

  ({String uuid, Future<bool> queued}) _queuePrepared(
    String event,
    PostHogPreparedEvent prepared,
  ) {
    final (
      :properties,
      :options,
      :timestamp,
      :uuid,
      :distinctId,
      :requestsPersonProcessing,
    ) = prepared;
    final queued = captureStateless(distinctId, event,
        properties: properties,
        options: options,
        timestamp: timestamp,
        uuid: uuid);
    // A callback can send the event for another distinct id; its person
    // properties then belong to that person, not to the current user's
    // person processing, flags or person-properties hash.
    if (distinctId != getDistinctId()) return queued;
    _applyPersonProperties(properties,
        requestsPersonProcessing: requestsPersonProcessing);
    if (event == r'$set' || event == r'$identify') {
      final set = properties[r'$set'];
      final setOnce = properties[r'$set_once'];
      if (set is Map || setOnce is Map) {
        _recordSentPersonProperties(
          _processPersonProfile(properties, options),
          _personPropertiesHash(getDistinctId(), set, setOnce),
        );
      }
    }
    return queued;
  }

  /// Applies the person properties of a queued event with [properties]:
  /// taken from the event as queued, after the beforeSend callbacks, so a
  /// value they removed doesn't reach /flags. Person processing follows
  /// [requestsPersonProcessing], what the app captured, like the event itself
  /// and the native SDKs. An event they or the size limit dropped does
  /// neither.
  ///
  /// With [capturedAt], person properties set since then are kept.
  void _applyPersonProperties(
    Map<String, Object?> properties, {
    required bool requestsPersonProcessing,
    int? capturedAt,
  }) {
    if (requestsPersonProcessing) _enablePersonProcessing();
    final set = _asPropertyMap(properties[r'$set']);
    final setOnce = _asPropertyMap(properties[r'$set_once']);
    if (capturedAt == null) {
      _setPersonPropertiesForFlagsIfNeeded(set, setOnce);
    } else if (capturedAt > _personPropertiesResetAt) {
      final merged = {
        ...?setOnce,
        ...?set
      }..removeWhere((key, _) => (_personPropertySetAt[key] ?? 0) > capturedAt);
      if (merged.isNotEmpty) _mergePersonPropertiesForFlags(merged);
    }
  }

  /// Creates an alias for a user. An empty [alias] is ignored.
  ///
  /// The optional [options] are sent with the `$create_alias` event.
  void alias(String alias, {Map<String, Object?>? options}) {
    wrap(() {
      if (alias.trim().isEmpty) {
        logger.warn('alias was called with an empty alias. '
            'This call will be ignored.');
        return;
      }
      if (_ignoredWhileOptedOut('posthog.alias')) return;
      if (!_requirePersonProcessing('posthog.alias')) return;

      aliasStateless(alias, getDistinctId(),
          properties: _enrichProperties(null, event: r'$create_alias'),
          options: _withRegisteredOptions(options, event: r'$create_alias'));
    });
  }

  /// Adds group memberships to all later events, reloading feature flags
  /// when a group type moves to a different key.
  void _registerGroups(Map<String, Object> groups) {
    final existingGroups = _getGroups();

    register({
      r'$groups': {...existingGroups, ...groups},
    });

    if (groups.keys.any((type) => existingGroups[type] != groups[type])) {
      _reloadFeatureFlags();
    }
  }

  /// Associates the current user with a group for all later events, and
  /// sends a `$groupidentify` event with the optional [groupProperties].
  ///
  /// The group properties also feed feature flag evaluation. When the group
  /// key changes, the properties stored for the previous key are dropped and
  /// flags are reloaded. A call with an empty [groupType]
  /// or [groupKey] is ignored.
  ///
  /// The optional [options] are sent with the `$groupidentify` event.
  void group(
    String groupType,
    String groupKey, {
    Map<String, Object?>? groupProperties,
    Map<String, Object?>? options,
  }) {
    wrap(() {
      if (groupType.trim().isEmpty || groupKey.trim().isEmpty) {
        logger.warn('group was called with an empty group type or key. '
            'This call will be ignored.');
        return;
      }
      if (_ignoredWhileOptedOut('posthog.group')) return;
      if (!_requirePersonProcessing('posthog.group')) return;

      if (_getGroups()[groupType] != groupKey) {
        resetGroupPropertiesForFlags(groupType: groupType);
      }
      // Stored before the group is registered, so the flags reload a new
      // group key triggers already evaluates with them.
      if (groupProperties != null && groupProperties.isNotEmpty) {
        setGroupPropertiesForFlags({groupType: groupProperties});
      }
      _registerGroups({groupType: groupKey});

      groupIdentifyStateless(
        groupType,
        groupKey,
        distinctId: getDistinctId(),
        eventProperties: _enrichProperties(null, event: r'$groupidentify'),
        groupProperties: groupProperties,
        options: _withRegisteredOptions(options, event: r'$groupidentify'),
      );
    });
  }

  /// Person properties passed to identify() and capture() also feed flag
  /// evaluation. $set wins over $set_once for the same key.
  void _setPersonPropertiesForFlagsIfNeeded(
    Map<String, Object?>? userProperties,
    Map<String, Object?>? userPropertiesSetOnce,
  ) {
    final merged = <String, Object?>{
      ...?userPropertiesSetOnce,
      ...?userProperties,
    };
    if (merged.isEmpty) return;
    setPersonPropertiesForFlags(merged);
  }

  /// Sets person properties for feature flag evaluation, which the next
  /// flags reload sends.
  void setPersonPropertiesForFlags(Map<String, Object?> properties) {
    wrap(() {
      final now = ++_personPropertyClock;
      for (final key in properties.keys) {
        _personPropertySetAt[key] = now;
      }
      _mergePersonPropertiesForFlags(properties);
    });
  }

  void _mergePersonPropertiesForFlags(Map<String, Object?> properties) {
    final existing = getPersistedProperty<Map<String, Object?>>(
            PostHogPersistedProperty.personProperties) ??
        {};
    setPersistedProperty(
      PostHogPersistedProperty.personProperties,
      {...existing, ...toJsonMap(properties, logger)},
    );
  }

  /// Resets person properties for feature flag evaluation.
  void resetPersonPropertiesForFlags() {
    wrap(() {
      _personPropertiesResetAt = ++_personPropertyClock;
      _personPropertySetAt.clear();
      setPersistedProperty(PostHogPersistedProperty.personProperties, null);
    });
  }

  /// Sets group properties for feature flag evaluation. The /flags API
  /// accepts arbitrary JSON property values, so values are not forced to
  /// strings.
  void setGroupPropertiesForFlags(
      Map<String, Map<String, Object?>> properties) {
    wrap(() {
      final existing = getPersistedProperty<Map<String, Object?>>(
              PostHogPersistedProperty.groupProperties) ??
          {};

      final merged = <String, Object?>{...existing};
      for (final entry in properties.entries) {
        final current = merged[entry.key];
        merged[entry.key] = {
          if (current is Map)
            for (final e in current.entries) '${e.key}': e.value,
          ...toJsonMap(entry.value, logger),
        };
      }

      setPersistedProperty(PostHogPersistedProperty.groupProperties, merged);
    });
  }

  /// Resets the group properties for feature flag evaluation of
  /// [groupType], or of every group type when it is null.
  void resetGroupPropertiesForFlags({String? groupType}) {
    wrap(() {
      if (groupType == null) {
        setPersistedProperty(PostHogPersistedProperty.groupProperties, null);
        return;
      }
      final existing = getPersistedProperty<Map<String, Object?>>(
          PostHogPersistedProperty.groupProperties);
      if (existing == null || !existing.containsKey(groupType)) return;
      final remaining = {...existing}..remove(groupType);
      setPersistedProperty(PostHogPersistedProperty.groupProperties,
          remaining.isEmpty ? null : remaining);
    });
  }

  Future<void> _flagsAsync() {
    if (_loadingFlags) {
      logger.info('Feature flags are being loaded already, queuing reload.');
      // Reloads queued behind the one in flight share a single next request:
      // it sees every change made meanwhile, so it answers them all.
      return (_pendingFlagsReload ??= Completer<void>()).future;
    }
    return _doFlagsAsync();
  }

  Future<void> _doFlagsAsync() async {
    _loadingFlags = true;
    final generation = _resetGeneration;
    try {
      final distinctId = getDistinctId();
      final groupsMap = _getGroups();
      final personProperties = <String, Object?>{
        ...getDefaultPersonPropertiesForFlags(),
        ...getPersistedProperty<Map<String, Object?>>(
                PostHogPersistedProperty.personProperties) ??
            {},
      };
      final groupProperties = getPersistedProperty<Map<String, Object?>>(
              PostHogPersistedProperty.groupProperties) ??
          {};

      final timezone = getTimezone();
      final extraProperties = <String, Object?>{
        r'$anon_distinct_id': _getAnonymousId(),
        r'$device_id': _getDeviceId(),
        if (timezone != null) 'timezone': timezone,
        'geoip_disable': _disableGeoIp,
        if (_evaluationContexts?.isNotEmpty ?? false)
          'evaluation_contexts': _evaluationContexts,
      };

      final result = await getFlags(
        distinctId,
        groups: groupsMap,
        personProperties: personProperties,
        groupProperties: groupProperties.map((k, v) => MapEntry(
            k, v is Map ? Map<String, Object?>.from(v) : <String, Object?>{})),
        extraPayload: extraProperties,
      );

      if (generation != _resetGeneration) return;

      if (result is GetFlagsFailure) {
        final stored = _getStoredFlagDetails();
        _setKnownFeatureFlagDetails(PostHogFlagsStorageFormat(
          flags: stored?.flags ?? {},
          requestError: result.error,
          // A failed request says nothing about the minimal events gate.
          minimalFlagCalledEvents: stored?.minimalFlagCalledEvents,
          notLoaded: stored?.notLoaded ?? true,
        ));
        return;
      }

      final res = (result as GetFlagsSuccess).response;
      // Set before the flags are stored: listeners notified by the store
      // may already read (and report) a flag.
      _flagsLoadedFromRemote = true;

      if (res.quotaLimited?.contains(QuotaLimitedFeature.featureFlags) ==
          true) {
        // Cached flags keep serving under the quota limit.
        final stored = _getStoredFlagDetails();
        _setKnownFeatureFlagDetails(PostHogFlagsStorageFormat(
          flags: stored?.flags ?? {},
          requestId: stored?.requestId,
          evaluatedAt: stored?.evaluatedAt,
          errorsWhileComputingFlags: stored?.errorsWhileComputingFlags,
          quotaLimited: res.quotaLimited,
          minimalFlagCalledEvents: stored?.minimalFlagCalledEvents,
          notLoaded: stored?.notLoaded ?? true,
        ));
        logger.warn('[FEATURE FLAGS] Feature flags quota limit exceeded.');
        return;
      }

      var resolvedFlags = res.flags;
      if (res.errorsWhileComputingFlags) {
        final currentDetails = _getStoredFlagDetails();
        logger.info(
            'Cached feature flags: ', jsonEncode(currentDetails?.flags));

        resolvedFlags = {
          ...(currentDetails?.flags ?? {}),
          for (final entry in res.flags.entries)
            // Keep failed details for diagnostics, but never replace a
            // successful cached value with a failed evaluation.
            if (entry.value.failed != true ||
                getFeatureFlagValue(currentDetails?.flags[entry.key]) == null)
              entry.key: entry.value,
        };
      }

      // An empty response is stored too: it clears stale flags and any
      // previously recorded request error.
      _setKnownFeatureFlagDetails(PostHogFlagsStorageFormat(
        flags: resolvedFlags,
        requestId: res.requestId,
        evaluatedAt: res.evaluatedAt,
        errorsWhileComputingFlags: res.errorsWhileComputingFlags,
        quotaLimited: res.quotaLimited,
        minimalFlagCalledEvents: res.minimalFlagCalledEvents,
      ));
    } finally {
      _loadingFlags = false;

      final pending = _pendingFlagsReload;
      if (pending != null) {
        _pendingFlagsReload = null;
        logger.info('Executing pending feature flags reload.');
        final next = wrap(_flagsAsync);
        pending.complete(next);
      }
    }
  }

  void _setKnownFeatureFlagDetails(PostHogFlagsStorageFormat details) {
    wrap(() {
      setPersistedProperty(
          PostHogPersistedProperty.featureFlagDetails, details.toJson());
      _flagsRequestAnnounced = true;
      events.emit('featureflags',
          PostHogFlagsResponse(flags: details.flags).featureFlags);
    });
  }

  /// Announces the flags the client starts with, bootstrapped or cached by an
  /// earlier run, without waiting for `/flags`: once listeners can subscribe,
  /// after the constructor has returned, unless the outcome of a `/flags`
  /// request has been announced by then.
  void _announceStartupFlags() {
    if (_getStoredFlagDetails() == null) return;
    Timer.run(() => wrap(() {
          final flags = _getFeatureFlags();
          // Null once reset() has dropped them; its reload announces the next.
          if (_flagsRequestAnnounced || flags == null) return;
          events.emit('featureflags', flags);
        }));
  }

  /// Serves the enabled bootstrapped flags until the first complete `/flags`
  /// response. They replace any flags persisted by an earlier session.
  void _seedBootstrapFlags(PostHogBootstrapConfig bootstrap) {
    final bootstrapFlags = bootstrap.featureFlags;
    if (bootstrapFlags == null || bootstrapFlags.isEmpty) return;

    final flags = <String, PostHogFeatureFlagValue>{};
    for (final MapEntry(:key, :value) in bootstrapFlags.entries) {
      // Only enabled flags are served: false and '' are dropped.
      if (value == true || (value is String && value.isNotEmpty)) {
        flags[key] = value;
      } else if (value is! bool && value is! String) {
        logger.warn(
            'Ignoring bootstrapped feature flag "$key": expected a '
            'bool or a String, got',
            value.runtimeType);
      }
    }

    final payloads = <String, Object?>{};
    final details = <String, PostHogFeatureFlagDetail>{};
    for (final MapEntry(:key, :value) in flags.entries) {
      final payload = bootstrap.featureFlagPayloads?[key];
      String? encodedPayload;
      if (payload != null) {
        try {
          encodedPayload = jsonEncode(payload);
          payloads[key] = payload;
        } catch (e) {
          logger.warn(
              'Ignoring the bootstrapped payload of feature flag "$key":', e);
        }
      }
      details[key] = PostHogFeatureFlagDetail(
        key: key,
        enabled: true,
        variant: value is String ? value : null,
        metadata: encodedPayload != null
            ? PostHogFeatureFlagMetadata(payload: encodedPayload)
            : null,
      );
    }

    _bootstrappedFlags = flags;
    _bootstrappedPayloads = payloads;
    setPersistedProperty(PostHogPersistedProperty.featureFlagDetails,
        PostHogFlagsStorageFormat(flags: details).toJson());
  }

  // A persisted record of an unexpected shape must not turn every capture()
  // into a throw - the corrupted key is dropped instead.
  T? _discardingMalformed<T>(
      PostHogPersistedProperty key, T? Function() parse) {
    try {
      return parse();
    } catch (e) {
      logger.error('Discarding malformed persisted value for ${key.key}:', e);
      setPersistedProperty(key, null);
      return null;
    }
  }

  PostHogFlagsStorageFormat? _getStoredFlagDetails() {
    return _discardingMalformed(PostHogPersistedProperty.featureFlagDetails,
        () {
      final raw = getPersistedProperty<Map<String, Object?>>(
          PostHogPersistedProperty.featureFlagDetails);
      if (raw == null) return null;
      return PostHogFlagsStorageFormat.fromJson(raw,
          onMalformedFlag: (key, e) =>
              logger.warn('Skipping malformed feature flag "$key":', e));
    });
  }

  /// Gets the result for a specific feature flag, capturing
  /// `$feature_flag_called` when [sendEvent] is true, or when it is null and
  /// `sendFeatureFlagEvent` is enabled in the config.
  PostHogFeatureFlagResult? getFeatureFlagResult(
    String key, {
    bool? sendEvent,
  }) {
    final storedDetails = _getStoredFlagDetails();
    final details = storedDetails?.toResponse();
    final isQuotaLimited = storedDetails?.quotaLimited
            ?.contains(QuotaLimitedFeature.featureFlags) ==
        true;
    final featureFlag = details?.flags[key];
    final flagValue = getFeatureFlagValue(featureFlag);
    final shouldSendEvent = (sendEvent ?? _sendFeatureFlagEvent) &&
        !optedOut &&
        !(_flagCallReported[key]?.contains(flagValue) ?? false);

    if (shouldSendEvent) {
      final errors = <String>[];
      if (storedDetails?.requestError != null) {
        final reqError = storedDetails!.requestError!;
        switch (reqError.type) {
          case FeatureFlagRequestErrorType.timeout:
            errors.add(FeatureFlagErrorType.timeout.value);
          case FeatureFlagRequestErrorType.apiError:
            if (reqError.statusCode != null) {
              errors.add(FeatureFlagErrorType.apiError(reqError.statusCode!));
            }
          case FeatureFlagRequestErrorType.connectionError:
            errors.add(FeatureFlagErrorType.connectionError.value);
          case FeatureFlagRequestErrorType.unknownError:
            errors.add(FeatureFlagErrorType.unknownError.value);
        }
      } else if (storedDetails != null) {
        if (storedDetails.errorsWhileComputingFlags == true) {
          errors.add(FeatureFlagErrorType.errorsWhileComputing.value);
        }
        // A value answered from the cache is a valid answer: the quota state
        // is only an error when there is nothing to serve.
        if (flagValue == null) {
          if (isQuotaLimited) {
            errors.add(FeatureFlagErrorType.quotaLimited.value);
          } else if (featureFlag == null) {
            errors.add(FeatureFlagErrorType.flagMissing.value);
          }
        }
      }

      if (featureFlag?.failed == true) {
        errors.add(FeatureFlagErrorType.evaluationFailed.value);
      }
      final featureFlagError = errors.isNotEmpty ? errors.join(',') : null;

      (_flagCallReported[key] ??= {}).add(flagValue);

      final bootstrappedValue = _bootstrappedFlags[key];
      final captureProperties = <String, Object?>{
        r'$feature_flag': key,
        r'$feature_flag_response': flagValue,
        ...maybeAdd(r'$feature_flag_id', featureFlag?.metadata?.id),
        ...maybeAdd(r'$feature_flag_version', featureFlag?.metadata?.version),
        ...maybeAdd(r'$feature_flag_reason',
            featureFlag?.reason?.description ?? featureFlag?.reason?.code),
        ...maybeAdd(r'$feature_flag_request_id', details?.requestId),
        ...maybeAdd(r'$feature_flag_evaluated_at', details?.evaluatedAt),
        ...maybeAdd(r'$feature_flag_error', featureFlagError),
        ...maybeAdd(r'$feature_flag_has_experiment',
            featureFlag?.metadata?.hasExperiment),
        if (bootstrappedValue != null) ...{
          r'$feature_flag_bootstrapped_response': bootstrappedValue,
          ...maybeAdd(r'$feature_flag_bootstrapped_payload',
              _bootstrappedPayloads[key]),
          r'$used_bootstrap_value': !_flagsLoadedFromRemote,
        },
      };

      capture(r'$feature_flag_called', properties: captureProperties);
    }

    return _toFlagResult(key, featureFlag);
  }

  PostHogFeatureFlagResult? _toFlagResult(
      String key, PostHogFeatureFlagDetail? featureFlag) {
    final flagValue = getFeatureFlagValue(featureFlag);
    if (flagValue == null) return null;

    // Payloads only accompany enabled flags.
    final rawPayload =
        featureFlag?.enabled == true ? featureFlag?.metadata?.payload : null;
    final payload = rawPayload != null
        ? parsePayload(rawPayload,
            onMalformed: (e) => logger.warn(
                'The payload of feature flag "$key" is not valid JSON, '
                'returning no payload:',
                e))
        : null;
    return PostHogFeatureFlagResult(
      key: key,
      enabled: flagValue is String ? flagValue.isNotEmpty : flagValue as bool,
      variant: flagValue is String ? flagValue : null,
      payload: payload,
    );
  }

  /// Gets the results of all loaded feature flags without capturing
  /// `$feature_flag_called`. Returns null when no flags have been loaded.
  List<PostHogFeatureFlagResult>? getAllFeatureFlagResults() {
    final flags = _getLoadedFlagDetails()?.toResponse().flags;
    if (flags == null) return null;
    return [
      for (final MapEntry(:key, :value) in flags.entries)
        if (_toFlagResult(key, value) case final result?) result,
    ];
  }

  /// Gets a feature flag value, capturing `$feature_flag_called` when
  /// [sendEvent] is true, or when it is null and `sendFeatureFlagEvent` is
  /// enabled in the config.
  ///
  /// Returns null if the flag does not exist or has not been loaded.
  PostHogFeatureFlagValue? getFeatureFlag(String key, {bool? sendEvent}) {
    final result = getFeatureFlagResult(key,
        sendEvent: sendEvent ?? _sendFeatureFlagEvent);
    if (result == null) return null;
    return result.variant ?? result.enabled;
  }

  Map<String, PostHogFeatureFlagValue>? _getFeatureFlags() =>
      _getLoadedFlagDetails()?.toResponse().featureFlags;

  PostHogFlagsStorageFormat? _getLoadedFlagDetails() {
    final stored = _getStoredFlagDetails();
    return stored == null || stored.notLoaded ? null : stored;
  }

  /// Checks if a feature flag is enabled.
  bool? isFeatureEnabled(String key, {bool? sendEvent}) {
    final response = getFeatureFlag(key, sendEvent: sendEvent);
    if (response == null) return null;
    if (response is bool) return response;
    return (response as String).isNotEmpty;
  }

  void _reloadFeatureFlags() {
    wrap(() => _flagsAsync().catchError((Object e) {
          logger.info('Error reloading feature flags', e);
        }));
  }

  /// Reloads feature flags. Completes when they are loaded, or when the
  /// request failed; the failure is recorded for `$feature_flag_called`.
  Future<void> reloadFeatureFlagsAsync() async {
    await wrap(_flagsAsync);
  }

  /// The enabled flags currently served, and whether the latest load failed.
  PostHogFeatureFlagsLoaded featureFlagsLoaded() => PostHogFeatureFlagsLoaded(
        variants: _getFeatureFlags() ?? const {},
        errorsLoading: _getStoredFlagDetails()?.requestError != null,
      );

  /// Registers a callback for when feature flags are loaded. A callback
  /// registered right after the client is created also hears about the flags
  /// it starts with, bootstrapped or cached. Returns an unsubscribe function.
  void Function() onFeatureFlags(void Function() callback) =>
      events.on('featureflags', (_) => callback());

  bool _isIdentified() =>
      getPersistedProperty<String>(PostHogPersistedProperty.personMode) ==
      'identified';

  Map<String, String> _getGroups() {
    final groups = props[r'$groups'];
    if (groups is! Map) return {};
    return {
      for (final entry in groups.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }

  bool _requestsPersonProcessing(Map<String, Object?>? properties) =>
      _personProfiles != PostHogPersonProfiles.never &&
      (_isNonEmptyMap(properties?[r'$set']) ||
          _isNonEmptyMap(properties?[r'$set_once']));

  bool _hasPersonProcessing() {
    if (_personProfiles == PostHogPersonProfiles.always) return true;
    if (_personProfiles == PostHogPersonProfiles.never) return false;
    if (_aiEventsRequestingPerson > 0) return true;

    final isIdentified = _isIdentified();
    final hasGroups = _getGroups().isNotEmpty;
    final personProcessingEnabled = getPersistedProperty<bool>(
            PostHogPersistedProperty.enablePersonProcessing) ==
        true;

    return isIdentified || hasGroups || personProcessingEnabled;
  }

  bool _requirePersonProcessing(String functionName) {
    if (_personProfiles == PostHogPersonProfiles.never) {
      logger.error(
          '$functionName was called, but personProfiles is set to "never". This call will be ignored.');
      return false;
    }

    _enablePersonProcessing();
    return true;
  }

  void _enablePersonProcessing() {
    // capture() lands here for every person-processed event: the flag is
    // written only when it changes.
    if (getPersistedProperty<bool>(
            PostHogPersistedProperty.enablePersonProcessing) ==
        true) {
      return;
    }
    setPersistedProperty(PostHogPersistedProperty.enablePersonProcessing, true);
  }

  /// Event-producing calls do nothing while opted out: groups and person
  /// properties must not change without the event that reports them.
  /// [identify] is the exception the spec carves out, and handles opt-out
  /// itself.
  bool _ignoredWhileOptedOut(String functionName) {
    if (!optedOut) return false;
    logger.info(
        '$functionName was called while opted out. This call will be ignored.');
    return true;
  }

  /// Sets properties on the person profile. They also feed feature flag
  /// evaluation from the next flags reload on.
  ///
  /// The optional [options] are sent with the `$set` event.
  void setPersonProperties({
    Map<String, Object?>? userPropertiesToSet,
    Map<String, Object?>? userPropertiesToSetOnce,
    Map<String, Object?>? options,
  }) {
    wrap(() {
      final isSetEmpty =
          userPropertiesToSet == null || userPropertiesToSet.isEmpty;
      final isSetOnceEmpty =
          userPropertiesToSetOnce == null || userPropertiesToSetOnce.isEmpty;
      if (isSetEmpty && isSetOnceEmpty) return;

      if (_ignoredWhileOptedOut('posthog.setPersonProperties')) return;
      if (!_requirePersonProcessing('posthog.setPersonProperties')) return;

      final hash = _personPropertiesHash(
          getDistinctId(), userPropertiesToSet, userPropertiesToSetOnce);

      // A personless `$set` doesn't update the person, so it is never a
      // duplicate.
      final processPerson = _processPersonProfile(
          null, _withRegisteredOptions(options, event: r'$set'));
      if (_cachedPersonProperties == hash &&
          (processPerson == null || processPerson == true)) {
        logger.info(
            'A duplicate setPersonProperties call was made. It has been ignored.');
        return;
      }

      final mergedProperties = {
        ...(userPropertiesToSetOnce ?? {}),
        ...(userPropertiesToSet ?? {}),
      };
      setPersonPropertiesForFlags(mergedProperties);

      capture(r'$set',
          properties: {
            r'$set': userPropertiesToSet ?? {},
            r'$set_once': userPropertiesToSetOnce ?? {},
          },
          options: options);
    });
  }

  static String _personPropertiesHash(
    String distinctId,
    Object? set,
    Object? setOnce,
  ) {
    Map<String, Object?>? asMap(Object? value) {
      if (value is! Map || value.isEmpty) return null;
      return {
        for (final entry in value.entries) entry.key.toString(): entry.value,
      };
    }

    return getPersonPropertiesHash(distinctId, asMap(set), asMap(setOnce));
  }

  static bool _isNonEmptyMap(Object? value) => value is Map && value.isNotEmpty;

  /// The event's person-processing setting: the option wins over the
  /// property.
  static Object? _processPersonProfile(
    Map<String, Object?>? properties,
    Map<String, Object?>? options,
  ) =>
      options?['process_person_profile'] ??
      properties?[r'$process_person_profile'];

  void _recordSentPersonProperties(Object? processPerson, String hash) {
    if (processPerson == null || processPerson == true) {
      _cachedPersonProperties = hash;
    } else {
      // Any other value may be personless, so the stored hash no longer
      // matches the person (PostHog/sdk-specs#208).
      _cachedPersonProperties = null;
    }
  }

  static Map<String, Object>? _asPropertyMap(Object? value) {
    if (value is! Map) return null;
    return {
      for (final entry in value.entries)
        if (entry.value != null) entry.key.toString(): entry.value as Object,
    };
  }
}
