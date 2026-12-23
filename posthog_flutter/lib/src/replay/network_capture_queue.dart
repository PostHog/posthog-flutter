import 'dart:async';
import 'dart:collection';

import '../posthog_config.dart';
import '../util/logging.dart';
import 'network_capture_state.dart';
import 'network_payload_cleaner.dart';
import 'posthog_captured_network_request.dart';

/// Maximum pending records in the off-path post-copy queue (including any
/// record currently executing post-copy steps or `maskCapturedNetworkRequest`).
const int maxPendingNetworkCaptureRecords = 32;

/// Maximum pending copied body bytes in the off-path post-copy queue
/// (including any record currently executing).
const int maxPendingNetworkCaptureBodyBytes = 16000000;

/// Callback used to emit a finalized, cleaned network request record.
typedef NetworkRecordEmitter = void Function(
  PostHogCapturedNetworkRequest request,
  NetworkCaptureStartSnapshot startSnapshot,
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
///   record currently executing.
/// - Drops the newest record on overflow without blocking or affecting
///   already-queued records.
/// - Re-checks runtime and lifecycle gates both before and after
///   `maskCapturedNetworkRequest`.
/// - Catches callback throws per record, drops the record, logs at most once
///   per recorder instance without logging record contents.
class PostHogNetworkCaptureQueue {
  PostHogNetworkCaptureQueue({
    PostHogNetworkCaptureState? state,
    this.maxPendingRecords = maxPendingNetworkCaptureRecords,
    this.maxPendingBodyBytes = maxPendingNetworkCaptureBodyBytes,
    void Function(void Function())? scheduleMacrotask,
  })  : _state = state ?? PostHogNetworkCaptureState.instance,
        _scheduleMacrotask = scheduleMacrotask ?? Timer.run;

  static final PostHogNetworkCaptureQueue instance =
      PostHogNetworkCaptureQueue();

  final PostHogNetworkCaptureState _state;
  final int maxPendingRecords;
  final int maxPendingBodyBytes;
  final void Function(void Function()) _scheduleMacrotask;

  final Queue<PendingNetworkCaptureItem> _queue =
      Queue<PendingNetworkCaptureItem>();
  int _queuedBytes = 0;
  bool _scheduled = false;
  bool _executing = false;
  int _executingBytes = 0;
  bool _loggedCallbackError = false;

  int get pendingRecordCount => _queue.length + (_executing ? 1 : 0);
  int get pendingBodyBytes => _queuedBytes + _executingBytes;

  /// Resets the log-once flag (for example on a new `setup()` or `close()`).
  void resetCallbackErrorLog() {
    _loggedCallbackError = false;
  }

  /// Drops all queued items (used on `close()` and in tests).
  void clear() {
    _queue.clear();
    _queuedBytes = 0;
    _loggedCallbackError = false;
  }

  /// Enqueues [item] for processing on a later event-loop macrotask.
  ///
  /// Returns `false` and drops [item] when enqueueing would exceed
  /// [maxPendingRecords] or [maxPendingBodyBytes].
  bool enqueue(PendingNetworkCaptureItem item) {
    final itemBytes = item.copiedBodyBytes;
    if (pendingRecordCount + 1 > maxPendingRecords ||
        pendingBodyBytes + itemBytes > maxPendingBodyBytes) {
      return false;
    }

    _queue.addLast(item);
    _queuedBytes += itemBytes;

    if (!_scheduled) {
      _scheduled = true;
      _scheduleMacrotask(_drainNext);
    }
    return true;
  }

  void _drainNext() {
    _scheduled = false;
    if (_queue.isEmpty) return;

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
      try {
        _processItem(item);
      } catch (_) {
        // Never let a capture error escape the event loop.
      } finally {
        _executing = false;
        _executingBytes = 0;
      }
      if (budget.elapsedMilliseconds >= 8) {
        break;
      }
    }

    if (_queue.isNotEmpty && !_scheduled) {
      _scheduled = true;
      _scheduleMacrotask(_drainNext);
    }
  }

  void _processItem(PendingNetworkCaptureItem item) {
    final config = item.configProvider();
    final replayConfig = config?.sessionReplayConfig;
    final localTiming = replayConfig?.captureNetworkTelemetry ?? true;
    final localHeaders = replayConfig?.captureNetworkHeaders ?? false;
    final localBodies = replayConfig?.captureNetworkBodies ?? false;

    final callback = replayConfig?.maskCapturedNetworkRequest;

    // 1. Mandatory URL / scheme / own-ingestion filtering before callback.
    if (!isHttpOrHttpsUrl(item.url)) return;
    if (isOwnIngestionUrl(item.url, config?.host)) return;

    // 2. Pre-callback runtime & lifecycle gate re-check.
    final preGates = _state.evaluateGates(
      start: item.startSnapshot,
      localTimingEnabled: localTiming,
      localHeadersEnabled: localHeaders,
      localBodiesEnabled: localBodies,
      hasMaskCallback: callback != null,
    );
    if (!preGates.allowRecord) return;

    // 3. Mandatory URL credential & fragment removal.
    final cleanedUrl = stripUrlCredentialsAndFragment(item.url);

    // 4. Mandatory sensitive header redaction (only when headers allowed).
    final Map<String, String>? cleanedRequestHeaders = preGates.allowHeaders
        ? (item.rawRequestHeaders != null
            ? cleanMultiValueHeaders(item.rawRequestHeaders)
            : cleanSingleValueHeaders(item.singleValueRequestHeaders))
        : null;
    final Map<String, String>? cleanedResponseHeaders = preGates.allowHeaders
        ? (item.rawResponseHeaders != null
            ? cleanMultiValueHeaders(item.rawResponseHeaders)
            : cleanSingleValueHeaders(item.singleValueResponseHeaders))
        : null;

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
    item.emitter(record, item.startSnapshot);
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
