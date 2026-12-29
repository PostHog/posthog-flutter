import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show SynchronousFuture, debugPrint;
import 'package:meta/meta.dart';

import '../posthog_config.dart';
import '../posthog_flutter_version.dart';
import 'capture_v1.dart';
import 'event_emitter.dart';
import 'feature_flag_utils.dart';
import 'feature_flags.dart';
import 'file_storage.dart';
import 'logger.dart';
import 'persistence.dart';
import 'queue_worker.dart';
import 'utils/utils.dart';
import 'uuid.dart';

/// HTTP error during PostHog fetch.
class PostHogFetchHttpError implements Exception {
  final int status;
  final String responseBody;
  final int reqByteLength;
  final Duration? retryAfter;

  PostHogFetchHttpError(this.status, this.responseBody, this.reqByteLength,
      {this.retryAfter});

  /// Leaves out [responseBody]: capture's error details can echo request
  /// values.
  @override
  String toString() => 'PostHogFetchHttpError: status=$status, '
      'reqByteLength=$reqByteLength';
}

/// Network error during PostHog fetch.
class PostHogFetchNetworkError implements Exception {
  final Object? cause;
  PostHogFetchNetworkError(this.cause);

  @override
  String toString() => 'PostHogFetchNetworkError: $cause';
}

/// Network failures and the retriable capture v1 statuses are worth
/// retrying; any other status will fail the same way again.
bool _isTransientCaptureError(Object err) =>
    err is PostHogFetchNetworkError ||
    (err is PostHogFetchHttpError && isRetriableCaptureV1Status(err.status));

/// Only transport failures and gateway errors are worth retrying for
/// `/flags`: any other status is the server's answer for this evaluation.
/// A refused connection is the server's answer too, so it is not retried.
bool _isRetryableFlagsError(Object err) =>
    (err is PostHogFetchNetworkError && !_isConnectionRefused(err.cause)) ||
    (err is PostHogFetchHttpError && (err.status == 502 || err.status == 504));

/// The largest fraction a capture retry wait moves either way, so clients
/// refused together don't all come back at the same moment.
const _retryJitter = 0.25;

/// The wait before capture is sent again after the [attempt]-th failure in a
/// row: 1 second doubling up to 30 seconds, scaled by a jitter factor in
/// `[1 - _retryJitter, 1 + _retryJitter)` drawn from [jitterUnit] and capped
/// again. A server [retryAfter], capped at 30 seconds, is a floor applied
/// after the jitter, so a retry never comes earlier than the server asked.
/// A [jitterUnit] outside `[0, 1)` leaves the delay unjittered.
@visibleForTesting
Duration captureRetryDelay({
  required int attempt,
  required double jitterUnit,
  Duration? retryAfter,
}) {
  const initialMs = 1000.0;
  const maxMs = 30000.0;
  final computed =
      min(initialMs * pow(2, (attempt < 1 ? 1 : attempt) - 1), maxMs);
  final factor = jitterUnit >= 0 && jitterUnit < 1
      ? 1 - _retryJitter + 2 * _retryJitter * jitterUnit
      : 1.0;
  final jittered = min(computed * factor, maxMs).round();
  final floor = min(retryAfter?.inMilliseconds ?? 0, maxMs.toInt());
  return Duration(milliseconds: jittered > floor ? jittered : floor);
}

/// `ECONNREFUSED` on macOS and Linux; Windows reports `WSAECONNREFUSED`
/// (10061) or `ERROR_CONNECTION_REFUSED` (1225).
const _connectionRefusedCodes = {61, 111, 10061, 1225};

bool _isConnectionRefused(Object? cause) =>
    cause is SocketException &&
    _connectionRefusedCodes.contains(cause.osError?.errorCode);

/// Base stateless PostHog client: the queue of events, consent, super
/// properties and the requests to PostHog.
abstract class PostHogCoreStateless {
  final String _apiKey;
  final String _host;
  final Duration _flushInterval;
  final PostHogCompression _compression;

  /// Analytics events, sent to [captureV1Path].
  late final _CaptureLane _analytics;

  /// AI events, sent to [captureV1AiPath] from a queue of their own.
  late final _CaptureLane _ai;

  final bool _defaultOptIn;

  /// How long a request may go without progress: connecting, a chunk of
  /// the body taken by the socket, the response headers, or a chunk of the
  /// response body. A slow but moving upload never times out.
  static const _requestTimeout = Duration(seconds: 10);

  /// How long the response body may take in total, so a body that trickles
  /// in without end can't hold the flush.
  static const _responseBodyTimeout = Duration(seconds: 30);

  /// The size of the body chunks handed to the socket, each one progress.
  static const _bodyChunkSize = 64 * 1024;

  // A flags request is retried only after a network error or a gateway
  // timeout. A batch is not retried within a flush: the queue backs off.
  final int _flagsRetryCount;
  static const _flagsRetryDelay = Duration(milliseconds: 300);
  static const _flagsMaxRetryDelay = Duration(seconds: 30);

  /// The [_CaptureLane.failedFlushes] at which the backoff reaches its 30
  /// second cap.
  static const _maxBackoffStep = 6;

  /// How many same-origin 307/308 redirects a capture request follows.
  static const _maxCaptureRedirects = 5;

  /// The source of the backoff jitter: a uniform value in `[0, 1)`.
  @visibleForTesting
  double Function() jitterUnit = Random().nextDouble;

  /// The latest consent decision made through this client. It wins over the
  /// stored one: [clearPersistedOptOut] removes the stored decision while
  /// this client keeps honoring it, and a decision the storage cannot
  /// persist must still apply.
  bool? _optedOutDecision;

  @protected
  late final SimpleEventEmitter events;

  /// Set by [close]: later calls are ignored, the periodic flush stops, and
  /// a failed request is not retried.
  bool _closed = false;
  @protected
  late final CoreLogger logger;
  void Function()? _removeDebugCallback;

  /// Where the client keeps its state and the events waiting to be sent.
  @protected
  final FileStorage storage;

  /// The queue's length once it has reached the analytics lane's `flushAt`,
  /// else null: below it the queue is ordinary batching, not a backlog worth
  /// reporting.
  @protected
  int? get backedUpQueueLength {
    final length = storage.queue.length;
    return length > 0 && length >= _analytics.flushAt ? length : null;
  }

  final _httpClient = HttpClient()
    ..connectionTimeout = PostHogCoreStateless._requestTimeout;

