import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../posthog.dart';
import '../posthog_flutter_io.dart';
import '../posthog_flutter_platform_interface.dart';
import 'network_capture_queue.dart';
import 'network_capture_state.dart';
import 'network_payload_cleaner.dart';
import 'posthog_captured_network_request.dart';

/// Per-request network capture helper shared by `posthog_dio`, `posthog_http`
/// (`PostHogHttpClient`), and `PostHogHttpOverrides`.
///
/// Captures a synchronous snapshot of the 3-state local mirror at request
/// start so HTTP adapters never await a `MethodChannel` call on the hot path,
/// evaluates Steps 1–3 body eligibility before copying, tees eligible response
/// streams passively without read-ahead, and defers post-copy cleaning and
/// `maskCapturedNetworkRequest` onto [PostHogNetworkCaptureQueue] (`Timer.run`).
class PostHogNetworkCaptureSession {
  PostHogNetworkCaptureSession._({
    required this.url,
    required this.method,
    required this.startTime,
    required this.startSnapshot,
    required this.shouldRecord,
    required this.shouldCaptureHeaders,
    required this.shouldCaptureBodies,
    required PostHogNetworkCaptureState state,
    required PostHogNetworkCaptureQueue queue,
  })  : _state = state,
        _queue = queue;

  final Uri url;
  final String method;
  final DateTime startTime;
  final NetworkCaptureStartSnapshot startSnapshot;
  final bool shouldRecord;
  final bool shouldCaptureHeaders;
  final bool shouldCaptureBodies;

  final PostHogNetworkCaptureState _state;
  final PostHogNetworkCaptureQueue _queue;
  final Stopwatch _stopwatch = Stopwatch()..start();

  bool _finished = false;
  bool _skipped = false;

  static bool _isSupportedReplayPlatform() {
    if (kIsWeb) return false;
    final platform = PosthogFlutterPlatformInterface.instance;
    if (platform is UnsupportedNetworkReplayPlatform) return false;
    if (platform is PosthogFlutterIO) {
      return platform.supportsMobileNetworkReplay;
    }
    return true;
  }

  /// Begins tracking a network request synchronously at request start.
  static PostHogNetworkCaptureSession start({
    required Uri url,
    required String method,
    Map<String, List<String>>? requestHeaders,
    PostHogNetworkCaptureState? state,
    PostHogNetworkCaptureQueue? queue,
  }) {
    final captureState = state ?? PostHogNetworkCaptureState.instance;
    final captureQueue = queue ?? PostHogNetworkCaptureQueue.instance;
    final config = Posthog().config;
    final replayConfig = config?.sessionReplayConfig;

    final localTiming = replayConfig?.captureNetworkTelemetry ?? true;
    final localHeaders = replayConfig?.captureNetworkHeaders ?? false;
    final localBodies = replayConfig?.captureNetworkBodies ?? false;

    final snapshot = captureState.snapshotAtStart();

    final supportedPlatform = _isSupportedReplayPlatform();
    final isAllowedTarget = supportedPlatform &&
        isHttpOrHttpsUrl(url) &&
        !isWebSocketUpgradeHeaders(requestHeaders) &&
        !isOwnIngestionUrl(url, config?.host);

    final blockedByLifecycle = snapshot.optedOut ||
        (snapshot.mirrorState ==
                PostHogNetworkReplayMirrorState.knownInactive &&
            snapshot.explicitlyStopped);

    final shouldRecord = localTiming && isAllowedTarget && !blockedByLifecycle;

    final payloadsActiveAtStart = shouldRecord &&
        snapshot.mirrorState == PostHogNetworkReplayMirrorState.active &&
        !snapshot.explicitlyStopped &&
        !snapshot.optedOut &&
        snapshot.remoteNetworkTiming;

    final shouldCaptureHeaders =
        payloadsActiveAtStart && localHeaders && snapshot.remoteNetworkHeaders;
    final shouldCaptureBodies =
        payloadsActiveAtStart && localBodies && snapshot.remoteNetworkBodies;

    return PostHogNetworkCaptureSession._(
      url: url,
      method: method,
      startTime: DateTime.now(),
      startSnapshot: snapshot,
      shouldRecord: shouldRecord,
      shouldCaptureHeaders: shouldCaptureHeaders,
      shouldCaptureBodies: shouldCaptureBodies,
      state: captureState,
      queue: captureQueue,
    );
  }

  /// Elapsed duration since request start.
  Duration get elapsed => _stopwatch.elapsed;

  /// Marks this request as skipped (for example when a WebSocket `Upgrade`
  /// header is added after `open()`).
  void markSkipped() {
    _skipped = true;
  }

