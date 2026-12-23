import 'package:meta/meta.dart' show visibleForTesting;

/// The three states of the managed-layer synchronous mirror of native session
/// replay state.
enum PostHogNetworkReplayMirrorState {
  /// Initial native state push has not arrived yet (treated as OFF for
  /// headers and bodies).
  unknown,

  /// Native reported replay inactive, or managed `stopSessionRecording()` was
  /// called.
  knownInactive,

  /// Native reported replay active.
  active,
}

/// Consistent point-in-time snapshot of [PostHogNetworkCaptureState] read
/// synchronously at request start.
class NetworkCaptureStartSnapshot {
  const NetworkCaptureStartSnapshot({
    required this.mirrorState,
    required this.explicitlyStopped,
    required this.optedOut,
    required this.replayActivationGeneration,
    required this.stopGeneration,
    required this.nativeLifecycleGeneration,
    required this.dartLifecycleGeneration,
    required this.localStopGeneration,
    required this.remoteNetworkTiming,
    required this.remoteNetworkHeaders,
    required this.remoteNetworkBodies,
  });

  final PostHogNetworkReplayMirrorState mirrorState;
  final bool explicitlyStopped;
  final bool optedOut;
  final int? replayActivationGeneration;
  final int? stopGeneration;
  final int? nativeLifecycleGeneration;
  final int dartLifecycleGeneration;
  final int localStopGeneration;
  final bool remoteNetworkTiming;
  final bool remoteNetworkHeaders;
  final bool remoteNetworkBodies;

  /// Wire string sent to native `sendNetworkEvent` for synchronous re-check.
  String get mirrorStateWireValue => switch (mirrorState) {
        PostHogNetworkReplayMirrorState.unknown => 'unknown',
        PostHogNetworkReplayMirrorState.knownInactive => 'knownInactive',
        PostHogNetworkReplayMirrorState.active => 'active',
      };
}

/// Result of re-checking runtime and lifecycle gates before or after
/// `maskCapturedNetworkRequest`.
class NetworkGateEvaluation {
  const NetworkGateEvaluation.drop()
      : allowRecord = false,
        allowHeaders = false,
        allowBodies = false;

  const NetworkGateEvaluation.allow({
    required this.allowHeaders,
    required this.allowBodies,
  }) : allowRecord = true;

  final bool allowRecord;
  final bool allowHeaders;
  final bool allowBodies;
}

/// Synchronous local mirror of native session replay & remote network capture
/// gates, updated by native state pushes and managed lifecycle calls so HTTP
/// hooks never await a `MethodChannel` call on the request/response path.
class PostHogNetworkCaptureState {
  PostHogNetworkCaptureState._();

  static final PostHogNetworkCaptureState instance =
      PostHogNetworkCaptureState._();

  PostHogNetworkReplayMirrorState _mirrorState =
      PostHogNetworkReplayMirrorState.unknown;
  bool _explicitlyStopped = false;
  bool _optedOut = false;
  int _replayActivationGeneration = 0;
  int _stopGeneration = 0;
  int _nativeLifecycleGeneration = 0;
  int _dartLifecycleGeneration = 0;
  int _localStopGeneration = 0;
  bool _remoteNetworkTiming = false;
  bool _remoteNetworkHeaders = false;
  bool _remoteNetworkBodies = false;

  /// While a managed `stopSessionRecording()` call is in flight to native,
  /// ignore stale pre-stop native pushes that still carry an older
  /// `stopGeneration` with `isActive: true`.
  int? _pendingNativeStopFloor;

  PostHogNetworkReplayMirrorState get mirrorState => _mirrorState;
  bool get explicitlyStopped => _explicitlyStopped;
  bool get optedOut => _optedOut;
  int get replayActivationGeneration => _replayActivationGeneration;
  int get stopGeneration => _stopGeneration;
  int get nativeLifecycleGeneration => _nativeLifecycleGeneration;
  int get dartLifecycleGeneration => _dartLifecycleGeneration;
  int get localStopGeneration => _localStopGeneration;
  bool get remoteNetworkTiming => _remoteNetworkTiming;
  bool get remoteNetworkHeaders => _remoteNetworkHeaders;
  bool get remoteNetworkBodies => _remoteNetworkBodies;

