import 'dart:async';
import 'dart:collection';

import '../posthog_config.dart';
import '../util/logging.dart';
import '../utils/call_order.dart';
import 'network_body_worker_stub.dart'
    if (dart.library.io) 'network_body_worker_io.dart';
import 'network_capture_state.dart';
import 'network_payload_cleaner.dart';
import 'posthog_captured_network_request.dart';

/// Maximum pending records in the off-path post-copy queue (including any
/// record currently executing post-copy steps or `maskCapturedNetworkRequest`).
const int maxPendingNetworkCaptureRecords = 32;

/// Maximum pending copied body bytes in the off-path post-copy queue
/// (including any record currently executing), plus the header and body bytes of
/// emitted records that are not handed over yet.
const int maxPendingNetworkCaptureBodyBytes = 16000000;

/// Minimum copied body size (bytes) at which pure body decoding and default
/// scrubbing are offloaded to the background worker isolate.
const int defaultWorkerOffloadThresholdBytes = 16384;

/// The app's `maskCapturedNetworkRequest` callback.
typedef NetworkRequestMask = PostHogCapturedNetworkRequest? Function(
  PostHogCapturedNetworkRequest request,
);

/// Callback used to emit a finalized, cleaned network request record.
///
/// [maskedBy] is the mask that processed the record, or null. A returned future
/// must complete once the record is handed over or dropped.
typedef NetworkRecordEmitter = FutureOr<void> Function(
  PostHogCapturedNetworkRequest request,
  NetworkCaptureStartSnapshot startSnapshot,
  NetworkRequestMask? maskedBy,
);

/// Pending network capture record awaiting off-path cleaning, decoding,
/// scrubbing / callback execution, and emission on a later macrotask.
class PendingNetworkCaptureItem {
  PendingNetworkCaptureItem({
    required this.url,
    required this.method,
    required this.statusCode,
    required this.startTime,
    required this.duration,
    required this.transferSize,
    required this.startSnapshot,
    required this.configProvider,
    required this.emitter,
    this.rawRequestHeaders,
    this.rawResponseHeaders,
    this.singleValueRequestHeaders,
    this.singleValueResponseHeaders,
    this.requestBody,
    this.responseBody,
  });

  final Uri url;
  final String method;
  final int? statusCode;
  final DateTime startTime;
  final Duration duration;
  final int? transferSize;
  final NetworkCaptureStartSnapshot startSnapshot;
  final PostHogConfig? Function() configProvider;
  final NetworkRecordEmitter emitter;
  final Map<String, List<String>>? rawRequestHeaders;
  final Map<String, List<String>>? rawResponseHeaders;
  final Map<String, String>? singleValueRequestHeaders;
  final Map<String, String>? singleValueResponseHeaders;
  final CapturedBodyPayload? requestBody;
  final CapturedBodyPayload? responseBody;

  int get copiedBodyBytes =>
      (requestBody?.estimatedBytes ?? 0) + (responseBody?.estimatedBytes ?? 0);
}

/// In-memory-only bounded off-path macrotask queue (`Timer.run`) for post-copy
/// network privacy processing.
///
/// Guarantees:
/// - Never runs on the synchronous HTTP `read()` / `close()` call stack or on
///   a microtask (`Timer.run` macrotask only).
/// - Bounds pending records to [maxPendingRecords] (default 32) and copied
///   body bytes to [maxPendingBodyBytes] (default 16,000,000), including any
///   record currently executing. An emitted record that is not handed over yet
///   counts only toward the bytes, with the headers and bodies it still holds.
/// - Drops the newest record on overflow without blocking or affecting
///   already-queued records.
/// - Offloads pure body decode and default scrubbing for payloads at or above
///   [workerOffloadThresholdBytes] (default 16,384 bytes) to a lazy persistent
///   background `Isolate` on platforms supporting `dart:isolate`.
/// - Keeps `maskCapturedNetworkRequest`, lifecycle/consent gate re-checks, and
///   emission on the UI isolate.
/// - Re-checks runtime and lifecycle gates before offloading, after returning
///   from the worker, and after `maskCapturedNetworkRequest`.
/// - Catches callback throws per record, drops the record, logs at most once
///   per recorder instance without logging record contents.
class PostHogNetworkCaptureQueue {
  PostHogNetworkCaptureQueue({
    PostHogNetworkCaptureState? state,
    this.maxPendingRecords = maxPendingNetworkCaptureRecords,
    this.maxPendingBodyBytes = maxPendingNetworkCaptureBodyBytes,
    this.workerOffloadThresholdBytes = defaultWorkerOffloadThresholdBytes,
    void Function(void Function())? scheduleMacrotask,
    NetworkBodyWorker? bodyWorker,
  })  : _state = state ?? PostHogNetworkCaptureState.instance,
        _scheduleMacrotask = scheduleMacrotask ?? Timer.run,
        _bodyWorker = bodyWorker ?? NetworkBodyWorker();

