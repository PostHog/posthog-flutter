import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import 'network_payload_cleaner.dart';

/// Result produced by [NetworkBodyWorker.process].
typedef NetworkBodyWorkResult = ({
  String? requestText,
  bool requestIsPlaceholder,
  String? responseText,
  bool responseIsPlaceholder,
  bool scrubbed,
});

const String _workerShutdownToken = '_posthog_network_body_worker_shutdown';

class _WorkerUnexpectedExitError extends StateError {
  _WorkerUnexpectedExitError()
      : super('NetworkBodyWorker isolate exited unexpectedly');
}

typedef _WorkerInitArgs = ({
  SendPort replyPort,
  int idleTimeoutMicros,
});

typedef _PackedBodyPayload = ({
  TransferableTypedData? bytes,
  String? charset,
  String? text,
  bool isPlaceholder,
});

typedef _WorkerRequest = ({
  int id,
  _PackedBodyPayload? request,
  _PackedBodyPayload? response,
  bool scrub,
});

typedef _WorkerReply = ({
  int id,
  bool ok,
  String? requestText,
  bool requestIsPlaceholder,
  String? responseText,
  bool responseIsPlaceholder,
  bool scrubbed,
});

/// Lazily spawned persistent background `Isolate` that runs pure body decoding
/// and optional default scrubbing off the UI isolate.
///
/// Shuts down automatically after [idleTimeout] with no in-flight work, and can
/// be stopped immediately via [dispose]. Safe to reuse after [dispose] or an
/// unexpected isolate failure.
class NetworkBodyWorker {
  NetworkBodyWorker({
    Duration idleTimeout = const Duration(seconds: 30),
  }) : _idleTimeout = idleTimeout;

  final Duration _idleTimeout;

  Isolate? _isolate;
  ReceivePort? _receivePort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;
  SendPort? _sendPort;
  SendPort? _registeredExitListenerPort;
  Future<SendPort>? _spawnFuture;
  Completer<SendPort>? _spawnCompleter;
  Timer? _idleTimer;

  int _nextRequestId = 0;
  int _epoch = 0;
  int _disposeEpoch = 0;
  final Map<int, Completer<NetworkBodyWorkResult>> _inFlight = {};

  /// Whether background isolate offloading is supported on this platform.
  bool get isSupported => true;

  /// Whether a worker isolate is currently running or spawning.
  @visibleForTesting
  bool get isActiveForTesting => _isolate != null || _spawnFuture != null;

  /// Backing worker isolate, exposed for lifecycle tests.
  @visibleForTesting
  Isolate? get isolateForTesting => _isolate;

  /// Immediately kills the backing isolate to exercise unexpected-exit recovery.
  @visibleForTesting
  void killIsolateForTesting() {
    _isolate?.kill(priority: Isolate.immediate);
  }

  /// Invoked when starting a new worker isolate, before spawning.
  @visibleForTesting
  void Function()? onSpawnForTesting;

  /// Simulates an unexpected worker isolate exit via the real teardown path.
  @visibleForTesting
  void triggerUnexpectedExitForTesting() {
    if (_isolate == null && _spawnFuture == null) return;
    _teardown(_WorkerUnexpectedExitError());
  }

  /// Decodes [requestBody] and [responseBody] strictly and, when [scrub] is
  /// `true`, applies [scrubBodyContent] to non-placeholder bodies on the worker
  /// isolate.
  ///
  /// Retries once on a fresh worker if an unexpected exit fails the request
  /// and neither [dispose] nor queue clear ran in the meantime.
  Future<NetworkBodyWorkResult> process({
    required CapturedBodyPayload? requestBody,
    required CapturedBodyPayload? responseBody,
    required bool scrub,
  }) async {
    final startDisposeEpoch = _disposeEpoch;
    try {
      return await _processOnce(
        requestBody: requestBody,
        responseBody: responseBody,
        scrub: scrub,
      );
    } on _WorkerUnexpectedExitError {
      if (_disposeEpoch != startDisposeEpoch) {
        rethrow;
      }
      return _processOnce(
        requestBody: requestBody,
        responseBody: responseBody,
        scrub: scrub,
      );
    }
  }