  PostHogCoreStateless(
    PostHogConfig config, {
    required this.storage,
  })  : _apiKey = config.projectToken,
        _host = removeTrailingSlash(config.host),
        _flushInterval = config.flushInterval,
        _compression = config.compression,
        _flagsRetryCount = config.featureFlagRequestMaxRetries < 0
            ? 0
            : config.featureFlagRequestMaxRetries,
        _defaultOptIn = !config.optOut {
    logger = CoreLogger(_logMsgIfDebug);
    events = SimpleEventEmitter(
        onListenerError: (e) => logger.warn('Error in event listener:', e));
    storage.logger = logger;
    storage.worker.logger = logger;
    if (config.debug) {
      debug(true);
    }

    final flushAt = config.flushAt < 1 ? 1 : config.flushAt;
    final maxBatchSize = config.maxBatchSize < 1 ? 1 : config.maxBatchSize;
    _analytics = _CaptureLane(
      path: captureV1Path,
      queue: storage.queue,
      flushAt: flushAt,
      maxBatchSize: maxBatchSize,
      maxQueueSize: config.maxQueueSize < 1 ? 1 : config.maxQueueSize,
      compression: config.compression,
      timeout: _requestTimeout,
    );
    final aiMaxQueueSize = config.captureAiMaxQueueSize ?? 0;
    final aiTimeout = config.captureAiTimeout ?? Duration.zero;
    final aiMaxEventBytes = config.captureAiMaxEventBytes ?? 0;
    if (aiMaxEventBytes > captureAiCapCeilingBytes) {
      logger.warn('captureAiMaxEventBytes $aiMaxEventBytes is over the '
          '$captureAiCapCeilingBytes byte ceiling, using the ceiling.');
    }
    _ai = _CaptureLane(
      path: captureV1AiPath,
      queue: storage.aiQueue,
      flushAt: flushAt,
      maxBatchSize: maxBatchSize,
      maxQueueSize:
          aiMaxQueueSize > 0 ? aiMaxQueueSize : captureAiDefaultMaxQueueSize,
      compression: config.captureAiCompression ?? PostHogCompression.gzip,
      timeout: aiTimeout > Duration.zero ? aiTimeout : captureAiDefaultTimeout,
      aiLimit: _AiEventLimit(
        option: aiMaxEventBytes > 0
            ? min(aiMaxEventBytes, captureAiCapCeilingBytes)
            : null,
        learnedCap: inCaptureAiCapRange(_storedAiCaps[_apiKey]),
      ),
      maxQueueBytes: captureAiMaxQueueBytes,
    );
    _warnIfCapBelowOption(_ai.aiLimit!);

    for (final lane in [_analytics, _ai]) {
      final queue = lane.queue;
      final overflow = queue.length - lane.maxQueueSize;
      if (overflow > 0) {
        queue.removeOldest(overflow);
      }
      final maxQueueBytes = lane.maxQueueBytes;
      if (maxQueueBytes != null) queue.removeOldestOver(maxQueueBytes);

      // Events left over from a previous run go out with the first periodic
      // flush instead of waiting for the next capture.
      if (queue.length > 0) {
        _scheduleFlush(lane);
      }
    }
  }

  bool get _isDebug => _removeDebugCallback != null;

  void _logMsgIfDebug(void Function() fn) {
    if (_isDebug) {
      fn();
    }
  }

  /// Runs [fn] and returns its result, or skips it and returns null when
  /// the client is closed.
  @protected
  T? wrap<T>(T Function() fn) {
    if (_closed) {
      logger.info('The client is closed, ignoring the call.');
      return null;
    }
    return fn();
  }

  /// Gets common event properties.
  @protected
  Map<String, Object?> getCommonEventProperties() => const {};

  @protected
  T? getPersistedProperty<T>(PostHogPersistedProperty key) {
    return storage.getProperty<T>(key);
  }

  @protected
  void setPersistedProperty<T>(PostHogPersistedProperty key, T? value) {
    storage.setProperty<T>(key, value);
  }

  /// Whether the user has opted out.
  bool get optedOut =>
      _optedOutDecision ??
      getPersistedProperty<bool>(PostHogPersistedProperty.optedOut) ??
      // Unknown consent while the store is unreadable: fail closed.
      (storage.isDegraded || !_defaultOptIn);

  /// Opt in to tracking.
  void optIn() {
    wrap(() => _decideOptOut(false));
  }

  /// Opt out of tracking.
  void optOut() {
    wrap(() => _decideOptOut(true));
  }

  void _decideOptOut(bool optedOut) {
    _optedOutDecision = optedOut;
    setPersistedProperty(PostHogPersistedProperty.optedOut, optedOut);
    if (optedOut) {
      // Nothing leaves the device after opt-out, including events queued
      // before it. A batch already in flight cannot be recalled, but
      // _doFlush stops before sending the next one.
      for (final lane in [_analytics, _ai]) {
        lane.queue.removeOldest(lane.queue.length);
        lane.retryIds = null;
        lane.pendingIdentity = null;
        lane.clearFlushTimer();
      }
    }
  }

  /// Removes the persisted consent decision, so the next client starts from
  /// the configured default. This client keeps honoring the decision until
  /// it is recreated: a reset never silently re-enables tracking.
  @protected
  void clearPersistedOptOut() {
    _optedOutDecision = optedOut;
    setPersistedProperty(PostHogPersistedProperty.optedOut, null);
  }

  /// Enables or disables debug mode.
  void debug(bool enabled) {
    _removeDebugCallback?.call();
    _removeDebugCallback = null;

    if (enabled) {
      _removeDebugCallback = events.onAny((event, payload) {
        // Logged without their properties where they happen, see [_enqueue]
        // and [_sendBatch]: properties can hold prompts and media.
        if (event != 'capture' && event != 'flush') {
          logger.info(event, payload);
        }
      });
    }
  }

  Map<String, Object?> _buildPayload({
    required String distinctId,
    required String event,
    required Map<String, Object?> properties,
  }) {
    // The properties come complete, the SDK's included: nothing is added
    // here, so a property the beforeSend callbacks removed stays removed.
    var eventProperties = {...properties};
    if (event == r'$feature_flag_called' &&
        eventProperties[r'$feature_flag_has_experiment'] == false &&
        isMinimalFlagCalledEventsEnabled()) {
      eventProperties = {
        for (final entry in eventProperties.entries)
          if (minimalFeatureFlagCalledProperties.contains(entry.key))
            entry.key: entry.value,
      };
    }
    return {
      'distinct_id': distinctId,
      'event': event,
      'properties': eventProperties,
    };
  }

  /// Whether the server asked for minimal `$feature_flag_called` events.
  @protected
  bool isMinimalFlagCalledEventsEnabled();

  @protected
  void identifyStateless(
    String distinctId, {
    required Map<String, Object?> properties,
    Map<String, Object?>? options,
  }) {
    _enqueue(
      _analytics,
      'identify',
      _buildPayload(
        distinctId: distinctId,
        event: r'$identify',
        properties: properties,
      ),
      options: options,
    );
  }