  static final PostHogNetworkCaptureQueue instance =
      PostHogNetworkCaptureQueue();

  final PostHogNetworkCaptureState _state;
  final int maxPendingRecords;
  final int maxPendingBodyBytes;
  final int workerOffloadThresholdBytes;
  final void Function(void Function()) _scheduleMacrotask;
  final NetworkBodyWorker _bodyWorker;

  final Queue<PendingNetworkCaptureItem> _queue =
      Queue<PendingNetworkCaptureItem>();
  int _queuedBytes = 0;
  bool _scheduled = false;
  bool _executing = false;
  int _executingBytes = 0;
  int _emittingBytes = 0;
  bool _awaitingWorker = false;
  int _clearGeneration = 0;
  bool _loggedCallbackError = false;
  bool _loggedOverflowDrop = false;

  /// Records that still need processing here, without the emitted records that
  /// wait to be handed over.
  int get pendingRecordCount => _queue.length + (_executing ? 1 : 0);
  int get pendingBodyBytes => _queuedBytes + _executingBytes;

  /// Resets the log-once flags (for example on a new `setup()` or `close()`).
  void resetCallbackErrorLog() {
    _loggedCallbackError = false;
    _loggedOverflowDrop = false;
  }

  /// Drops all queued items and tears down any background body worker isolate
  /// (used on `close()` and in tests).
  void clear() {
    _clearGeneration++;
    _queue.clear();
    _queuedBytes = 0;
    _executing = false;
    _executingBytes = 0;
    _emittingBytes = 0;
    _awaitingWorker = false;
    _loggedCallbackError = false;
    _loggedOverflowDrop = false;
    _bodyWorker.dispose();
  }

  /// Enqueues [item] for processing on a later event-loop macrotask.
  ///
  /// Returns `false` and drops [item] when enqueueing would exceed
  /// [maxPendingRecords] or [maxPendingBodyBytes].
  bool enqueue(PendingNetworkCaptureItem item) {
    final itemBytes = item.copiedBodyBytes;
    if (pendingRecordCount + 1 > maxPendingRecords ||
        pendingBodyBytes + _emittingBytes + itemBytes > maxPendingBodyBytes) {
      if (!_loggedOverflowDrop) {
        _loggedOverflowDrop = true;
        printIfDebug(
          '[PostHog] Network capture queue full; dropping captured network request.',
        );
      }
      return false;
    }

    _queue.addLast(item);
    _queuedBytes += itemBytes;

    if (!_scheduled && !_awaitingWorker) {
      _scheduled = true;
      _scheduleMacrotask(_drainNext);
    }
    return true;
  }

  // The drain runs in the zone of the request that scheduled it. One started in
  // beforeSend keeps the turn marker, and the drain also handles unrelated
  // records, whose mask can call the SDK.
  void _drainNext() => CallOrder.outsideTurn(_drain);

