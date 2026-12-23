import 'dart:async';
import 'dart:typed_data';

import 'network_payload_cleaner.dart';

/// Accumulates up to [maxBytes] of raw body bytes without ever retaining more
/// than [maxBytes] in memory.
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

  final List<Uint8List> _chunks = <Uint8List>[];
  int _bufferedBytes = 0;
  int _totalBytes = 0;
  int _sniffCount = 0;
  int _firstByte = -1;
  bool _overflowed = false;
  bool _discarded = false;
  bool _failed = false;

  /// Total raw bytes observed via [add], including bytes after overflow.
  int get totalBytes => _totalBytes;

  /// Currently retained bytes in memory (always `<= maxBytes`).
  int get bufferedBytes => _bufferedBytes;

  /// Whether the stream exceeded [maxBytes].
  bool get overflowed => _overflowed;

  /// Whether the buffer was discarded (early close, error, or mid-stream stop).
  bool get discarded => _discarded;

  /// Whether an internal copy failure occurred.
  bool get failed => _failed;

  void add(List<int> chunk) {
    if (chunk.isEmpty) return;
    _appendBytes(chunk, copy: true);
  }

  /// Appends freshly allocated bytes owned by the caller without copying again.
  void addOwnedBytes(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _appendBytes(bytes, copy: false);
  }

  void _appendBytes(List<int> chunk, {required bool copy}) {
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

    if (_bufferedBytes + chunk.length > maxBytes) {
      markOverflowed();
      return;
    }

    _chunks.add(copy ? Uint8List.fromList(chunk) : chunk as Uint8List);
    _bufferedBytes += chunk.length;
  }

  void markOverflowed() {
    _chunks.clear();
    _bufferedBytes = 0;
    _overflowed = true;
  }

  /// Immediately drops any retained bytes and stops future copying.
  void discard() {
    _chunks.clear();
    _bufferedBytes = 0;
    _discarded = true;
  }

  /// Marks an internal copy error, drops retained bytes, and stops copying.
  void markFailed() {
    _chunks.clear();
    _bufferedBytes = 0;
    _failed = true;
  }

  /// Concatenates retained chunks into a single [Uint8List] and releases the
  /// internal chunk list.
  Uint8List takeBytes() {
    if (_overflowed || _discarded || _failed || _bufferedBytes == 0) {
      _chunks.clear();
      _bufferedBytes = 0;
      return Uint8List(0);
    }
    if (_chunks.length == 1) {
      final single = _chunks.removeLast();
      _bufferedBytes = 0;
      return single;
    }
    final result = Uint8List(_bufferedBytes);
    var offset = 0;
    for (final chunk in _chunks) {
      result.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    _chunks.clear();
    _bufferedBytes = 0;
    return result;
  }

  /// Builds a [CapturedBodyPayload] from the collected bytes at normal EOF.
  ///
  /// Returns `null` when discarded, failed, or empty.
  CapturedBodyPayload? toPayload({String? charset}) {
    if (_discarded || _failed) {
      _chunks.clear();
      _bufferedBytes = 0;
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
/// Calls [onDone] at most once with `completed: true` on normal EOF, or
/// `completed: false` on stream error or early cancel.
Stream<List<int>> teeNetworkByteStream(
  Stream<List<int>> source, {
  required BoundedByteCollector collector,
  required bool Function() isCopyAllowed,
  required void Function(bool completed) onDone,
  void Function(List<int> chunk)? copyHook,
}) {
  return _teeStream<List<int>>(
    source,
    collector: collector,
    isCopyAllowed: isCopyAllowed,
    onDone: onDone,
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
  void Function(List<int> chunk)? copyHook,
}) {
  StreamSubscription<T>? subscription;
  var finished = false;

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
      subscription = source.listen(
        (chunk) {
          // Copy errors must never reach the app or affect chunk delivery.
          if (!collector.discarded && !collector.failed) {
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