  Future<NetworkBodyWorkResult> _processOnce({
    required CapturedBodyPayload? requestBody,
    required CapturedBodyPayload? responseBody,
    required bool scrub,
  }) async {
    _idleTimer?.cancel();
    _idleTimer = null;

    final epoch = _epoch;
    final id = _nextRequestId++;
    final completer = Completer<NetworkBodyWorkResult>();
    _inFlight[id] = completer;

    try {
      final sendPort = await _ensureStarted(epoch);
      if (epoch == _epoch) {
        final request = (
          id: id,
          request: _packPayload(requestBody),
          response: _packPayload(responseBody),
          scrub: scrub,
        );
        sendPort.send(request);
      }
    } catch (error, stackTrace) {
      if (epoch == _epoch) {
        _teardown(error, stackTrace);
      } else if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }

    if (epoch != _epoch && !completer.isCompleted) {
      completer.completeError(
        StateError('NetworkBodyWorker disposed before dispatch'),
      );
    }

    return completer.future;
  }

  /// Cancels any idle timer, fails in-flight work, and terminates the worker
  /// isolate if running. Subsequent [process] calls spawn a fresh isolate.
  void dispose() {
    _disposeEpoch++;
    if (_isolate == null &&
        _spawnFuture == null &&
        _idleTimer == null &&
        _inFlight.isEmpty) {
      return;
    }
    _teardown(StateError('NetworkBodyWorker disposed'));
  }

  Future<SendPort> _ensureStarted(int epoch) {
    final existingPort = _sendPort;
    if (existingPort != null) return Future<SendPort>.value(existingPort);
    final existingSpawn = _spawnFuture;
    if (existingSpawn != null) return existingSpawn;

    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final spawnCompleter = Completer<SendPort>();

    _receivePort = receivePort;
    _errorPort = errorPort;
    _exitPort = exitPort;
    _spawnCompleter = spawnCompleter;
    _spawnFuture = spawnCompleter.future;

    receivePort.listen((Object? message) {
      if (epoch != _epoch) return;
      if (message is SendPort) {
        _sendPort = message;
        if (_registeredExitListenerPort == null) {
          Isolate.current.addOnExitListener(
            message,
            response: _workerShutdownToken,
          );
          _registeredExitListenerPort = message;
        }
        if (!spawnCompleter.isCompleted) {
          spawnCompleter.complete(message);
        }
        return;
      }
      if (message is _WorkerReply) {
        final completer = _inFlight.remove(message.id);
        if (completer != null && !completer.isCompleted) {
          if (message.ok) {
            completer.complete((
              requestText: message.requestText,
              requestIsPlaceholder: message.requestIsPlaceholder,
              responseText: message.responseText,
              responseIsPlaceholder: message.responseIsPlaceholder,
              scrubbed: message.scrubbed,
            ));
          } else {
            completer.completeError(
              StateError('NetworkBodyWorker failed to process body'),
            );
          }
        }
        _scheduleIdleTimerIfEmpty();
      }
    });

    errorPort.listen((Object? _) {
      if (epoch != _epoch) return;
      _teardown(StateError('NetworkBodyWorker isolate error'));
    });

    exitPort.listen((Object? _) {
      if (epoch != _epoch) return;
      _teardown(_WorkerUnexpectedExitError());
    });

    onSpawnForTesting?.call();
    if (epoch != _epoch) {
      return spawnCompleter.future;
    }

    // Give the worker's fallback watchdog a clear grace margin beyond the
    // parent's idle timeout so a slow UI frame cannot close commandPort first.
    final workerWatchdogTimeout = _idleTimeout * 2 + const Duration(seconds: 5);

    Isolate.spawn<_WorkerInitArgs>(
      _networkBodyWorkerMain,
      (
        replyPort: receivePort.sendPort,
        idleTimeoutMicros: workerWatchdogTimeout.inMicroseconds,
      ),
      onError: errorPort.sendPort,
      onExit: exitPort.sendPort,
      errorsAreFatal: true,
      debugName: 'posthog_network_body_worker',
    ).then(
      (isolate) {
        if (epoch != _epoch) {
          isolate.kill(priority: Isolate.immediate);
          return;
        }
        _isolate = isolate;
      },
      onError: (Object error, StackTrace stackTrace) {
        if (epoch != _epoch) return;
        _teardown(error, stackTrace);
      },
    );

    return spawnCompleter.future;
  }

