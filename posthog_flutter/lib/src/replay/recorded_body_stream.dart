import 'dart:async';

import 'bounded_body_capture.dart';
import 'network_capture_session.dart';
import 'network_payload_cleaner.dart';

/// A response body that is copied while the app reads it, and that calls
/// `record` at most once, when the body ends or the app gives it up.
///
/// A body that the app neither reads nor closes is never recorded.
class RecordedBodyStream extends Stream<List<int>> {
  RecordedBodyStream(
    Stream<List<int>> source, {
    required PostHogNetworkCaptureSession session,
    required BoundedByteCollector collector,
    required String? charset,
    required int? transferSize,
    int? expectedBytes,
    required void Function({
      required int? transferSize,
      required CapturedBodyPayload? responseBody,
    }) record,
  })  : _collector = collector,
        _charset = charset,
        _transferSize = transferSize,
        _record = record {
    _tee = teeNetworkByteStream(
      source,
      collector: collector,
      isCopyAllowed: session.isBodyCopyStillAllowed,
      onDone: _finish,
      expectedBytes: expectedBytes,
    );
  }

  final BoundedByteCollector _collector;
  final String? _charset;
  final int? _transferSize;
  late final Stream<List<int>> _tee;
  bool _listened = false;

  // Cleared once called, so a kept response does not retain the request body.
  void Function({
    required int? transferSize,
    required CapturedBodyPayload? responseBody,
  })? _record;

  /// Records the response without a body, unless the app is reading it.
  void finishIfUnread() {
    if (!_listened) finishIncomplete();
  }

  /// Records the response without a body.
  void finishIncomplete() => _finish(false);

  void _finish(bool completed) {
    final record = _record;
    if (record == null) return;
    _record = null;
    if (!completed) _collector.discard();
    record(
      transferSize: completed ? _transferSize : null,
      responseBody: completed ? _collector.toPayload(charset: _charset) : null,
    );
  }

  @override
  bool get isBroadcast => _tee.isBroadcast;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _listened = true;
    return _tee.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}