  /// Whether this session is still allowed to copy body bytes right now.
  ///
  /// Checked on each streamed chunk so a mid-stream `stopSessionRecording()` or
  /// remote `recordBody = false` immediately discards the partial buffer.
  bool isBodyCopyStillAllowed() {
    if (!shouldCaptureBodies || _skipped) return false;
    final replayConfig = Posthog().config?.sessionReplayConfig;
    return _state.isBodyCopyStillAllowed(
      start: startSnapshot,
      localTimingEnabled: replayConfig?.captureNetworkTelemetry ?? true,
      localBodiesEnabled: replayConfig?.captureNetworkBodies ?? false,
    );
  }

  /// Evaluates Steps 1–3 eligibility for the request body.
  BodyEligibility evaluateRequestBody({
    Uri? urlOverride,
    bool hasBody = true,
    bool isStreamedRequest = false,
    Map<String, List<String>>? requestHeaders,
    int? declaredContentLength,
  }) {
    if (!shouldCaptureBodies || _skipped || !isBodyCopyStillAllowed()) {
      return const BodyEligibility.omit();
    }
    final contentType = firstHeaderValue(requestHeaders, 'content-type');
    final contentEncoding =
        firstHeaderValue(requestHeaders, 'content-encoding');
    final headerLength = declaredContentLength ??
        parseContentLengthValues(
            headerValues(requestHeaders, 'content-length'));
    return evaluateBodyEligibility(
      url: urlOverride ?? url,
      method: method,
      isResponse: false,
      hasBody: hasBody,
      isStreamedRequest: isStreamedRequest,
      contentType: contentType,
      contentEncoding: contentEncoding,
      declaredContentLength: headerLength,
    );
  }

  /// Evaluates Steps 1–3 eligibility for the response body.
  /// [finalUrl] is where redirects ended. It only feeds the host deny list.
  BodyEligibility evaluateResponseBody({
    Uri? urlOverride,
    Uri? finalUrl,
    required int statusCode,
    Map<String, List<String>>? responseHeaders,
    int? declaredContentLength,
    bool transparentlyDecompressed = false,
    bool compressedNotDecompressed = false,
    bool allowGzipResponse = false,
  }) {
    if (!shouldCaptureBodies || _skipped || !isBodyCopyStillAllowed()) {
      return const BodyEligibility.omit();
    }
    final contentType = firstHeaderValue(responseHeaders, 'content-type');
    final contentEncoding =
        firstHeaderValue(responseHeaders, 'content-encoding');
    final headerLength = declaredContentLength ??
        parseContentLengthValues(
          headerValues(responseHeaders, 'content-length'),
        );
    return evaluateBodyEligibility(
      url: urlOverride ?? url,
      finalUrl: finalUrl,
      method: method,
      isResponse: true,
      statusCode: statusCode,
      hasBody: true,
      contentType: contentType,
      contentEncoding: contentEncoding,
      transparentlyDecompressed: transparentlyDecompressed,
      compressedNotDecompressed: compressedNotDecompressed,
      allowGzipResponse: allowGzipResponse,
      declaredContentLength: headerLength,
    );
  }

  /// Helper to capture an already-in-memory request body (such as `String`,
  /// `Uint8List`, or JSON-serializable `Map`/`List`) under Steps 1–4.
  CapturedBodyPayload? captureInMemoryRequestBody({
    required Object? data,
    required Map<String, List<String>>? requestHeaders,
    int? declaredContentLength,
    bool isStreamed = false,
  }) {
    if (!shouldCaptureBodies || _skipped) return null;
    if (data == null && !isStreamed) return null;

    final eligibility = evaluateRequestBody(
      hasBody: data != null,
      isStreamedRequest: isStreamed,
      requestHeaders: requestHeaders,
      declaredContentLength: declaredContentLength,
    );
    switch (eligibility.kind) {
      case BodyEligibilityKind.omit:
        return null;
      case BodyEligibilityKind.placeholder:
        return CapturedBodyPayload.placeholder(eligibility.placeholder!);
      case BodyEligibilityKind.capture:
        return _encodeInMemoryPayload(data, charset: eligibility.charset);
    }
  }