  void _drain() {
    _scheduled = false;
    if (_awaitingWorker || _queue.isEmpty) return;

    // Drain multiple queued items per macrotask up to a short time budget so
    // concurrent bursts don't backlog one-per-timer, while still yielding to the
    // event loop and counting the executing item toward queue caps.
    final budget = Stopwatch()..start();
    while (_queue.isNotEmpty) {
      final item = _queue.removeFirst();
      final itemBytes = item.copiedBodyBytes;
      _queuedBytes -= itemBytes;
      _executing = true;
      _executingBytes = itemBytes;
      var handedOffToWorker = false;
      try {
        handedOffToWorker = _startProcessItem(item, itemBytes);
      } catch (_) {
        // Never let a capture error escape the event loop.
      } finally {
        if (!handedOffToWorker) {
          _executing = false;
          _executingBytes = 0;
        }
      }
      if (handedOffToWorker || budget.elapsedMilliseconds >= 8) {
        break;
      }
    }

    if (!_awaitingWorker && _queue.isNotEmpty && !_scheduled) {
      _scheduled = true;
      _scheduleMacrotask(_drainNext);
    }
  }

  bool _startProcessItem(PendingNetworkCaptureItem item, int itemBytes) {
    final config = item.configProvider();
    final replayConfig = config?.sessionReplayConfig;
    final localTiming = replayConfig?.captureNetworkTelemetry ?? true;
    final localHeaders = replayConfig?.captureNetworkHeaders ?? false;
    final localBodies = replayConfig?.captureNetworkBodies ?? false;

    final callback = replayConfig?.maskCapturedNetworkRequest;

    // 1. Mandatory URL / scheme / own-ingestion filtering before callback.
    if (!isHttpOrHttpsUrl(item.url)) return false;
    if (isOwnIngestionUrl(item.url, config?.host)) return false;

    // 2. Pre-callback runtime & lifecycle gate re-check.
    final preGates = _state.evaluateGates(
      start: item.startSnapshot,
      localTimingEnabled: localTiming,
      localHeadersEnabled: localHeaders,
      localBodiesEnabled: localBodies,
      hasMaskCallback: callback != null,
    );
    if (!preGates.allowRecord) return false;

    final shouldOffload = _bodyWorker.isSupported &&
        preGates.allowBodies &&
        itemBytes >= workerOffloadThresholdBytes &&
        (_payloadNeedsWork(item.requestBody) ||
            _payloadNeedsWork(item.responseBody));

    if (shouldOffload) {
      final Future<NetworkBodyWorkResult> workFuture;
      try {
        workFuture = _bodyWorker.process(
          requestBody: item.requestBody,
          responseBody: item.responseBody,
          scrub: callback == null,
        );
      } catch (_) {
        _completeItem(
          item: item,
          gates: preGates,
          callback: callback,
          finalReqBody:
              preGates.allowBodies ? _placeholderText(item.requestBody) : null,
          finalResBody:
              preGates.allowBodies ? _placeholderText(item.responseBody) : null,
        );
        return false;
      }
      _awaitingWorker = true;
      final generation = _clearGeneration;
      workFuture.then(
        (result) => _finishOffloadedItem(
          generation: generation,
          item: item,
          result: result,
        ),
        onError: (Object _) => _finishOffloadedItem(
          generation: generation,
          item: item,
          result: null,
        ),
      );
      return true;
    }

    // 5. Strict text decoding / control-char rejection (only when bodies
    // allowed).
    final ({String? text, bool isPlaceholder}) decodedReq = preGates.allowBodies
        ? _resolveBodyPayload(item.requestBody)
        : (text: null, isPlaceholder: false);
    final ({String? text, bool isPlaceholder}) decodedRes = preGates.allowBodies
        ? _resolveBodyPayload(item.responseBody)
        : (text: null, isPlaceholder: false);

    String? finalReqBody = decodedReq.text;
    String? finalResBody = decodedRes.text;

    // 6. Default body scrubber runs ONLY when maskCapturedNetworkRequest is
    // not supplied, and preserves Step 2/3 placeholder markers.
    if (callback == null) {
      if (finalReqBody != null && !decodedReq.isPlaceholder) {
        finalReqBody = scrubBodyContent(finalReqBody, isRequest: true);
      }
      if (finalResBody != null && !decodedRes.isPlaceholder) {
        finalResBody = scrubBodyContent(finalResBody, isRequest: false);
      }
    }

    _completeItem(
      item: item,
      gates: preGates,
      callback: callback,
      finalReqBody: finalReqBody,
      finalResBody: finalResBody,
    );
    return false;
  }