  /// Reads one consistent snapshot synchronously at request start.
  NetworkCaptureStartSnapshot snapshotAtStart() {
    final isUnknown = _mirrorState == PostHogNetworkReplayMirrorState.unknown;
    return NetworkCaptureStartSnapshot(
      mirrorState: _mirrorState,
      explicitlyStopped: _explicitlyStopped,
      optedOut: _optedOut,
      replayActivationGeneration:
          isUnknown ? null : _replayActivationGeneration,
      stopGeneration: isUnknown ? null : _stopGeneration,
      nativeLifecycleGeneration: isUnknown ? null : _nativeLifecycleGeneration,
      dartLifecycleGeneration: _dartLifecycleGeneration,
      localStopGeneration: _localStopGeneration,
      remoteNetworkTiming: _remoteNetworkTiming,
      remoteNetworkHeaders: _remoteNetworkHeaders,
      remoteNetworkBodies: _remoteNetworkBodies,
    );
  }

  /// Decodes a native replay state map (from `getSessionReplayState` or
  /// `onSessionReplayStateChanged`) and applies it to the local mirror.
  void applyNativeStateMap(Map<Object?, Object?> state) {
    final isActive = state['isActive'] as bool? ?? false;
    final explicitlyStopped = state['explicitlyStopped'];
    final optedOut = state['optedOut'];
    final replayActivationGeneration = state['replayActivationGeneration'];
    final stopGeneration = state['stopGeneration'];
    final lifecycleGeneration = state['lifecycleGeneration'];
    final remoteNetworkTiming = state['remoteNetworkTiming'];
    final remoteNetworkHeaders = state['remoteNetworkHeaders'];
    final remoteNetworkBodies = state['remoteNetworkBodies'];

    applyNativeState(
      isActive: isActive,
      explicitlyStopped: explicitlyStopped is bool ? explicitlyStopped : null,
      optedOut: optedOut is bool ? optedOut : null,
      replayActivationGeneration: replayActivationGeneration is num
          ? replayActivationGeneration.toInt()
          : null,
      stopGeneration: stopGeneration is num ? stopGeneration.toInt() : null,
      lifecycleGeneration:
          lifecycleGeneration is num ? lifecycleGeneration.toInt() : null,
      remoteNetworkTiming:
          remoteNetworkTiming is bool ? remoteNetworkTiming : null,
      remoteNetworkHeaders:
          remoteNetworkHeaders is bool ? remoteNetworkHeaders : null,
      remoteNetworkBodies:
          remoteNetworkBodies is bool ? remoteNetworkBodies : null,
    );
  }

  /// Applies a state push or `getSessionReplayState` reply from native.
  void applyNativeState({
    required bool isActive,
    bool? explicitlyStopped,
    bool? optedOut,
    int? replayActivationGeneration,
    int? stopGeneration,
    int? lifecycleGeneration,
    bool? remoteNetworkTiming,
    bool? remoteNetworkHeaders,
    bool? remoteNetworkBodies,
  }) {
    if (remoteNetworkTiming != null) {
      _remoteNetworkTiming = remoteNetworkTiming;
    }
    if (remoteNetworkHeaders != null) {
      _remoteNetworkHeaders = remoteNetworkHeaders;
    }
    if (remoteNetworkBodies != null) {
      _remoteNetworkBodies = remoteNetworkBodies;
    }
    if (optedOut != null) {
      if (optedOut && !_optedOut) {
        _dartLifecycleGeneration++;
      }
      _optedOut = optedOut;
    }

    // Drop stale pre-stop native pushes while a managed stop is still
    // propagating across the MethodChannel.
    final stopFloor = _pendingNativeStopFloor;
    if (stopFloor != null) {
      if (stopGeneration != null && stopGeneration >= stopFloor) {
        _pendingNativeStopFloor = null;
      } else if (explicitlyStopped == true || !isActive) {
        if (stopGeneration != null && stopGeneration > _stopGeneration) {
          _stopGeneration = stopGeneration;
        }
        _pendingNativeStopFloor = null;
      } else {
        // Stale pre-stop active push: keep local stopped state.
        return;
      }
    }

    // Never regress monotonic generation counters on out-of-order pushes
    // within the same lifecycle generation.
    final incomingLifecycle = lifecycleGeneration;
    if (incomingLifecycle != null) {
      if (incomingLifecycle < _nativeLifecycleGeneration) {
        return;
      }
      if (incomingLifecycle > _nativeLifecycleGeneration) {
        _nativeLifecycleGeneration = incomingLifecycle;
      }
    }

    if (stopGeneration != null && stopGeneration < _stopGeneration) {
      return;
    }
    if (replayActivationGeneration != null &&
        replayActivationGeneration < _replayActivationGeneration) {
      return;
    }

    if (replayActivationGeneration != null) {
      _replayActivationGeneration = replayActivationGeneration;
    }
    if (stopGeneration != null) {
      _stopGeneration = stopGeneration;
    }
    if (explicitlyStopped != null) {
      _explicitlyStopped = explicitlyStopped;
    }

    _mirrorState = isActive
        ? PostHogNetworkReplayMirrorState.active
        : PostHogNetworkReplayMirrorState.knownInactive;
  }