  CapturedBodyPayload? _encodeInMemoryPayload(
    Object? data, {
    String? charset,
  }) {
    try {
      if (data == null) return null;
      if (data is Uint8List) {
        if (data.isEmpty) return null;
        if (data.length > maxNetworkBodyBytes) {
          return const CapturedBodyPayload.placeholder(bodyTooLargeMarker);
        }
        return CapturedBodyPayload.bytes(
          Uint8List.fromList(data),
          charset: charset,
        );
      }
      if (data is String ||
          data is Map ||
          data is List ||
          data is num ||
          data is bool) {
        final text = data is String ? data : jsonEncode(data);
        if (text.isEmpty) return null;
        if (exceedsUtf8ByteLimit(text, maxNetworkBodyBytes)) {
          return const CapturedBodyPayload.placeholder(bodyTooLargeMarker);
        }
        return CapturedBodyPayload.text(text);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Finalizes and enqueues the captured network request at most once.
  void finish({
    Uri? urlOverride,
    String? methodOverride,
    int? statusCode,
    int? transferSize,
    Map<String, List<String>>? requestHeaders,
    Map<String, List<String>>? responseHeaders,
    CapturedBodyPayload? requestBody,
    CapturedBodyPayload? responseBody,
  }) {
    if (_finished) return;
    _finished = true;
    if (!shouldRecord || _skipped || !_isSupportedReplayPlatform()) return;

    final effectiveUrl = urlOverride ?? url;
    final effectiveMethod = methodOverride ?? method;
    if (!isHttpOrHttpsUrl(effectiveUrl)) return;
    if (isWebSocketUpgradeHeaders(requestHeaders)) return;
    final config = Posthog().config;
    if (isOwnIngestionUrl(effectiveUrl, config?.host)) return;

    final duration = _stopwatch.elapsed;
    final platform = PosthogFlutterPlatformInterface.instance;
    final replayConfig = config?.sessionReplayConfig;
    final hasCallback = replayConfig?.maskCapturedNetworkRequest != null;

    final gates = _state.evaluateGates(
      start: startSnapshot,
      localTimingEnabled: replayConfig?.captureNetworkTelemetry ?? true,
      localHeadersEnabled: shouldCaptureHeaders &&
          (replayConfig?.captureNetworkHeaders ?? false),
      localBodiesEnabled:
          shouldCaptureBodies && (replayConfig?.captureNetworkBodies ?? false),
      hasMaskCallback: hasCallback,
    );
    final hasHeaders = gates.allowHeaders &&
        ((requestHeaders?.isNotEmpty ?? false) ||
            (responseHeaders?.isNotEmpty ?? false));
    final hasBody =
        gates.allowBodies && (requestBody != null || responseBody != null);

    // Timing-only records (no headers, no bodies, no callback) bypass the
    // 32-record post-copy queue so ordinary concurrent request bursts do not
    // drop timing entries.
    if (!hasHeaders && !hasBody && !hasCallback) {
      if (!gates.allowRecord) return;

      final cleanedUrl = stripUrlCredentialsAndFragment(effectiveUrl);
      final clampedDuration = duration.isNegative ? Duration.zero : duration;
      final sanitizedTransferSize =
          (transferSize != null && transferSize > 0) ? transferSize : null;

      try {
        if (platform is PosthogFlutterIO) {
          platform.sendCleanedNetworkRequest(
            PostHogCapturedNetworkRequest(
              url: cleanedUrl.toString(),
              method: effectiveMethod,
              statusCode: statusCode,
              startTime: startTime,
              duration: clampedDuration,
              transferSize: sanitizedTransferSize,
            ),
            startSnapshot,
          );
        } else {
          Posthog().captureNetworkRequest(
            url: cleanedUrl,
            method: effectiveMethod,
            statusCode: statusCode,
            startTime: startTime,
            duration: clampedDuration,
            transferSize: sanitizedTransferSize,
          );
        }
      } catch (_) {}
      return;
    }

    _queue.enqueue(
      PendingNetworkCaptureItem(
        url: effectiveUrl,
        method: effectiveMethod,
        statusCode: statusCode,
        startTime: startTime,
        duration: duration,
        transferSize: transferSize,
        startSnapshot: startSnapshot,
        configProvider: () => Posthog().config,
        rawRequestHeaders: shouldCaptureHeaders ? requestHeaders : null,
        rawResponseHeaders: shouldCaptureHeaders ? responseHeaders : null,
        requestBody: shouldCaptureBodies ? requestBody : null,
        responseBody: shouldCaptureBodies ? responseBody : null,
        emitter: (record, snapshot, maskedBy) {
          try {
            final currentPlatform = PosthogFlutterPlatformInterface.instance;
            if (currentPlatform is PosthogFlutterIO) {
              return currentPlatform.sendCleanedNetworkRequest(
                record,
                snapshot,
                maskedBy,
              );
            } else {
              currentPlatform.captureNetworkRequest(
                url: Uri.tryParse(record.url) ??
                    stripUrlCredentialsAndFragment(effectiveUrl),
                method: record.method,
                statusCode: record.statusCode,
                startTime: record.startTime,
                duration: record.duration,
                transferSize: record.transferSize,
                requestHeaders: record.requestHeaders,
                responseHeaders: record.responseHeaders,
                requestBody: record.requestBody,
                responseBody: record.responseBody,
              );
            }
          } catch (_) {}
        },
      ),
    );
  }
}