  /// Queues [event] and returns its uuid, with whether the queue keeps it.
  @protected
  ({String uuid, Future<bool> queued}) captureStateless(
    String distinctId,
    String event, {
    required Map<String, Object?> properties,
    Map<String, Object?>? options,
    String? timestamp,
    String? uuid,
  }) =>
      _enqueue(
        _analytics,
        'capture',
        _buildPayload(
          distinctId: distinctId,
          event: event,
          properties: properties,
        ),
        options: options,
        timestamp: timestamp,
        uuid: uuid,
      );

  /// Queues [event] on the AI queue, and completes with its uuid, or null
  /// when it is over the AI event size limit and so not queued.
  @protected
  Future<String?> captureAiStateless(
    String distinctId,
    String event, {
    required Map<String, Object?> properties,
    Map<String, Object?>? options,
    String? timestamp,
    String? uuid,
  }) {
    final enqueued = _enqueue(
      _ai,
      'capture',
      _buildPayload(
        distinctId: distinctId,
        event: event,
        properties: properties,
      ),
      options: options,
      timestamp: timestamp,
      uuid: uuid,
    );
    return enqueued.queued.then((kept) => kept ? enqueued.uuid : null);
  }

  @protected
  void aliasStateless(
    String alias,
    String distinctId, {
    required Map<String, Object?> properties,
    Map<String, Object?>? options,
  }) {
    _enqueue(
      _analytics,
      'alias',
      _buildPayload(
        distinctId: distinctId,
        event: r'$create_alias',
        properties: {
          ...properties,
          'distinct_id': distinctId,
          'alias': alias,
        },
      ),
      options: options,
    );
  }

  @protected
  void groupIdentifyStateless(
    String groupType,
    String groupKey, {
    required String distinctId,
    required Map<String, Object?> eventProperties,
    Map<String, Object?>? groupProperties,
    Map<String, Object?>? options,
  }) {
    _enqueue(
      _analytics,
      'capture',
      _buildPayload(
        distinctId: distinctId,
        event: r'$groupidentify',
        properties: {
          r'$group_type': groupType,
          r'$group_key': groupKey,
          r'$group_set': groupProperties ?? {},
          ...eventProperties,
        },
      ),
      options: options,
    );
  }

  @protected
  Future<GetFlagsResult> getFlags(
    String distinctId, {
    required Map<String, Object> groups,
    // The /flags API accepts arbitrary JSON property values (bool/int/...),
    // so the parameters must not force String values.
    required Map<String, Object?> personProperties,
    required Map<String, Map<String, Object?>> groupProperties,
    required Map<String, Object?> extraPayload,
  }) async {
    final url = '$_host/flags/?v=2&config=true';

    final requestData = <String, Object?>{
      'token': _apiKey,
      'distinct_id': distinctId,
      'groups': groups,
      'person_properties': personProperties,
      'group_properties': groupProperties,
      ...extraPayload,
    };

    logger.info('Flags URL', url);

    try {
      final response = await _fetchWithRetry(
        url,
        jsonEncodeWellFormed(requestData),
        retryCount: _flagsRetryCount,
        retryDelay: _flagsRetryDelay,
        maxRetryDelay: _flagsMaxRetryDelay,
        retryCheck: _isRetryableFlagsError,
      );
      final json = jsonDecode(response) as Map<String, Object?>;
      return GetFlagsSuccess(parseFlagsResponse(json,
          onMalformedFlag: (key, e) =>
              logger.warn('Skipping malformed feature flag "$key":', e)));
    } catch (e) {
      events.emit('error', e);
      return GetFlagsFailure(_categorizeRequestError(e));
    }
  }

  FeatureFlagRequestError _categorizeRequestError(Object error) {
    if (error is PostHogFetchHttpError) {
      return FeatureFlagRequestError(
          type: FeatureFlagRequestErrorType.apiError, statusCode: error.status);
    }
    if (error is PostHogFetchNetworkError) {
      if (error.cause is TimeoutException) {
        return const FeatureFlagRequestError(
            type: FeatureFlagRequestErrorType.timeout);
      }
      return const FeatureFlagRequestError(
          type: FeatureFlagRequestErrorType.connectionError);
    }
    return const FeatureFlagRequestError(
        type: FeatureFlagRequestErrorType.unknownError);
  }

  @protected
  Map<String, Object?> get props {
    return getPersistedProperty<Map<String, Object?>>(
            PostHogPersistedProperty.props) ??
        {};
  }

  void register(Map<String, Object?> properties) {
    wrap(() {
      setPersistedProperty(PostHogPersistedProperty.props,
          {...props, ...toJsonMap(properties, logger)});
    });
  }

  void unregister(String property) {
    wrap(() {
      final updated = {...props}..remove(property);
      setPersistedProperty(PostHogPersistedProperty.props, updated);
    });
  }

  @protected
  Map<String, Object?> get registeredOptions {
    return getPersistedProperty<Map<String, Object?>>(
            PostHogPersistedProperty.registeredOptions) ??
        {};
  }

  void registerOptions(Map<String, Object?> options) {
    wrap(() {
      setPersistedProperty(PostHogPersistedProperty.registeredOptions,
          {...registeredOptions, ...toJsonMap(options, logger)});
    });
  }

  void unregisterOptions(String key) {
    wrap(() {
      final updated = {...registeredOptions}..remove(key);
      setPersistedProperty(PostHogPersistedProperty.registeredOptions, updated);
    });
  }

  /// The AI event caps capture reported, by project token.
  ///
  /// Read back from JSON, so only entries that are integers are kept.
  Map<String, int> get _storedAiCaps => {
        if (storage
                .getProperty<Map>(PostHogPersistedProperty.captureAiEventCaps)
            case final Map stored)
          for (final MapEntry(:key, :value) in stored.entries)
            if (key is String && value is int) key: value,
      };

  /// Learns [cap], when it is valid, as the AI event cap of this project:
  /// it replaces the one learned before, raising or lowering it, and is kept
  /// for the next run.
  void _observeAiCap(_AiEventLimit limit, int? cap) {
    if (cap == null || cap == limit.learnedCap) return;
    limit.learnedCap = cap;
    storage.setProperty(PostHogPersistedProperty.captureAiEventCaps,
        {..._storedAiCaps, _apiKey: cap});
    _warnIfCapBelowOption(limit);
  }

  void _warnIfCapBelowOption(_AiEventLimit limit) {
    final option = limit.option;
    final cap = limit.learnedCap;
    if (option == null || cap == null || cap >= option || limit.warned) return;
    limit.warned = true;
    logger.warn('captureAiMaxEventBytes is $option bytes but this project\'s '
        'cap is $cap; larger AI events lose their content.');
  }