  void _scheduleIdleTimerIfEmpty() {
    if (_inFlight.isNotEmpty || (_isolate == null && _spawnFuture == null)) {
      return;
    }
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleTimeout, () {
      if (_inFlight.isEmpty) {
        _teardown(StateError('NetworkBodyWorker idle shutdown'));
      }
    });
  }

  void _teardown(Object error, [StackTrace? stackTrace]) {
    _epoch++;
    _idleTimer?.cancel();
    _idleTimer = null;

    final registeredExitListenerPort = _registeredExitListenerPort;
    _registeredExitListenerPort = null;

    final isolate = _isolate;
    _isolate = null;
    final sendPort = _sendPort;
    _sendPort = null;
    _spawnFuture = null;

    final spawnCompleter = _spawnCompleter;
    _spawnCompleter = null;

    final receivePort = _receivePort;
    final errorPort = _errorPort;
    final exitPort = _exitPort;
    _receivePort = null;
    _errorPort = null;
    _exitPort = null;

    final pending = _inFlight.values.toList(growable: false);
    _inFlight.clear();

    if (registeredExitListenerPort != null) {
      try {
        Isolate.current.removeOnExitListener(registeredExitListenerPort);
      } catch (_) {
        // Isolate exit listener may already be inactive during shutdown.
      }
    }

    if (sendPort != null) {
      try {
        sendPort.send(_workerShutdownToken);
      } catch (_) {
        // Worker command port may already be closed.
      }
    }

    receivePort?.close();
    errorPort?.close();
    exitPort?.close();
    isolate?.kill(priority: Isolate.immediate);

    if (spawnCompleter != null && !spawnCompleter.isCompleted) {
      spawnCompleter.completeError(error, stackTrace);
    }
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
  }
}

_PackedBodyPayload? _packPayload(CapturedBodyPayload? payload) {
  if (payload == null) return null;
  if (payload.isPlaceholder) {
    return (
      bytes: null,
      charset: null,
      text: payload.text,
      isPlaceholder: true,
    );
  }
  final rawBytes = payload.bytes;
  if (rawBytes != null) {
    return (
      bytes: rawBytes.isEmpty
          ? null
          : TransferableTypedData.fromList(<Uint8List>[rawBytes]),
      charset: payload.charset,
      text: null,
      isPlaceholder: false,
    );
  }
  return (
    bytes: null,
    charset: null,
    text: payload.text,
    isPlaceholder: false,
  );
}

void _networkBodyWorkerMain(_WorkerInitArgs args) {
  final commandPort = ReceivePort();
  Timer? idleTimer;

  void armIdleTimer() {
    idleTimer?.cancel();
    idleTimer = Timer(Duration(microseconds: args.idleTimeoutMicros), () {
      commandPort.close();
    });
  }

  // Fallback watchdog with a grace margin beyond the parent's idle timeout
  // so the worker still exits if the parent dies before the startup handshake
  // completes and registers the parent exit listener.
  armIdleTimer();
  args.replyPort.send(commandPort.sendPort);

  commandPort.listen((Object? message) {
    if (message == _workerShutdownToken) {
      idleTimer?.cancel();
      commandPort.close();
      return;
    }
    if (message is! _WorkerRequest) return;
    idleTimer?.cancel();
    try {
      final decodedReq = _resolvePackedPayload(message.request);
      final decodedRes = _resolvePackedPayload(message.response);
      var reqText = decodedReq.text;
      var resText = decodedRes.text;

      if (message.scrub) {
        if (reqText != null && !decodedReq.isPlaceholder) {
          reqText = scrubBodyContent(reqText, isRequest: true);
        }
        if (resText != null && !decodedRes.isPlaceholder) {
          resText = scrubBodyContent(resText, isRequest: false);
        }
      }

      final reply = (
        id: message.id,
        ok: true,
        requestText: reqText,
        requestIsPlaceholder: decodedReq.isPlaceholder,
        responseText: resText,
        responseIsPlaceholder: decodedRes.isPlaceholder,
        scrubbed: message.scrub,
      );
      args.replyPort.send(reply);
    } catch (_) {
      final reply = (
        id: message.id,
        ok: false,
        requestText: null,
        requestIsPlaceholder: false,
        responseText: null,
        responseIsPlaceholder: false,
        scrubbed: false,
      );
      args.replyPort.send(reply);
    } finally {
      armIdleTimer();
    }
  });
}

({String? text, bool isPlaceholder}) _resolvePackedPayload(
  _PackedBodyPayload? payload,
) {
  if (payload == null) return (text: null, isPlaceholder: false);
  if (payload.isPlaceholder) {
    return (text: payload.text, isPlaceholder: true);
  }
  final transferable = payload.bytes;
  if (transferable != null) {
    final bytes = transferable.materialize().asUint8List();
    final decoded = decodeBodyBytesStrictly(bytes, charset: payload.charset);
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
