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

/// Web/no-isolate stub for [NetworkBodyWorker].
///
/// Always reports [isSupported] as `false` so [PostHogNetworkCaptureQueue]
/// processes bodies inline on platforms without `dart:isolate`.
class NetworkBodyWorker {
  NetworkBodyWorker({
    Duration idleTimeout = const Duration(seconds: 30),
  });

  /// Whether background isolate offloading is supported on this platform.
  bool get isSupported => false;

  /// Whether a worker isolate is currently running or spawning.
  @visibleForTesting
  bool get isActiveForTesting => false;

  /// Always `null` on platforms without `dart:isolate`.
  @visibleForTesting
  Object? get isolateForTesting => null;

  /// No-op on platforms without `dart:isolate`.
  @visibleForTesting
  void killIsolateForTesting() {}

  /// No-op on platforms without `dart:isolate`.
  @visibleForTesting
  void Function()? onSpawnForTesting;

  /// No-op on platforms without `dart:isolate`.
  @visibleForTesting
  void triggerUnexpectedExitForTesting() {}

  /// Unsupported on platforms without `dart:isolate`.
  Future<NetworkBodyWorkResult> process({
    required CapturedBodyPayload? requestBody,
    required CapturedBodyPayload? responseBody,
    required bool scrub,
  }) =>
      Future<NetworkBodyWorkResult>.error(
        UnsupportedError('Background isolates are not supported here.'),
      );

  /// No-op on platforms without `dart:isolate`.
  void dispose() {}
}