  /// Queues [message] on [lane], with [uuid] or a new one, and returns its
  /// uuid, with whether the queue keeps it: the AI queue removes the content
  /// of an event over its size limit, and drops it when none is left to
  /// remove. Its capture v1 [options] are queued with it; the legacy option
  /// properties are converted only when the request is built, see
  /// [captureV1Event].
  ({String uuid, Future<bool> queued}) _enqueue(
    _CaptureLane lane,
    String type,
    Map<String, Object?> message, {
    Map<String, Object?>? options,
    String? timestamp,
    String? uuid,
  }) {
    final prepared = <String, Object?>{
      ...message,
      if (message['properties'] case final Map properties)
        'properties': _serializableProperties(properties),
      if (options != null && options.isNotEmpty)
        'options': _serializableProperties(options),
      'type': type,
      'library': postHogFlutterSdkName,
      'library_version': postHogFlutterVersion,
      'timestamp': timestamp ?? currentISOTime(),
      'uuid': uuid ?? generateUuidV7(),
    };

    final queue = lane.queue;
    final maxEventBytes = lane.maxEventBytes;
    // An event that can still be dropped for its size makes room only once
    // it is kept, so that it never displaces an older one for nothing.
    if (maxEventBytes == null) _makeRoom(lane, queued: queue.length + 1);
    var queuedEvent = prepared;
    int? bytesWithContent;
    // An AI event over the limit is queued without its content, in its own
    // place in the queue.
    Future<Map<String, Object?>?> shrink(int? bytes) {
      if (!hasAiContent(prepared)) return SynchronousFuture(null);
      bytesWithContent = bytes;
      return _sentPropertiesBytes(prepared).then((before) =>
          queuedEvent = withoutAiContent(prepared, bytesBefore: before)!);
    }

    final queued = queue
        .add(prepared, maxBytes: maxEventBytes, shrink: lane.ai ? shrink : null)
        .then<bool>((result) {
      if (result == queueWriteEvicted) return false;
      if (result.tooLarge) {
        // Name and size only: AI properties can hold prompts and media.
        logger.warn('Dropping AI event ${message['event']} of '
            '${result.bytes} bytes, over the $maxEventBytes byte limit.');
        return false;
      }
      if (bytesWithContent case final bytes?) {
        // Name and size only: AI properties can hold prompts and media.
        _warnContentRemoved(
            message['event'], bytes, 'over the $maxEventBytes byte limit');
      }
      logger.info('$type ${message['event']} queued for ${lane.path}, '
          '${result.bytes} bytes.');
      if (maxEventBytes != null &&
          queue.removeOldestMeasuredOver(lane.maxQueueSize) > 0) {
        logger.warn('Queue is full, the oldest event is dropped.');
      }
      final maxQueueBytes = lane.maxQueueBytes;
      if (maxQueueBytes != null && queue.removeOldestOver(maxQueueBytes) > 0) {
        logger.warn('Queue is over $maxQueueBytes bytes, the oldest events '
            'are dropped.');
      }

      events.emit(type, queuedEvent);

      // A full request's worth of bytes flushes like flushAt does, so large
      // events go out before the queue starts dropping them.
      // The count is checked again: a flush that ran into this event while it
      // was written ended without it.
      if (queue.byteCount >= captureV1MaxBatchBytes ||
          queue.length >= lane.flushAt) {
        _flushBackground(lane);
      }
      return true;
    }, onError: (Object e) {
      logger.error('Failed to queue an event:', e);
      return false;
    });

    // Events over the limit before they are even measured would be evicted
    // once they are, unless enough of the newer ones turn out too large.
    if (maxEventBytes != null &&
        queue.removeOldestUnsentOver(lane.maxQueueSize,
                maxBytes: lane.maxQueueBytes) >
            0) {
      logger.warn('Queue is full, the oldest event is dropped.');
    }

    if (queue.length >= lane.flushAt) _flushBackground(lane);
    _scheduleFlush(lane);
    return (uuid: prepared['uuid'] as String, queued: queued);
  }

  /// Drops the oldest events of [lane] when [queued] events are over its
  /// limit.
  void _makeRoom(_CaptureLane lane, {required int queued}) {
    final overflow = queued - lane.maxQueueSize;
    if (overflow > 0) {
      lane.queue.removeOldest(overflow);
      logger.warn('Queue is full, the oldest event is dropped.');
    }
  }

  /// The event properties as they are queued and sent: values JSON cannot
  /// represent are converted, and null-valued object members are left out,
  /// as the capture spec requires. Null keeps its meaning only in the
  /// `$feature_flag_response` of a flag that has no value.
  Map<String, Object?> _serializableProperties(
          Map<Object?, Object?> properties) =>
      {
        for (final MapEntry(:key, :value) in properties.entries)
          if (toJsonValue(value, logger, dropNullMembers: true)
              case final converted
              when converted != null || key == r'$feature_flag_response')
            '$key': converted,
      };

  void _scheduleFlush(_CaptureLane lane) {
    if (!_closed &&
        lane.retryAfterTimer == null &&
        _flushInterval > Duration.zero &&
        lane.flushTimer == null) {
      lane.flushTimer = Timer(_flushInterval, () {
        // Cleared first: a timer firing during a flush in flight only joins
        // that flush, and a stale reference would block every later re-arm.
        lane.flushTimer = null;
        _flushBackground(lane);
      });
    }
  }

  /// Counts one more failed flush of [lane] and stops sending its events
  /// for the backoff it calls for, at least the server's [retryAfter].
  void _backOff(_CaptureLane lane, Duration? retryAfter) {
    if (lane.failedFlushes < _maxBackoffStep) lane.failedFlushes++;
    _pauseFlush(
        lane,
        captureRetryDelay(
          attempt: lane.failedFlushes,
          jitterUnit: jitterUnit(),
          retryAfter: retryAfter,
        ));
  }

  /// Stops sending the events of [lane] for [delay].
  void _pauseFlush(_CaptureLane lane, Duration delay) {
    lane.clearFlushTimer();
    lane.retryAfterTimer?.cancel();
    lane.retryAfterTimer = Timer(delay, () {
      lane.retryAfterTimer = null;
      if (!_closed && _flushInterval > Duration.zero && lane.queue.length > 0) {
        _flushBackground(lane);
      }
    });
  }

  void _flushBackground(_CaptureLane lane) {
    _flushLane(lane).catchError((e) {
      logger.error('Error while flushing PostHog ${lane.path}', e);
    });
  }

  /// How many events are waiting to be sent, AI events included.
  @protected
  int get queuedEventCount => _analytics.queue.length + _ai.queue.length;

  /// Flushes the queues of pending events and AI events.
  /// If a flush is already in progress, returns the existing future to avoid
  /// concurrent flushes sending duplicate events.
  Future<void> flush() async {
    await Future.wait([_flushLane(_analytics), _flushLane(_ai)]);
  }

  Future<void> _flushLane(_CaptureLane lane) {
    final inFlight = lane.flushFuture;
    if (inFlight != null) return inFlight;
    if (lane.retryAfterTimer != null) return Future.value();
    final flush = _doFlush(lane).whenComplete(() => lane.flushFuture = null);
    lane.flushFuture = flush;
    return flush;
  }