  void _finishOffloadedItem({
    required int generation,
    required PendingNetworkCaptureItem item,
    required NetworkBodyWorkResult? result,
  }) {
    if (generation != _clearGeneration) return;
    try {
      final config = item.configProvider();
      final replayConfig = config?.sessionReplayConfig;
      final localTiming = replayConfig?.captureNetworkTelemetry ?? true;
      final localHeaders = replayConfig?.captureNetworkHeaders ?? false;
      final localBodies = replayConfig?.captureNetworkBodies ?? false;
      final callback = replayConfig?.maskCapturedNetworkRequest;

      // Re-check URL / own-ingestion and lifecycle/consent gates after
      // returning from the worker isolate.
      if (isHttpOrHttpsUrl(item.url) &&
          !isOwnIngestionUrl(item.url, config?.host)) {
        final gates = _state.evaluateGates(
          start: item.startSnapshot,
          localTimingEnabled: localTiming,
          localHeadersEnabled: localHeaders,
          localBodiesEnabled: localBodies,
          hasMaskCallback: callback != null,
        );
        if (gates.allowRecord) {
          String? finalReqBody;
          String? finalResBody;
          if (gates.allowBodies) {
            if (result == null) {
              finalReqBody = _placeholderText(item.requestBody);
              finalResBody = _placeholderText(item.responseBody);
            } else if (callback != null && result.scrubbed) {
              // A masking callback was attached while the worker ran;
              // re-decode un-scrubbed so it never receives pre-scrubbed text.
              finalReqBody = _resolveBodyPayload(item.requestBody).text;
              finalResBody = _resolveBodyPayload(item.responseBody).text;
            } else {
              finalReqBody = result.requestText;
              finalResBody = result.responseText;
              if (callback == null && !result.scrubbed) {
                // The masking callback was removed while the worker ran;
                // scrub before emission so PII never leaks unscrubbed.
                if (finalReqBody != null && !result.requestIsPlaceholder) {
                  finalReqBody =
                      scrubBodyContent(finalReqBody, isRequest: true);
                }
                if (finalResBody != null && !result.responseIsPlaceholder) {
                  finalResBody =
                      scrubBodyContent(finalResBody, isRequest: false);
                }
              }
            }
          }

          _completeItem(
            item: item,
            gates: gates,
            callback: callback,
            finalReqBody: finalReqBody,
            finalResBody: finalResBody,
          );
        }
      }
    } catch (_) {
      // Never let a capture error escape the event loop.
    } finally {
      if (generation == _clearGeneration) {
        _awaitingWorker = false;
        _executing = false;
        _executingBytes = 0;
        if (_queue.isNotEmpty && !_scheduled) {
          _scheduled = true;
          _scheduleMacrotask(_drainNext);
        }
      }
    }
  }