  /// Called synchronously when `Posthog.setup(config)` starts.
  void onSetup({required bool optOut}) {
    _dartLifecycleGeneration++;
    _pendingNativeStopFloor = null;
    _mirrorState = PostHogNetworkReplayMirrorState.unknown;
    _explicitlyStopped = false;
    _optedOut = optOut;
    _remoteNetworkTiming = false;
    _remoteNetworkHeaders = false;
    _remoteNetworkBodies = false;
  }

  /// Called synchronously when `Posthog.stopSessionRecording()` is invoked
  /// (before the asynchronous MethodChannel call completes).
  void onManagedStopSessionRecording() {
    if (_optedOut) return;
    _localStopGeneration++;
    _mirrorState = PostHogNetworkReplayMirrorState.knownInactive;
    _explicitlyStopped = true;
    _pendingNativeStopFloor = _stopGeneration + 1;
  }

  /// Called once the native `stopSessionRecording` MethodChannel call settles.
  void onManagedStopSessionRecordingSettled() {
    // Allow subsequent native pushes once native has processed the stop.
    _pendingNativeStopFloor = null;
  }

  /// Called when `Posthog.startSessionRecording()` completes.
  void onManagedStartSessionRecordingSettled() {
    if (_optedOut) return;
    _explicitlyStopped = false;
    _pendingNativeStopFloor = null;
  }

  /// Called synchronously when `Posthog.optOut()` is invoked.
  void onOptOut() {
    _dartLifecycleGeneration++;
    _optedOut = true;
    _pendingNativeStopFloor = null;
    _mirrorState = PostHogNetworkReplayMirrorState.knownInactive;
  }

  /// Called synchronously when `Posthog.optIn()` is invoked.
  void onOptIn() {
    if (_optedOut) {
      _dartLifecycleGeneration++;
    }
    _optedOut = false;
  }

  /// Called synchronously when `Posthog.reset()` is invoked.
  ///
  /// Remote payload and timing settings are project-scoped config and MUST
  /// survive `reset()`.
  void onReset() {
    _dartLifecycleGeneration++;
    _pendingNativeStopFloor = null;
  }

  /// Called synchronously when `Posthog.close()` is invoked.
  void onClose() {
    _dartLifecycleGeneration++;
    _pendingNativeStopFloor = null;
    _mirrorState = PostHogNetworkReplayMirrorState.unknown;
    _explicitlyStopped = false;
    _optedOut = false;
    _replayActivationGeneration = 0;
    _stopGeneration = 0;
    _nativeLifecycleGeneration = 0;
    _remoteNetworkTiming = false;
    _remoteNetworkHeaders = false;
    _remoteNetworkBodies = false;
  }