  Future<void> _doFlush(_CaptureLane lane) async {
    lane.clearFlushTimer();

    final queue = lane.queue;

    while (!_closed && !optedOut) {
      // Peeked again after every request, so events queued in the meantime
      // go out with the same flush. The queue sizes the batch before
      // reading it, so events past the batch are not decoded.
      final batch = await _nextBatch(lane);
      if (_closed) break;
      if (batch.isEmpty) {
        // The next peek waits for the event still being written.
        if (queue.measuredLength < queue.length) continue;
        if (queue.length > 0) _scheduleFlush(lane);
        break;
      }
      if (!await _sendBatch(lane, batch)) break;
    }
  }

  /// The events of the request waiting to be retried, alone, so that the
  /// retry keeps its request id and `created_at`; otherwise the next batch
  /// from the front of the queue. Once one of the events to retry is gone,
  /// e.g. dropped to make room, the request starts over as a new one.
  ///
  /// The events of the AI lane are sized against the cap as it is now, so a
  /// cap learned while they were queued applies to them.
  Future<List<PostHogQueuedEvent>> _nextBatch(_CaptureLane lane) async {
    final retryIds = lane.retryIds;
    lane.retryIds = null;
    if (retryIds != null) {
      final retry = await lane.queue.peekIds(retryIds);
      if (_closed) return const [];
      if (retry != null) {
        final fitted = await _fitToLimit(lane, retry);
        if (fitted.isNotEmpty || _closed) return fitted;
      }
    }
    while (true) {
      final batch = await lane.queue
          .peek(lane.maxBatchSize, maxBytes: captureV1MaxBatchBytes);
      if (_closed) return const [];
      final fitted = await _fitToLimit(lane, batch);
      if (_closed) return const [];
      // A batch left empty only lost events that were dropped, the ones
      // behind them are still to be sent.
      if (fitted.isNotEmpty || batch.isEmpty) return fitted;
    }
  }

  /// The events of [batch] that are within the size limit of [lane]. The
  /// others lose their AI content in the queue, or are dropped when they
  /// have none or are still too large.
  Future<List<PostHogQueuedEvent>> _fitToLimit(
    _CaptureLane lane,
    List<PostHogQueuedEvent> batch,
  ) async {
    final limit = lane.maxEventBytes;
    if (limit == null) return batch;
    final queue = lane.queue;
    final fitted = <PostHogQueuedEvent>[];
    for (final queued in batch) {
      final size = queue.sizeOf(queued.id);
      // Evicted while an earlier event of the batch lost its content.
      if (size == null) continue;
      if (size <= limit) {
        fitted.add(queued);
        continue;
      }
      // Name and size only: AI properties can hold prompts and media.
      final name = queued.event['event'];
      final stripped =
          await _stripQueued(lane, queued, 'over the $limit byte limit');
      if (_closed) return const [];
      if (stripped != null) {
        fitted.add((id: queued.id, event: stripped));
        continue;
      }
      if (queue.sizeOf(queued.id) == null) continue;
      logger.warn('Dropping queued AI event $name of $size bytes, over the '
          '$limit byte limit.');
      queue.remove([queued.id]);
    }
    return fitted;
  }

  /// Sends [batch] to capture v1 and removes from the queue the events that
  /// are done: delivered, or dropped for good. Emits `flush` with the
  /// delivered ones right away, so a long flush doesn't hold on to the
  /// payloads of every batch it sent.
  ///
  /// Returns whether the flush goes on with the rest of the queue. It stops
  /// while events of [batch] wait for a later retry: the queue backs off,
  /// and sends them again once the pause is over. It also stops after a 413
  /// halves the batch size.
  Future<bool> _sendBatch(
    _CaptureLane lane,
    List<PostHogQueuedEvent> batch,
  ) async {
    final queue = lane.queue;
    final Set<String> retryUuids;
    final Set<String> resendUuids;
    final Duration? retryAfter;
    try {
      (:retryUuids, :resendUuids, :retryAfter) =
          await _postCaptureV1(lane, batch);
    } catch (e) {
      if (_closed) rethrow;
      if (e is PostHogFetchHttpError &&
          e.status == HttpStatus.requestEntityTooLarge &&
          batch.length > 1) {
        // flushAt stays within the batch size, so the queue doesn't pile up
        // more events than one batch can carry.
        lane.maxBatchSize = (batch.length ~/ 2).clamp(1, lane.maxBatchSize);
        lane.flushAt = (lane.flushAt ~/ 2).clamp(1, lane.maxBatchSize);
        logger
            .warn('Received 413, reducing batch size to ${lane.maxBatchSize}');
        // The smaller batches go out with the next flush, not right away.
        _scheduleFlush(lane);
        return false;
      }
      if (e is PostHogFetchHttpError &&
          e.status == HttpStatus.notFound &&
          !lane.warnedNotFound) {
        lane.warnedNotFound = true;
        // Printed even without debug: the events stay queued, and nothing
        // else tells the app that the route is missing.
        debugPrint('[PostHog] [WARN] ${lane.path} returned 404. '
            'Events stay queued and are retried. If you use a reverse '
            'proxy or self-host PostHog, make sure it serves '
            '${lane.path}.');
      }
      // The pause re-arms the periodic flush: otherwise queued events sit
      // until the next capture (forever in an idle app after an offline
      // failure).
      if (_isTransientCaptureError(e)) {
        lane.retryIds = [for (final queued in batch) queued.id];
        _backOff(lane, e is PostHogFetchHttpError ? e.retryAfter : null);
      } else {
        queue.remove([for (final queued in batch) queued.id]);
        lane.failedFlushes = 0;
        _scheduleFlush(lane);
      }
      events.emit('error', e);
      rethrow;
    }
    if (_closed) return false;

    final delivered = [
      for (final queued in batch)
        if (!retryUuids.contains(queued.event['uuid']) &&
            !resendUuids.contains(queued.event['uuid']))
          queued,
    ];
    // Removed by id: the queue may have changed while the batch was in
    // flight, e.g. its oldest events dropped to make room.
    queue.remove([for (final queued in delivered) queued.id]);
    if (delivered.isNotEmpty) {
      logger.info('flush ${delivered.length} events sent to ${lane.path}: '
          '${delivered.map((queued) => queued.event['event']).join(', ')}.');
      events.emit('flush', [for (final queued in delivered) queued.event]);
    }
    if (delivered.length == batch.length) {
      lane.failedFlushes = 0;
      return true;
    }

    lane.retryIds = [
      for (final queued in batch)
        if (retryUuids.contains(queued.event['uuid']) ||
            resendUuids.contains(queued.event['uuid']))
          queued.id,
    ];
    // Events refused for their size go out again right away, unless others
    // of the batch wait for a retry: they travel with those.
    if (retryUuids.isEmpty) return true;
    // Counts only: uuids and server details can identify users.
    logger.info('Capture asked to retry ${retryUuids.length} '
        'of ${batch.length} events.');
    _backOff(lane, retryAfter);
    return false;
  }

