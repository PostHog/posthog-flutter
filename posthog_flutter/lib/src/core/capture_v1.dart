import 'dart:convert';

import 'logger.dart';

/// The capture v1 endpoint for analytics events.
const captureV1Path = '/i/v1/analytics/events';

/// The most serialized event bytes a capture v1 batch carries, so requests
/// stay under proxy and capture body limits.
const captureV1MaxBatchBytes = 5 * 1024 * 1024;

/// The capture v1 endpoint for AI events.
const captureV1AiPath = '/i/v1/ai/events';

/// The default number of AI events kept queued.
const captureAiDefaultMaxQueueSize = 100;

/// The default timeout of an AI request.
const captureAiDefaultTimeout = Duration(seconds: 60);

/// The AI event properties size capture accepts until it reports the
/// project's own cap.
const captureAiStartingCapBytes = 12000000;

/// The largest AI event cap the SDK accepts, from the option or from capture.
const captureAiCapCeilingBytes = 48000000;

/// The smallest AI event cap the SDK learns: a lower one is ignored.
const captureAiLearnedCapFloorBytes = 1000000;

/// What the rest of an AI event adds to its properties, when the whole
/// serialized event is measured.
const captureAiEventHeadroomBytes = 64 * 1024;

/// The response header in which capture states the project's AI event cap.
const captureAiMaxEventBytesHeader = 'PostHog-Max-Event-Bytes';

/// The `details` tag capture drops an AI event over its cap with.
const captureAiTooBigDetails = 'ai_event_too_big';

/// The most AI event bytes kept queued; the oldest events are dropped
/// first.
const captureAiMaxQueueBytes = 50 * 1024 * 1024;

/// Capture v1 statuses worth retrying. Everything else is terminal,
/// including 3xx; 413 halves the batch instead.
bool isRetriableCaptureV1Status(int status) =>
    status == 404 ||
    status == 408 ||
    status == 429 ||
    status == 500 ||
    status == 502 ||
    status == 503 ||
    status == 504;

final _decimalBytes = RegExp(r'^[0-9]{1,8}$');

/// The AI event cap [header] states, or null when it is not a decimal
/// integer within the accepted range.
int? parseCaptureAiCap(String? header) =>
    header != null && _decimalBytes.hasMatch(header)
        ? inCaptureAiCapRange(int.parse(header))
        : null;

/// [bytes] when it is an AI event cap the SDK learns, otherwise null.
int? inCaptureAiCapRange(int? bytes) => bytes != null &&
        bytes >= captureAiLearnedCapFloorBytes &&
        bytes <= captureAiCapCeilingBytes
    ? bytes
    : null;

/// The AI event properties that hold content, which is removed from an event
/// that is too large.
const aiContentProperties = [
  r'$ai_input',
  r'$ai_output',
  r'$ai_output_choices',
  r'$ai_input_state',
  r'$ai_output_state',
  r'$ai_tools',
];

/// Whether [event] has content that [withoutAiContent] can remove.
bool hasAiContent(Map<String, Object?> event) => switch (event['properties']) {
      final Map<String, Object?> properties =>
        aiContentProperties.any(properties.containsKey),
      _ => false,
    };

/// [event] without its AI content properties, marked with why and with how
/// large its properties were ([bytesBefore], as the queue worker measured
/// them), or null when it has no content to remove.
Map<String, Object?>? withoutAiContent(
  Map<String, Object?> event, {
  required int bytesBefore,
}) {
  if (event['properties'] case final Map<String, Object?> properties
      when hasAiContent(event)) {
    return {
      ...event,
      'properties': {
        for (final MapEntry(:key, :value) in properties.entries)
          if (!aiContentProperties.contains(key)) key: value,
        r'$ai_content_removal_reason': 'event_too_large',
        r'$ai_event_bytes_before_removal': bytesBefore,
      },
    };
  }
  return null;
}

/// Legacy event properties and the capture v1 option each one fills.
const legacyOptionProperties = <String, String>{
  r'$cookieless_mode': 'cookieless_mode',
  r'$ignore_sent_at': 'disable_skew_correction',
  r'$product_tour_id': 'product_tour_id',
  r'$process_person_profile': 'process_person_profile',
};

/// Shapes a queued event for capture v1.
///
/// `$session_id` and `$window_id` move to the event root. `$lib` and
/// `$lib_version` stay in the properties, so an event queued by an earlier
/// version keeps the version that captured it.
///
/// The legacy option properties are moved into `options` here, when the
/// request is built, so that events queued by earlier versions are converted
/// too. Each one is always removed from the properties and fills its option
/// only when the event's `options` leave it unset or null. Values are sent
/// as they are: the server validates them.
Map<String, Object?> captureV1Event(
  Map<String, Object?> queued,
  CoreLogger logger,
) {
  final properties = <String, Object?>{
    if (queued['properties'] case final Map stored)
      for (final MapEntry(:key, :value) in stored.entries) '$key': value,
  };

  final options = <String, Object?>{
    if (queued['options'] case final Map stored)
      for (final MapEntry(:key, :value) in stored.entries) '$key': value,
  };
  for (final MapEntry(key: property, value: option)
      in legacyOptionProperties.entries) {
    if (!properties.containsKey(property)) continue;
    final legacy = properties.remove(property);
    if (legacy != null && options[option] == null) options[option] = legacy;
  }

  final sessionId = _liftString(r'$session_id', properties, logger);
  final windowId = _liftString(r'$window_id', properties, logger);
  return {
    'event': queued['event'],
    'uuid': queued['uuid'],
    'distinct_id': queued['distinct_id'],
    'timestamp': queued['timestamp'],
    if (sessionId != null) 'session_id': sessionId,
    if (windowId != null) 'window_id': windowId,
    if (options.isNotEmpty) 'options': options,
    'properties': properties,
  };
}

