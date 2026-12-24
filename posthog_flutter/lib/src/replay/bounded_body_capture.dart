import 'dart:async';
import 'dart:typed_data';

import 'network_payload_cleaner.dart';

/// Accumulates up to [maxBytes] of raw body bytes in one growing buffer, so
/// retained memory follows the bytes captured and not the number of chunks.
///
/// As soon as the running total passes [maxBytes], the buffer is cleared
/// immediately and [overflowed] becomes `true`.
class BoundedByteCollector {
  BoundedByteCollector({
    this.maxBytes = maxNetworkBodyBytes,
    this.sniffUndecodedGzip = false,
  });

  final int maxBytes;
  final bool sniffUndecodedGzip;

  // Copying builder: callers may reuse their chunk buffer after [add].
  final BytesBuilder _buffer = BytesBuilder();
  int _totalBytes = 0;
  int _sniffCount = 0;
  int _firstByte = -1;
  bool _overflowed = false;
  bool _discarded = false;
  bool _failed = false;

  /// Total raw bytes observed via [add], including bytes after overflow.
  int get totalBytes => _totalBytes;

  /// Currently retained bytes in memory (always `<= maxBytes`).
  int get bufferedBytes => _buffer.length;

  /// Whether the stream exceeded [maxBytes].
  bool get overflowed => _overflowed;

  /// Whether the buffer was discarded (early close, error, or mid-stream stop).
  bool get discarded => _discarded;

  /// Whether an internal copy failure occurred.
  bool get failed => _failed;

  void add(List<int> chunk) {
    if (chunk.isEmpty) return;
    _totalBytes += chunk.length;
    if (_overflowed || _discarded || _failed) return;

    // Bail out immediately on chunk 1 when sniffing raw undecoded gzip bytes
    // (0x1f 0x8b) so we neither buffer nor emit bodyTooLargeMarker for them.
    if (sniffUndecodedGzip && _sniffCount < 2) {
      for (var i = 0; i < chunk.length && _sniffCount < 2; i++) {
        final b = chunk[i] & 0xFF;
        if (_sniffCount == 0) {
          _firstByte = b;
        } else if (_firstByte == 0x1F && b == 0x8B) {
          discard();
          return;
        }
        _sniffCount++;
      }
    }

    if (_buffer.length + chunk.length > maxBytes) {
      markOverflowed();
      return;
    }

    _buffer.add(chunk);
  }

  void markOverflowed() {
    _buffer.clear();
    _overflowed = true;
  }

  /// Immediately drops any retained bytes and stops future copying.
  void discard() {
    _buffer.clear();
    _discarded = true;
  }

  /// Marks an internal copy error, drops retained bytes, and stops copying.
  void markFailed() {
    _buffer.clear();
    _failed = true;
  }

  /// Returns the retained bytes as an exactly sized [Uint8List] and releases
  /// the internal buffer.
  Uint8List takeBytes() {
    if (_overflowed || _discarded || _failed) {
      _buffer.clear();
      return Uint8List(0);
    }
    final bytes = _buffer.takeBytes();
    // The builder returns a view of a larger buffer; copy so that the spare
    // capacity is not retained while the body waits in the queue.
    return bytes.lengthInBytes == bytes.buffer.lengthInBytes
        ? bytes
        : Uint8List.fromList(bytes);
  }

  /// Builds a [CapturedBodyPayload] from the collected bytes at normal EOF.
  ///
  /// Returns `null` when discarded, failed, or empty.
  CapturedBodyPayload? toPayload({String? charset}) {
    if (_discarded || _failed) {
      _buffer.clear();
      return null;
    }
    if (_overflowed) {
      return const CapturedBodyPayload.placeholder(bodyTooLargeMarker);
    }
    final bytes = takeBytes();
    if (bytes.isEmpty) return null;
    return CapturedBodyPayload.bytes(bytes, charset: charset);
  }
}

/// Tees a single-subscription `Stream<List<int>>` passively into [collector]
/// without reading ahead, delaying chunks, or swallowing transport errors.
///
/// Calls [onDone] at most once: with `completed: true` on EOF, or once exactly
/// [expectedBytes] (the declared length of what [source] delivers) arrived;
/// with `completed: false` on an earlier stream error or cancel.
Stream<List<int>> teeNetworkByteStream(
  Stream<List<int>> source, {
  required BoundedByteCollector collector,
  required bool Function() isCopyAllowed,
  required void Function(bool completed) onDone,
  int? expectedBytes,
  void Function(List<int> chunk)? copyHook,
}) {
  return _teeStream<List<int>>(
    source,
    collector: collector,
    isCopyAllowed: isCopyAllowed,
    onDone: onDone,
    expectedBytes: expectedBytes,
    copyHook: copyHook,
  );
}

/// Tees a single-subscription `Stream<Uint8List>` passively into [collector].
Stream<Uint8List> teeNetworkUint8ListStream(
  Stream<Uint8List> source, {
  required BoundedByteCollector collector,
  required bool Function() isCopyAllowed,
  required void Function(bool completed) onDone,
  void Function(List<int> chunk)? copyHook,
}) {
  return _teeStream<Uint8List>(
    source,
    collector: collector,
    isCopyAllowed: isCopyAllowed,
    onDone: onDone,
    copyHook: copyHook,
  );
}

Stream<T> _teeStream<T extends List<int>>(
  Stream<T> source, {
  required BoundedByteCollector collector,
  required bool Function() isCopyAllowed,
  required void Function(bool completed) onDone,
  int? expectedBytes,
  void Function(List<int> chunk)? copyHook,
}) {
  StreamSubscription<T>? subscription;
  var finished = false;
  var deliveredBytes = 0;

  void finish(bool completed) {
    if (finished) return;
    finished = true;
    if (!completed) {
      collector.discard();
    }
    try {
      onDone(completed);
    } catch (_) {}
  }

  late final StreamController<T> controller;
  controller = StreamController<T>(
    sync: true,
    onListen: () {
      try {
        subscription = source.listen(
          (chunk) {
            // Copy errors must never reach the app or affect chunk delivery.
            if (!finished && !collector.discarded && !collector.failed) {
              try {
                if (!isCopyAllowed()) {
                  collector.discard();
                } else {
                  if (copyHook != null) {
                    copyHook(chunk);
                  }
                  collector.add(chunk);
                }
              } catch (_) {
                collector.markFailed();
              }
            }
            deliveredBytes += chunk.length;
            // Before the add: the app can cancel inside it, as Stream.first does.
            if (deliveredBytes > 0 && deliveredBytes == expectedBytes) {
              finish(true);
            }
            controller.add(chunk);
          },
          onError: (Object error, StackTrace stackTrace) {
            collector.discard();
            finish(false);
            controller.addError(error, stackTrace);
          },
          onDone: () {
            subscription = null;
            finish(true);
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
      } catch (error, stackTrace) {
        // The controller would report this throw as uncaught and never end.
        finish(false);
        controller.addError(error, stackTrace);
        unawaited(controller.close());
      }
    },
    onPause: () => subscription?.pause(),
    onResume: () => subscription?.resume(),
    onCancel: () {
      final sub = subscription;
      subscription = null;
      if (!finished) {
        finish(false);
      }
      return sub?.cancel();
    },
  );

  return controller.stream;
}