  /// Whether [batch] is one AI event that still has content to remove.
  bool _isStrippableSingle(_CaptureLane lane, List<PostHogQueuedEvent> batch) =>
      lane.ai && batch.length == 1 && hasAiContent(batch.single.event);

  /// Removes the AI content of [queued] in the queue, and returns the event
  /// as it is now. Returns null, and leaves the event as it is, when it has
  /// no content to remove, is still over the size limit of [lane] without
  /// it, is no longer queued, or the client is closed. Name and size only
  /// are logged: AI properties can hold prompts and media.
  Future<Map<String, Object?>?> _stripQueued(
    _CaptureLane lane,
    PostHogQueuedEvent queued,
    String reason,
  ) async {
    if (_closed || !hasAiContent(queued.event)) return null;
    final bytesBefore = await _sentPropertiesBytes(queued.event);
    // Closing releases the directory once the queue's own file work is done,
    // which a rewrite started after that would outlive.
    if (_closed) return null;
    final stripped = withoutAiContent(queued.event, bytesBefore: bytesBefore);
    if (stripped == null) return null;
    final sizeBefore = lane.queue.sizeOf(queued.id);
    if (!await lane.queue
        .replace(queued.id, stripped, maxBytes: lane.maxEventBytes)) {
      return null;
    }
    _warnContentRemoved(queued.event['event'], sizeBefore, reason);
    return stripped;
  }

  /// The size of the properties of [event] as capture receives them, which
  /// is what it limits an AI event by.
  Future<int> _sentPropertiesBytes(Map<String, Object?> event) =>
      storage.worker.propertiesBytes(captureV1Event(event, logger));

  void _warnContentRemoved(Object? name, int? bytes, String reason) {
    logger.warn('Removing the content of AI event $name of $bytes bytes, '
        '$reason.');
  }

  /// Posts [batch] to capture v1 and returns the uuids of the events the
  /// server asked to retry, with its `Retry-After`, and of the AI events it
  /// refused for their size that fit without their content, which is then
  /// removed in the queue. Every other event was delivered or dropped for
  /// good.
  ///
  /// A 2xx whose per-event results cannot be read, also when the response
  /// fails after its status arrived, fails the whole batch for good. It
  /// isn't retried: the server may have stored some of the events, and
  /// sending them again would store them twice.
  ///
  /// Throws [PostHogFetchHttpError] for a non-2xx status or an unreadable
  /// 2xx, and [PostHogFetchNetworkError] for a transport failure.
  Future<
      ({
        Set<String> retryUuids,
        Set<String> resendUuids,
        Duration? retryAfter
      })> _postCaptureV1(
    _CaptureLane lane,
    List<PostHogQueuedEvent> batch,
  ) async {
    final eventUuids = [
      for (final queued in batch)
        if (queued.event['uuid'] case final String uuid) uuid,
    ];
    final uuids = eventUuids.toSet();
    final pending = lane.pendingIdentity;
    final identity = pending != null && sameUuids(pending.uuids, uuids)
        ? pending.next()
        : CaptureV1Identity(
            uuids: uuids,
            requestId: generateUuidV7(),
            createdAt: currentISOTime(),
          );
    lane.pendingIdentity = identity;

    final body = await storage.worker.encodeBody({
      'created_at': identity.createdAt,
      'batch': [
        for (final queued in batch) captureV1Event(queued.event, logger),
      ],
    }, gzip: lane.compression == PostHogCompression.gzip);
    final headers = {
      HttpHeaders.authorizationHeader: 'Bearer $_apiKey',
      'PostHog-Sdk-Info': '$postHogFlutterSdkName/$postHogFlutterVersion',
      'PostHog-Attempt': '${identity.attempt}',
      'PostHog-Request-Id': identity.requestId,
      'PostHog-Request-Timestamp': currentISOTime(),
    };

    // A transport failure keeps the identity, so the resend reuses it.
    final response = await _fetchCaptureV1(lane, body, headers);
    final aiLimit = lane.aiLimit;
    if (aiLimit != null) {
      _observeAiCap(aiLimit,
          response.maxEventBytes?.map(parseCaptureAiCap).nonNulls.firstOrNull);
    }

    if (response.status < 200 || response.status >= 300) {
      // The only event of the request is too large: it goes out again
      // without its content, which is not a failure, when that makes it fit.
      if (response.status == HttpStatus.requestEntityTooLarge &&
          _isStrippableSingle(lane, batch) &&
          eventUuids.length == 1 &&
          await _stripQueued(
                  lane, batch.single, 'refused by capture for its size') !=
              null) {
        lane.pendingIdentity = identity.withUuids(uuids);
        return (
          retryUuids: <String>{},
          resendUuids: uuids,
          retryAfter: response.retryAfter,
        );
      }
      if (!isRetriableCaptureV1Status(response.status)) {
        lane.pendingIdentity = null;
        // A multi-event 413 halves the batch and resends it instead.
        if (response.status != HttpStatus.requestEntityTooLarge ||
            batch.length == 1) {
          logger.warn('Capture ${lane.path} returned ${response.status}: '
              '${batch.length} events dropped for good.');
        }
      }
      throw PostHogFetchHttpError(
        response.status,
        response.body ?? '',
        body.length,
        retryAfter: response.retryAfter,
      );
    }

    final results = captureV1Results(response.body, eventUuids);
    if (results == null) {
      lane.pendingIdentity = null;
      // Status and count only: the body may name event uuids.
      logger.warn('Capture ${lane.path} returned ${response.status} without '
          'readable per-event results: ${batch.length} events dropped for '
          'good.');
      throw PostHogFetchHttpError(response.status, '', body.length);
    }
    if (aiLimit != null) {
      for (final limit in results.limits) {
        _observeAiCap(aiLimit, limit);
      }
    }
    // An event refused for its size goes out again without its content when
    // that makes it fit the limit just learned; otherwise the refusal stands.
    final resendUuids = <String>{};
    if (aiLimit != null) {
      for (final queued in batch) {
        if (queued.event['uuid'] case final String uuid
            when results.tooBig.contains(uuid)) {
          if (await _stripQueued(
                  lane, queued, 'refused by capture for its size') !=
              null) {
            resendUuids.add(uuid);
          }
        }
      }
    }
    // An event sent again without its content is not dropped.
    final drops = {...results.drops};
    if (drops[captureAiTooBigDetails] case final int tooBig) {
      final remaining = tooBig - resendUuids.length;
      if (remaining > 0) {
        drops[captureAiTooBigDetails] = remaining;
      } else {
        drops.remove(captureAiTooBigDetails);
      }
    }
    // Counts and the server's opaque reasons only, one line per batch:
    // uuids and event content can identify users.
    final dropped = drops.values.fold(0, (sum, n) => sum + n);
    if (dropped > 0 || results.duplicates > 0) {
      final reasons = [
        for (final MapEntry(:key, :value) in drops.entries) '$key: $value',
      ].join(', ');
      logger.warn('Capture ${lane.path} dropped $dropped of '
          '${batch.length} events for good'
          '${reasons.isEmpty ? '' : ' ($reasons)'}'
          ' and ${results.duplicates} repeated-uuid copies.');
    }
    final retryUuids = results.retry;
    final unfinished = {...retryUuids, ...resendUuids};
    lane.pendingIdentity =
        unfinished.isEmpty ? null : identity.withUuids(unfinished);
    return (
      retryUuids: retryUuids,
      resendUuids: resendUuids,
      retryAfter: response.retryAfter,
    );
  }