/// Removes [key] from [properties] and returns its value when it is a
/// string, an empty one included. Capture v1 rejects the whole request when
/// a root `session_id` or `window_id` is not a string, so any other value is
/// dropped with a warning naming its JSON type, never the value. Null counts
/// as unset.
String? _liftString(
  String key,
  Map<String, Object?> properties,
  CoreLogger logger,
) {
  final value = properties.remove(key);
  if (value == null || value is String) return value as String?;
  logger.warn('Dropping $key: a ${_jsonType(value)} value is not a string.');
  return null;
}

String _jsonType(Object value) => switch (value) {
      bool() => 'boolean',
      num() => 'number',
      Map() => 'object',
      List() => 'array',
      _ => value.runtimeType.toString(),
    };

/// The identity of a capture v1 request. A retry of the same events reuses
/// the request id and `created_at`, with the next attempt number.
class CaptureV1Identity {
  CaptureV1Identity({
    required this.uuids,
    required this.requestId,
    required this.createdAt,
    this.attempt = 1,
  });

  /// The events the request carries.
  final Set<String> uuids;
  final String requestId;
  final String createdAt;
  final int attempt;

  /// The identity of the retry of [uuids], the events among [this.uuids]
  /// that are still to be delivered.
  CaptureV1Identity withUuids(Set<String> uuids) => CaptureV1Identity(
        uuids: uuids,
        requestId: requestId,
        createdAt: createdAt,
        attempt: attempt,
      );

  /// The identity of the next attempt to send the same events.
  CaptureV1Identity next() => CaptureV1Identity(
        uuids: uuids,
        requestId: requestId,
        createdAt: createdAt,
        attempt: attempt + 1,
      );
}

final _captureV1DropTag = RegExp(r'^[a-z0-9_]{1,64}$');

/// The uuids among [uuids] that a capture v1 response [body] asks to
/// retry, with how many of them it dropped (`drop`) by `details` tag and
/// how many repeated copies of them it dropped (`duplicates_dropped`), or
/// null when the body has no readable per-event results. [tooBig] holds the
/// ones dropped for their size, and [limits] the valid caps those entries
/// state.
///
/// [uuids] holds one entry per event sent, repeats included.
///
/// `ok`, `warning`, `drop` and any unknown result are final; only `drop`
/// counts as dropped. An event missing from the results counts as
/// delivered.
({
  Set<String> retry,
  Map<String, int> drops,
  int duplicates,
  Set<String> tooBig,
  List<int> limits,
})? captureV1Results(
  String? body,
  Iterable<String> uuids,
) {
  if (body == null) return null;
  final Object? results;
  try {
    final decoded = jsonDecode(body);
    results = decoded is Map ? decoded['results'] : null;
  } on FormatException {
    return null;
  }
  if (results is! Map) return null;
  final batch = uuids.toList(growable: false);
  final retry = <String>{};
  final drops = <String, int>{};
  final tooBig = <String>{};
  final limits = <int>[];
  var duplicates = 0;
  for (final uuid in batch.toSet()) {
    final result = results[uuid];
    switch (result) {
      case {'result': 'retry'}:
        retry.add(uuid);
      case {'result': 'drop'}:
        // These tags reach the logs, so anything but a reason code, such as
        // an echoed id or a forged log line, is discarded.
        final details = switch (result['details']) {
          final String tag when _captureV1DropTag.hasMatch(tag) => tag,
          _ => 'no details',
        };
        drops[details] = (drops[details] ?? 0) + 1;
        if (details == captureAiTooBigDetails) {
          tooBig.add(uuid);
          if (result['limit'] case final int limit
              when inCaptureAiCapRange(limit) != null) {
            limits.add(limit);
          }
        }
    }
    // Clamped so a malformed count can't exceed the batch.
    if (result case {'duplicates_dropped': final int dropped}) {
      duplicates += dropped.clamp(0, batch.length);
    }
  }
  return (
    retry: retry,
    drops: drops,
    duplicates: duplicates,
    tooBig: tooBig,
    limits: limits,
  );
}

/// Whether two `Set`s hold the same elements.
bool sameUuids(Set<String> a, Set<String> b) =>
    a.length == b.length && a.containsAll(b);