  /// Evaluates whether a request started with [start] is still allowed to copy
  /// body bytes right now.
  bool isBodyCopyStillAllowed({
    required NetworkCaptureStartSnapshot start,
    required bool localTimingEnabled,
    required bool localBodiesEnabled,
  }) {
    if (!localTimingEnabled || !localBodiesEnabled) return false;
    if (start.mirrorState != PostHogNetworkReplayMirrorState.active) {
      return false;
    }
    if (start.optedOut || _optedOut) return false;
    if (_dartLifecycleGeneration != start.dartLifecycleGeneration) return false;
    if (_localStopGeneration != start.localStopGeneration) return false;
    if (_mirrorState != PostHogNetworkReplayMirrorState.active) return false;
    if (_explicitlyStopped) return false;
    if (_replayActivationGeneration != start.replayActivationGeneration) {
      return false;
    }
    if (_stopGeneration != start.stopGeneration) return false;
    if (start.nativeLifecycleGeneration != null &&
        _nativeLifecycleGeneration != start.nativeLifecycleGeneration) {
      return false;
    }
    return _remoteNetworkTiming && _remoteNetworkBodies;
  }

  /// Re-checks runtime and lifecycle gates before or after
  /// `maskCapturedNetworkRequest`.
  NetworkGateEvaluation evaluateGates({
    required NetworkCaptureStartSnapshot start,
    required bool localTimingEnabled,
    required bool localHeadersEnabled,
    required bool localBodiesEnabled,
  }) {
    if (!localTimingEnabled) return const NetworkGateEvaluation.drop();
    if (start.optedOut || _optedOut) return const NetworkGateEvaluation.drop();
    if (_dartLifecycleGeneration != start.dartLifecycleGeneration) {
      return const NetworkGateEvaluation.drop();
    }
    if (_localStopGeneration != start.localStopGeneration) {
      return const NetworkGateEvaluation.drop();
    }
    if (start.mirrorState == PostHogNetworkReplayMirrorState.knownInactive &&
        start.explicitlyStopped) {
      return const NetworkGateEvaluation.drop();
    }

    if (_mirrorState == PostHogNetworkReplayMirrorState.unknown) {
      // Mirror still unknown: allow timing-only forwarding to native's
      // synchronous gate check; omit all headers & bodies.
      return const NetworkGateEvaluation.allow(
        allowHeaders: false,
        allowBodies: false,
      );
    }

    // Mirror is populated: enforce continuous replay & timing gates.
    if (_explicitlyStopped ||
        _mirrorState != PostHogNetworkReplayMirrorState.active ||
        !_remoteNetworkTiming) {
      return const NetworkGateEvaluation.drop();
    }

    if (start.nativeLifecycleGeneration != null &&
        _nativeLifecycleGeneration != start.nativeLifecycleGeneration) {
      return const NetworkGateEvaluation.drop();
    }

    switch (start.mirrorState) {
      case PostHogNetworkReplayMirrorState.unknown:
        if (_stopGeneration > 0) {
          return const NetworkGateEvaluation.drop();
        }
        return const NetworkGateEvaluation.allow(
          allowHeaders: false,
          allowBodies: false,
        );
      case PostHogNetworkReplayMirrorState.knownInactive:
        if (start.stopGeneration != _stopGeneration) {
          return const NetworkGateEvaluation.drop();
        }
        return const NetworkGateEvaluation.allow(
          allowHeaders: false,
          allowBodies: false,
        );
      case PostHogNetworkReplayMirrorState.active:
        if (start.replayActivationGeneration != _replayActivationGeneration ||
            start.stopGeneration != _stopGeneration) {
          return const NetworkGateEvaluation.drop();
        }
        return NetworkGateEvaluation.allow(
          allowHeaders: localHeadersEnabled && _remoteNetworkHeaders,
          allowBodies: localBodiesEnabled && _remoteNetworkBodies,
        );
    }
  }

  /// Resets all mirror state back to initial defaults. Intended for unit tests.
  @visibleForTesting
  void resetForTesting() {
    _mirrorState = PostHogNetworkReplayMirrorState.unknown;
    _explicitlyStopped = false;
    _optedOut = false;
    _replayActivationGeneration = 0;
    _stopGeneration = 0;
    _nativeLifecycleGeneration = 0;
    _dartLifecycleGeneration = 0;
    _localStopGeneration = 0;
    _remoteNetworkTiming = false;
    _remoteNetworkHeaders = false;
    _remoteNetworkBodies = false;
    _pendingNativeStopFloor = null;
  }
}