  /// Posts a capture v1 [body], following only 307 and 308 redirects to the
  /// origin of the configured host, at most [_maxCaptureRedirects] times,
  /// with the same body and headers. Any other redirect is returned as it
  /// is, and is terminal.
  Future<_Response> _fetchCaptureV1(
    _CaptureLane lane,
    EncodedBody body,
    Map<String, String> headers,
  ) async {
    final origin = Uri.parse(_host);
    var url = Uri.parse('$_host${lane.path}');
    for (var redirects = 0;; redirects++) {
      final response = await _fetchOnce(url, body,
          headers: headers,
          deliveredOnBodyFailure: true,
          timeout: lane.timeout);
      if (response.status != 307 && response.status != 308) return response;
      final location = response.location;
      final target = location == null ? null : Uri.tryParse(location);
      final resolved = target == null ? null : url.resolveUri(target);
      if (redirects >= _maxCaptureRedirects ||
          resolved == null ||
          resolved.scheme != origin.scheme ||
          resolved.host.toLowerCase() != origin.host.toLowerCase() ||
          resolved.port != origin.port) {
        logger.warn('Capture did not follow a ${response.status} redirect.');
        return response;
      }
      url = resolved;
    }
  }

  /// Posts [body] to [url] and returns the response body, retrying the
  /// failures [retryCheck] accepts.
  Future<String> _fetchWithRetry(
    String url,
    String body, {
    required int retryCount,
    required Duration retryDelay,
    Duration? maxRetryDelay,
    required bool Function(Object error) retryCheck,
  }) async {
    final encoded = _encode(body, _compression);
    return retriable(
      () async {
        final response = await _fetchOnce(Uri.parse(url), encoded);
        if (response.status < 200 || response.status >= 300) {
          throw PostHogFetchHttpError(
            response.status,
            response.body ?? '',
            encoded.length,
            retryAfter: response.retryAfter,
          );
        }
        return response.body ?? '';
      },
      retryCount: retryCount,
      retryDelay: retryDelay,
      maxRetryDelay: maxRetryDelay,
      retryCheck: (error) => !_closed && retryCheck(error),
    );
  }

  /// Sends one request, aborted once it makes no progress for [timeout],
  /// [_requestTimeout] by default. A transport failure is thrown as
  /// [PostHogFetchNetworkError], except, with [deliveredOnBodyFailure], one
  /// that happens after a 2xx status arrived: the response is then returned
  /// without a body.
  Future<_Response> _fetchOnce(
    Uri url,
    EncodedBody body, {
    Map<String, String> headers = const {},
    bool deliveredOnBodyFailure = false,
    Duration timeout = _requestTimeout,
  }) async {
    final attempt = _FetchAttempt(timeout,
        timeout > _responseBodyTimeout ? timeout : _responseBodyTimeout);
    try {
      return await attempt.guard(_fetch(url, body, attempt, headers));
    } catch (e) {
      final status = attempt.status;
      if (deliveredOnBodyFailure &&
          status != null &&
          status >= 200 &&
          status < 300) {
        return (
          status: status,
          body: null,
          retryAfter: attempt.retryAfter,
          location: null,
          maxEventBytes: attempt.maxEventBytes,
        );
      }
      throw PostHogFetchNetworkError(e);
    }
  }

  /// [json] as a request body, encoded here: for the small `/flags`
  /// requests, which don't wait for the queue's worker.
  static EncodedBody _encode(String json, PostHogCompression compression) {
    final bytes = utf8.encode(json);
    final gzipped = compression == PostHogCompression.gzip;
    return (
      payload: gzipped ? Uint8List.fromList(gzip.encode(bytes)) : bytes,
      length: bytes.length,
      gzipped: gzipped,
    );
  }

  static Duration? _parseRetryAfter(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    final Duration delay;
    if (seconds != null) {
      delay = Duration(seconds: seconds);
    } else {
      try {
        delay = HttpDate.parse(value).difference(DateTime.now().toUtc());
      } on HttpException {
        return null;
      }
    }
    return delay > Duration.zero ? delay : null;
  }

  Future<_Response> _fetch(
    Uri url,
    EncodedBody body,
    _FetchAttempt attempt,
    Map<String, String> headers,
  ) async {
    final request = await _httpClient.postUrl(url);
    attempt.attachRequest(request);
    // A redirect is reported rather than followed, so a redirected batch is
    // not taken for delivered.
    request.followRedirects = false;
    // PostHog infers the flag evaluation runtime from the User-Agent: an
    // agent it does not recognize as a client SDK receives no client-only
    // flags.
    request.headers
      ..set(HttpHeaders.userAgentHeader,
          '$postHogFlutterSdkName/$postHogFlutterVersion')
      ..set(HttpHeaders.contentTypeHeader, 'application/json');
    headers.forEach(request.headers.set);
    if (body.gzipped) {
      request.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
    }
    final payload = body.payload;
    request.contentLength = payload.length;
    // In chunks, so the socket taking each one counts as progress: it stops
    // taking them while its buffers are full.
    await request.addStream(() async* {
      for (var start = 0; start < payload.length; start += _bodyChunkSize) {
        attempt.progress();
        yield payload.sublist(
            start, min(start + _bodyChunkSize, payload.length));
      }
    }());

    final response = await request.close();
    attempt.progress();
    final retryAfter =
        _parseRetryAfter(response.headers.value(HttpHeaders.retryAfterHeader));
    attempt
      ..status = response.statusCode
      ..retryAfter = retryAfter
      ..maxEventBytes = response.headers[captureAiMaxEventBytesHeader];
    final responseBody = await attempt.readBody(response);
    return (
      status: response.statusCode,
      body: responseBody,
      retryAfter: retryAfter,
      location: response.headers.value(HttpHeaders.locationHeader),
      maxEventBytes: attempt.maxEventBytes,
    );
  }

  /// Completes once the queues have no file work left: every event queued
  /// so far is on disk, and every event removed is deleted. A client opening
  /// the same directory after that finds exactly the events still to send.
  Future<void> get settled => storage.settled;

  /// Completes once the analytics events queued so far are on disk.
  Future<void> get written => storage.written;