  void _completeItem({
    required PendingNetworkCaptureItem item,
    required NetworkGateEvaluation gates,
    required NetworkRequestMask? callback,
    required String? finalReqBody,
    required String? finalResBody,
  }) {
    // 3. Mandatory URL credential & fragment removal.
    final cleanedUrl = stripUrlCredentialsAndFragment(item.url);

    // 4. Mandatory sensitive header redaction (only when headers allowed).
    final Map<String, String>? cleanedRequestHeaders = gates.allowHeaders
        ? (item.rawRequestHeaders != null
            ? cleanMultiValueHeaders(item.rawRequestHeaders)
            : cleanSingleValueHeaders(item.singleValueRequestHeaders))
        : null;
    final Map<String, String>? cleanedResponseHeaders = gates.allowHeaders
        ? (item.rawResponseHeaders != null
            ? cleanMultiValueHeaders(item.rawResponseHeaders)
            : cleanSingleValueHeaders(item.singleValueResponseHeaders))
        : null;

    final clampedDuration =
        item.duration.isNegative ? Duration.zero : item.duration;
    final sanitizedTransferSize =
        (item.transferSize != null && item.transferSize! > 0)
            ? item.transferSize
            : null;

    PostHogCapturedNetworkRequest? record = PostHogCapturedNetworkRequest(
      url: cleanedUrl.toString(),
      method: item.method,
      statusCode: item.statusCode,
      requestHeaders: cleanedRequestHeaders,
      responseHeaders: cleanedResponseHeaders,
      requestBody: finalReqBody,
      responseBody: finalResBody,
      startTime: item.startTime,
      duration: clampedDuration,
      transferSize: sanitizedTransferSize,
    );

    // 7. Invoke custom masking callback (replaces default scrubber; mandatory
    // content cleaners are NOT reapplied after callback).
    if (callback != null) {
      try {
        record = callback(record);
      } catch (_) {
        if (!_loggedCallbackError) {
          _loggedCallbackError = true;
          printIfDebug(
            '[PostHog] maskCapturedNetworkRequest threw an error; dropping captured network request.',
          );
        }
        return;
      }
      if (record == null) return;
    }

    // 8. Post-callback runtime & lifecycle gate re-check before emission.
    final postConfig = item.configProvider();
    final postReplay = postConfig?.sessionReplayConfig;
    final postGates = _state.evaluateGates(
      start: item.startSnapshot,
      localTimingEnabled: postReplay?.captureNetworkTelemetry ?? true,
      localHeadersEnabled: postReplay?.captureNetworkHeaders ?? false,
      localBodiesEnabled: postReplay?.captureNetworkBodies ?? false,
      hasMaskCallback: postReplay?.maskCapturedNetworkRequest != null,
    );
    if (!postGates.allowRecord) return;

    if (!postGates.allowHeaders) {
      record.requestHeaders = null;
      record.responseHeaders = null;
    }
    if (!postGates.allowBodies) {
      record.requestBody = null;
      record.responseBody = null;
    }

    // 9. Emit cleaned record.
    final emitted = item.emitter(record, item.startSnapshot, callback);
    if (emitted is Future<void>) _countUntilHandedOver(emitted, record);
  }

  /// The record can wait behind an event, or for native, with its payload still
  /// in memory.
  void _countUntilHandedOver(
    Future<void> emitted,
    PostHogCapturedNetworkRequest record,
  ) {
    final generation = _clearGeneration;
    final bytes = _headerBytes(record.requestHeaders) +
        _headerBytes(record.responseHeaders) +
        utf8ByteLength(record.requestBody ?? '') +
        utf8ByteLength(record.responseBody ?? '');
    _emittingBytes += bytes;
    void release() {
      if (generation == _clearGeneration) _emittingBytes -= bytes;
    }

    emitted.then((_) => release(), onError: (Object _) => release());
  }

  int _headerBytes(Map<String, String>? headers) {
    var bytes = 0;
    headers?.forEach((name, value) {
      bytes += utf8ByteLength(name) + utf8ByteLength(value);
    });
    return bytes;
  }

  String? _placeholderText(CapturedBodyPayload? payload) {
    if (payload == null || !payload.isPlaceholder) return null;
    return payload.text;
  }

  bool _payloadNeedsWork(CapturedBodyPayload? payload) {
    if (payload == null || payload.isPlaceholder) return false;
    final rawBytes = payload.bytes;
    if (rawBytes != null) return rawBytes.isNotEmpty;
    final rawText = payload.text;
    return rawText != null && rawText.isNotEmpty;
  }

  ({String? text, bool isPlaceholder}) _resolveBodyPayload(
    CapturedBodyPayload? payload,
  ) {
    if (payload == null) return (text: null, isPlaceholder: false);
    if (payload.isPlaceholder) {
      return (text: payload.text, isPlaceholder: true);
    }
    final rawBytes = payload.bytes;
    if (rawBytes != null) {
      final decoded = decodeBodyBytesStrictly(
        rawBytes,
        charset: payload.charset,
      );
      return (text: decoded, isPlaceholder: false);
    }
    final rawText = payload.text;
    if (rawText == null || rawText.isEmpty) {
      return (text: null, isPlaceholder: false);
    }
    if (containsDisallowedControlChars(rawText)) {
      return (text: null, isPlaceholder: false);
    }
    return (text: rawText, isPlaceholder: false);
  }
}