  /// Closes the client without sending anything: stops the periodic flush,
  /// aborts the requests in flight, ignores later calls and releases the
  /// storage. Queued events stay on disk for the next client; an in-memory
  /// storage loses them.
  void close() {
    _closed = true;
    for (final lane in [_analytics, _ai]) {
      lane.clearFlushTimer();
      lane.retryAfterTimer?.cancel();
      lane.retryAfterTimer = null;
    }
    _httpClient.close(force: true);
    // The worker is shared and outlives this client, which its logger retains.
    if (identical(storage.worker.logger, logger)) storage.worker.logger = null;
    storage.close();
  }
}

/// A queue of events and the state of sending it to one capture v1
/// endpoint.
class _CaptureLane {
  _CaptureLane({
    required this.path,
    required this.queue,
    required this.flushAt,
    required this.maxBatchSize,
    required this.maxQueueSize,
    required this.compression,
    required this.timeout,
    this.aiLimit,
    this.maxQueueBytes,
  });

  final String path;
  final FileEventQueue queue;

  /// Lowered with [maxBatchSize] by a 413, and kept within it.
  int flushAt;

  /// Lowered by a 413.
  int maxBatchSize;
  final int maxQueueSize;
  final PostHogCompression compression;

  /// How long a request may go without progress. Connecting is also bounded
  /// by the HTTP client's connection timeout, shared by every endpoint.
  final Duration timeout;

  /// The size limit of the AI lane's events; null on the other lanes.
  final _AiEventLimit? aiLimit;

  bool get ai => aiLimit != null;

  /// The largest serialized event queued; null for no limit.
  int? get maxEventBytes => aiLimit?.maxEventBytes;

  /// The most serialized event bytes kept queued; null for no limit.
  final int? maxQueueBytes;

  /// The identity of the last request whose events are still to be
  /// retried. Kept in memory: after a restart the retry is a new request.
  CaptureV1Identity? pendingIdentity;

  /// The queue ids of the events of [pendingIdentity], which the next
  /// request sends alone, before any newer event.
  List<String>? retryIds;

  /// Flushes in a row whose batch failed with a transient error or had
  /// events the server asked to retry. Each one pauses the queue for longer,
  /// see [captureRetryDelay], so a failure that lasts, like a missing
  /// capture route, doesn't resend the batch with every capture. A delivered
  /// or dropped batch resets it.
  int failedFlushes = 0;

  /// Whether this client already warned that [path] returned a 404.
  bool warnedNotFound = false;

  Timer? flushTimer;
  Timer? retryAfterTimer;
  Future<void>? flushFuture;

  void clearFlushTimer() {
    flushTimer?.cancel();
    flushTimer = null;
  }
}

/// What a request to capture or `/flags` got back.
typedef _Response = ({
  int status,
  String? body,
  Duration? retryAfter,
  String? location,
  List<String>? maxEventBytes,
});

class _FetchAttempt {
  _FetchAttempt(this._idleTimeout, this._bodyTimeout);

  final Duration _idleTimeout;
  final Duration _bodyTimeout;
  final timeout = TimeoutException('PostHog request timed out');
  Timer? _idleTimer;
  Timer? _bodyTimer;
  void Function()? _onIdle;

  HttpClientRequest? _request;

  /// The status, `Retry-After` and AI event cap header of the response, once
  /// it has arrived.
  int? status;
  Duration? retryAfter;
  List<String>? maxEventBytes;
  StreamSubscription<String>? _responseSubscription;
  Completer<String>? _responseBody;
  bool _cancelled = false;

  /// Completes with [work], or fails with [timeout] once the request has
  /// made no [progress] for the idle timeout or its response body has taken
  /// longer than the body timeout. The request is cancelled
  /// before that failure is reported, so a retry never overlaps it.
  Future<T> guard<T>(Future<T> work) {
    final result = Completer<T>();
    var idle = false;
    _onIdle = () async {
      idle = true;
      await cancel();
      if (!result.isCompleted) result.completeError(timeout);
    };
    progress();
    work.then((value) {
      if (!idle && !result.isCompleted) result.complete(value);
    }, onError: (Object error, StackTrace stackTrace) {
      if (!idle && !result.isCompleted) {
        result.completeError(error, stackTrace);
      }
    });
    return result.future.whenComplete(() {
      _idleTimer?.cancel();
      _bodyTimer?.cancel();
    });
  }

  /// Restarts the idle timeout.
  void progress() {
    _idleTimer?.cancel();
    if (_cancelled) return;
    final onIdle = _onIdle;
    if (onIdle != null) _idleTimer = Timer(_idleTimeout, onIdle);
  }

  void attachRequest(HttpClientRequest request) {
    progress();
    _request = request;
    if (_cancelled) {
      request.abort(timeout);
      throw timeout;
    }
  }

  Future<String> readBody(HttpClientResponse response) {
    final onIdle = _onIdle;
    if (onIdle != null) _bodyTimer = Timer(_bodyTimeout, onIdle);
    final contents = StringBuffer();
    final body = Completer<String>();
    late final StreamSubscription<String> subscription;
    subscription =
        response.transform(const Utf8Decoder(allowMalformed: true)).listen(
      (chunk) {
        progress();
        contents.write(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!body.isCompleted) body.completeError(error, stackTrace);
      },
      onDone: () {
        if (!body.isCompleted) body.complete(contents.toString());
      },
      cancelOnError: true,
    );
    _responseSubscription = subscription;
    _responseBody = body;
    return body.future.whenComplete(() {
      if (identical(_responseSubscription, subscription)) {
        _responseSubscription = null;
        _responseBody = null;
      }
    });
  }

  Future<void> cancel() async {
    _cancelled = true;
    final responseSubscription = _responseSubscription;
    if (responseSubscription == null) {
      _request?.abort(timeout);
    } else {
      await responseSubscription.cancel();
    }
    final body = _responseBody;
    if (body != null && !body.isCompleted) body.completeError(timeout);
  }
}

/// What bounds the size of an AI event: the `captureAiMaxEventBytes` option
/// and the cap capture reported for the project.
class _AiEventLimit {
  _AiEventLimit({this.option, this.learnedCap});

  /// The properties size the app wants to send at most.
  final int? option;

  /// The AI event properties cap capture reported for this project, null
  /// until it does.
  int? learnedCap;

  /// Whether this client already warned that the cap is below the option.
  bool warned = false;

  /// The largest serialized event: the effective limit, plus headroom for
  /// what the properties leave out. Until capture reports a cap the limit is
  /// the option, or the starting cap without one; after it, the smaller of
  /// the option, if set, and the cap.
  int get maxEventBytes {
    final option = this.option;
    final cap = learnedCap;
    final limit = cap == null
        ? option ?? captureAiStartingCapBytes
        : option == null
            ? cap
            : min(option, cap);
    return limit + captureAiEventHeadroomBytes;
  }
}
