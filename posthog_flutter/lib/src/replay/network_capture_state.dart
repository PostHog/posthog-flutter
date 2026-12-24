import 'package:meta/meta.dart' show visibleForTesting;

/// Marker interface implemented by platform backends (such as Desktop) that do
/// not support mobile session replay network capture.
abstract interface class UnsupportedNetworkReplayPlatform {}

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
    required this.headersDisableGeneration,
    required this.bodiesDisableGeneration,
    required this.nativeHeadersDisableGeneration,
    required this.nativeBodyDisableGeneration,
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
  final int headersDisableGeneration;
  final int bodiesDisableGeneration;

  /// Native's own disable counters. Null on Android, which has none.
  final int? nativeHeadersDisableGeneration;
  final int? nativeBodyDisableGeneration;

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

/// Remembers off periods of one effective remote payload setting (headers or
/// bodies), which the current flag alone cannot show once it is on again.
class _RemotePayloadSwitch {
  bool _enabled = false;
  int? _enabledAtMs;
  int disableGeneration = 0;
  int? nativeDisableGeneration;

  void update({
    required bool enabled,
    required int? nativeDisableGeneration,
    required int nowMs,
  }) {
    final knownGeneration = this.nativeDisableGeneration;
    // Native can coalesce off and on into one push that only its counter shows.
    final wasDisabled = (_enabled && !enabled) ||
        (nativeDisableGeneration != null &&
            knownGeneration != null &&
            nativeDisableGeneration != knownGeneration);
    if (wasDisabled) disableGeneration++;
    if (enabled && (!_enabled || wasDisabled)) _enabledAtMs = nowMs;
    _enabled = enabled;
    this.nativeDisableGeneration = nativeDisableGeneration ?? knownGeneration;
  }

  bool enabledSince(DateTime time) {
    final enabledAt = _enabledAtMs;
    return _enabled &&
        enabledAt != null &&
        time.millisecondsSinceEpoch >= enabledAt;
  }

  /// Forgets the project's settings on setup() and close(). Counts as a
  /// disable, because an off period can pass unseen until the next push.
  void clear() {
    if (_enabled) disableGeneration++;
    _enabled = false;
    _enabledAtMs = null;
    nativeDisableGeneration = null;
  }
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
  _RemotePayloadSwitch _headersSwitch = _RemotePayloadSwitch();
  _RemotePayloadSwitch _bodiesSwitch = _RemotePayloadSwitch();

  /// In-flight bridge holds preventing stale pre-lifecycle native pushes from
  /// clobbering local `setup()`, `stopSessionRecording()`, `optOut()`,
  /// `reset()`, or `close()` state before native settles and reconciles.
  int? _pendingSetupOpSeq;
  bool _wasSetUp = false;
  bool _nativeStateSeen = false;
  final Set<int> _pendingStopOpSeqs = <int>{};
  bool _pendingStopFromUnknown = false;
  int? _pendingNativeStopFloor;
  final Set<int> _pendingOptOutOpSeqs = <int>{};
  final Set<int> _pendingResetOpSeqs = <int>{};
  int _lifecycleOpSeq = 0;
  bool _closedHold = false;

  /// Manual requests that started before this are dropped. Null until the first
  /// invalidation, so cold-start timing is recorded.
  int? _manualCutoffMs;

  /// Whether an invalidation is still waiting for an activation or setup().
  /// Kept apart from the timestamps because the wall clock can go backwards.
  bool _awaitingActivation = false;
  int? _lastActivatedAtMs;
  int Function() _nowMs = _defaultNowMs;

  static int _defaultNowMs() => DateTime.now().millisecondsSinceEpoch;

  @visibleForTesting
  set clockForTesting(int Function() clock) => _nowMs = clock;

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
      headersDisableGeneration: _headersSwitch.disableGeneration,
      bodiesDisableGeneration: _bodiesSwitch.disableGeneration,
      nativeHeadersDisableGeneration:
          isUnknown ? null : _headersSwitch.nativeDisableGeneration,
      nativeBodyDisableGeneration:
          isUnknown ? null : _bodiesSwitch.nativeDisableGeneration,
    );
  }

  void _applyRemoteFlags({
    required bool? timing,
    required bool? headers,
    required bool? bodies,
    required int? headersDisableGeneration,
    required int? bodyDisableGeneration,
  }) {
    _remoteNetworkTiming = timing ?? _remoteNetworkTiming;
    _remoteNetworkHeaders = headers ?? _remoteNetworkHeaders;
    _remoteNetworkBodies = bodies ?? _remoteNetworkBodies;
    final now = _nowMs();
    _headersSwitch.update(
      enabled: _remoteNetworkTiming && _remoteNetworkHeaders,
      nativeDisableGeneration: headersDisableGeneration,
      nowMs: now,
    );
    _bodiesSwitch.update(
      enabled: _remoteNetworkTiming && _remoteNetworkBodies,
      nativeDisableGeneration: bodyDisableGeneration,
      nowMs: now,
    );
  }

  void _clearRemoteFlags() {
    _remoteNetworkTiming = false;
    _remoteNetworkHeaders = false;
    _remoteNetworkBodies = false;
    _headersSwitch.clear();
    _bodiesSwitch.clear();
  }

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
    int? headersDisableGeneration,
    int? bodyDisableGeneration,
    bool fromReconcile = false,
  }) {
    _nativeStateSeen = true;
    // Never let any push (including settlement reconciliation) bypass close().
    if (_closedHold) {
      return;
    }
    if (!fromReconcile) {
      // The push of the earlier close() can still arrive.
      if (_pendingSetupOpSeq != null) {
        return;
      }
      // Ignore stale pushes while an explicit opt-out, reset, or
      // stop-from-unknown call is still in flight across the bridge.
      if (_pendingOptOutOpSeqs.isNotEmpty) {
        return;
      }
      if (_pendingResetOpSeqs.isNotEmpty) {
        // Remote settings survive reset(), and requests can start while it is
        // in flight, so an off period in a held push must still count.
        if (lifecycleGeneration == null ||
            lifecycleGeneration >= _nativeLifecycleGeneration) {
          _applyRemoteFlags(
            timing: remoteNetworkTiming,
            headers: remoteNetworkHeaders,
            bodies: remoteNetworkBodies,
            headersDisableGeneration: headersDisableGeneration,
            bodyDisableGeneration: bodyDisableGeneration,
          );
        }
        return;
      }
      if (_pendingStopOpSeqs.isNotEmpty) {
        if (_pendingStopFromUnknown) {
          return;
        }
        final stopFloor = _pendingNativeStopFloor;
        if (stopFloor != null &&
            (explicitlyStopped != true ||
                stopGeneration == null ||
                stopGeneration < stopFloor)) {
          return;
        }
        _pendingNativeStopFloor = null;
      }
    }

    final prevMirrorState = _mirrorState;
    final prevActivationGen = _replayActivationGeneration;
    final prevStopGen = _stopGeneration;
    final prevNativeLifecycleGen = _nativeLifecycleGeneration;

    // Never regress process-monotonic lifecycle generation on out-of-order
    // pushes (or within the same lifecycle generation, stop/activation).
    final incomingLifecycle = lifecycleGeneration;
    if (incomingLifecycle != null) {
      if (incomingLifecycle < _nativeLifecycleGeneration) {
        return;
      }
      if (incomingLifecycle > _nativeLifecycleGeneration) {
        _nativeLifecycleGeneration = incomingLifecycle;
        // A newer lifecycle generation resets per-setup counters on native.
        if (replayActivationGeneration != null) {
          _replayActivationGeneration = replayActivationGeneration;
        }
        if (stopGeneration != null) {
          _stopGeneration = stopGeneration;
        }
      } else {
        if (!fromReconcile) {
          if (stopGeneration != null && stopGeneration < _stopGeneration) {
            return;
          }
          if (replayActivationGeneration != null &&
              replayActivationGeneration < _replayActivationGeneration) {
            return;
          }
        }
        if (replayActivationGeneration != null) {
          _replayActivationGeneration = replayActivationGeneration;
        }
        if (stopGeneration != null) {
          _stopGeneration = stopGeneration;
        }
      }
    } else {
      if (!fromReconcile) {
        if (stopGeneration != null && stopGeneration < _stopGeneration) {
          return;
        }
        if (replayActivationGeneration != null &&
            replayActivationGeneration < _replayActivationGeneration) {
          return;
        }
      }
      if (replayActivationGeneration != null) {
        _replayActivationGeneration = replayActivationGeneration;
      }
      if (stopGeneration != null) {
        _stopGeneration = stopGeneration;
      }
    }

    _applyRemoteFlags(
      timing: remoteNetworkTiming,
      headers: remoteNetworkHeaders,
      bodies: remoteNetworkBodies,
      headersDisableGeneration: headersDisableGeneration,
      bodyDisableGeneration: bodyDisableGeneration,
    );
    if (optedOut != null) {
      if (optedOut && !_optedOut) {
        _dartLifecycleGeneration++;
      }
      _optedOut = optedOut;
    }
    if (explicitlyStopped != null) {
      _explicitlyStopped = explicitlyStopped;
    }

    _mirrorState = isActive
        ? PostHogNetworkReplayMirrorState.active
        : PostHogNetworkReplayMirrorState.knownInactive;

    final wasActive = prevMirrorState == PostHogNetworkReplayMirrorState.active;
    // Native can coalesce a stop, or a short activation and its stop, into one
    // push that only its counters show. From unknown there is nothing to
    // compare them with.
    final interrupted = prevMirrorState !=
            PostHogNetworkReplayMirrorState.unknown &&
        (_stopGeneration != prevStopGen ||
            _nativeLifecycleGeneration != prevNativeLifecycleGen ||
            (wasActive && _replayActivationGeneration != prevActivationGen));
    final stopped = _optedOut || _explicitlyStopped;
    if (!isActive || stopped) {
      // Inactive alone is not a stop: replay may not have started yet.
      if (wasActive || stopped || interrupted) _invalidateManualStarts();
      return;
    }
    if (!wasActive || interrupted || _awaitingActivation) {
      _lastActivatedAtMs = _nowMs();
    }
    if (interrupted || _awaitingActivation) _allowManualStartsFromNow();
  }

  void _invalidateManualStarts() {
    _manualCutoffMs = _nowMs();
    _awaitingActivation = true;
  }

  void _allowManualStartsFromNow() {
    _manualCutoffMs = _nowMs();
    _awaitingActivation = false;
  }

  /// Decodes a native replay state map (from `getSessionReplayState` or
  /// `onSessionReplayStateChanged`) and applies it to the local mirror.
  void applyNativeStateMap(
    Map<Object?, Object?> state, {
    bool fromReconcile = false,
  }) {
    final isActive = state['isActive'] as bool? ?? false;
    final explicitlyStopped = state['explicitlyStopped'];
    final optedOut = state['optedOut'];
    final replayActivationGeneration = state['replayActivationGeneration'];
    final stopGeneration = state['stopGeneration'];
    final lifecycleGeneration = state['lifecycleGeneration'];
    final remoteNetworkTiming = state['remoteNetworkTiming'];
    final remoteNetworkHeaders = state['remoteNetworkHeaders'];
    final remoteNetworkBodies = state['remoteNetworkBodies'];
    final headersDisableGeneration = state['headersDisableGeneration'];
    final bodyDisableGeneration = state['bodyDisableGeneration'];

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
      headersDisableGeneration: headersDisableGeneration is num
          ? headersDisableGeneration.toInt()
          : null,
      bodyDisableGeneration:
          bodyDisableGeneration is num ? bodyDisableGeneration.toInt() : null,
      fromReconcile: fromReconcile,
    );
  }

  /// Called synchronously when `Posthog.setup(config)` starts.
  ///
  /// With [holdAfterClose], a setup() that follows close() ignores native
  /// pushes until [onSetupSettled].
  int onSetup({required bool optOut, bool holdAfterClose = false}) {
    final afterClose = _closedHold || _pendingSetupOpSeq != null;
    // Requests from before the first setup() are still recorded. A repeated one
    // can change the config, masking included, under a request in flight.
    if (_wasSetUp || optOut || _closedHold) _dartLifecycleGeneration++;
    _wasSetUp = true;
    _pendingStopOpSeqs.clear();
    _pendingStopFromUnknown = false;
    _pendingNativeStopFloor = null;
    _pendingOptOutOpSeqs.clear();
    _pendingResetOpSeqs.clear();
    _closedHold = false;
    _mirrorState = PostHogNetworkReplayMirrorState.unknown;
    _explicitlyStopped = false;
    _optedOut = optOut;
    _clearRemoteFlags();
    if (optOut) {
      _invalidateManualStarts();
    } else if (_manualCutoffMs != null) {
      // A new cold start, but close() + setup() must not let an old request
      // into the new recording.
      _allowManualStartsFromNow();
    }
    _lastActivatedAtMs = null;
    final opSeq = ++_lifecycleOpSeq;
    _pendingSetupOpSeq = holdAfterClose && afterClose ? opSeq : null;
    return opSeq;
  }

  /// Whether [onSetupSettled] needs the current native state, because pushes
  /// may have been ignored. False while native has never sent any.
  bool needsSetupReconcile(int opSeq) =>
      _nativeStateSeen && _pendingSetupOpSeq == opSeq;

  /// Called once the native `setup` MethodChannel call settles.
  void onSetupSettled({
    required int opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    if (_pendingSetupOpSeq == opSeq) _pendingSetupOpSeq = null;
    if (reconciledState != null && opSeq == _lifecycleOpSeq && !_closedHold) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.stopSessionRecording()` is invoked
  /// (before the asynchronous MethodChannel call completes).
  ///
  /// Returns `null` when already opted out so the no-op stop does not bump
  /// `_lifecycleOpSeq` or invalidate an in-flight `optOut()`.
  int? onManagedStopSessionRecording() {
    if (_optedOut) return null;
    _localStopGeneration++;
    final opSeq = ++_lifecycleOpSeq;
    _pendingStopOpSeqs.add(opSeq);
    if (_mirrorState == PostHogNetworkReplayMirrorState.unknown) {
      _pendingStopFromUnknown = true;
      _pendingNativeStopFloor = null;
    } else if (!_pendingStopFromUnknown) {
      final baseline = _pendingNativeStopFloor ?? _stopGeneration;
      _pendingNativeStopFloor =
          (baseline > _stopGeneration ? baseline : _stopGeneration) + 1;
    }
    _mirrorState = PostHogNetworkReplayMirrorState.knownInactive;
    _explicitlyStopped = true;
    _invalidateManualStarts();
    return opSeq;
  }

  /// Called once the native `stopSessionRecording` MethodChannel call settles.
  void onManagedStopSessionRecordingSettled({
    int? opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    if (opSeq == null) return;
    final removed = _pendingStopOpSeqs.remove(opSeq);
    if (removed && _pendingStopOpSeqs.isEmpty) {
      _pendingStopFromUnknown = false;
      _pendingNativeStopFloor = null;
    }
    if (reconciledState != null && opSeq == _lifecycleOpSeq && !_closedHold) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.startSessionRecording()` is invoked.
  ///
  /// Returns `null` when already opted out so the no-op start does not bump
  /// `_lifecycleOpSeq` or invalidate an in-flight `optOut()`.
  int? onManagedStartSessionRecording() {
    if (_optedOut) return null;
    return ++_lifecycleOpSeq;
  }

  /// Called when `Posthog.startSessionRecording()` completes.
  void onManagedStartSessionRecordingSettled({
    int? opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    if (opSeq == null || opSeq != _lifecycleOpSeq || _optedOut || _closedHold) {
      return;
    }
    _explicitlyStopped = false;
    _pendingStopOpSeqs.clear();
    _pendingStopFromUnknown = false;
    _pendingNativeStopFloor = null;
    if (reconciledState != null) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.optOut()` is invoked.
  int onOptOut() {
    _dartLifecycleGeneration++;
    _optedOut = true;
    final opSeq = ++_lifecycleOpSeq;
    _pendingOptOutOpSeqs.add(opSeq);
    _mirrorState = PostHogNetworkReplayMirrorState.knownInactive;
    _invalidateManualStarts();
    return opSeq;
  }

  /// Called once native `optOut()` (`disable`) settles.
  void onOptOutSettled({
    required int opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    _pendingOptOutOpSeqs.remove(opSeq);
    if (reconciledState != null && opSeq == _lifecycleOpSeq && !_closedHold) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.optIn()` is invoked.
  int onOptIn() {
    if (_optedOut) {
      _dartLifecycleGeneration++;
    }
    _optedOut = false;
    _pendingOptOutOpSeqs.clear();
    return ++_lifecycleOpSeq;
  }

  /// Called once native `optIn()` (`enable`) settles.
  void onOptInSettled({
    required int opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    if (reconciledState != null && opSeq == _lifecycleOpSeq && !_closedHold) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.reset()` is invoked.
  ///
  /// Remote payload and timing settings are project-scoped config and MUST
  /// survive `reset()`.
  int onReset() {
    _dartLifecycleGeneration++;
    final opSeq = ++_lifecycleOpSeq;
    _pendingResetOpSeqs.add(opSeq);
    _pendingStopOpSeqs.clear();
    _pendingStopFromUnknown = false;
    _pendingNativeStopFloor = null;
    _invalidateManualStarts();
    return opSeq;
  }

  /// Called once native `reset()` settles.
  void onResetSettled({
    required int opSeq,
    Map<Object?, Object?>? reconciledState,
  }) {
    _pendingResetOpSeqs.remove(opSeq);
    if (reconciledState != null && opSeq == _lifecycleOpSeq && !_closedHold) {
      applyNativeStateMap(reconciledState, fromReconcile: true);
    }
  }

  /// Called synchronously when `Posthog.close()` is invoked.
  ///
  /// Keeps `_nativeLifecycleGeneration` process-monotonic so stale pre-close
  /// native pushes cannot re-activate the mirror.
  int onClose() {
    _dartLifecycleGeneration++;
    _closedHold = true;
    _pendingSetupOpSeq = null;
    _pendingStopOpSeqs.clear();
    _pendingStopFromUnknown = false;
    _pendingNativeStopFloor = null;
    _pendingOptOutOpSeqs.clear();
    _pendingResetOpSeqs.clear();
    _mirrorState = PostHogNetworkReplayMirrorState.unknown;
    _explicitlyStopped = false;
    _optedOut = false;
    _clearRemoteFlags();
    _invalidateManualStarts();
    _lastActivatedAtMs = null;
    return ++_lifecycleOpSeq;
  }

  /// Returns whether a manual `captureNetworkRequest(startTime: ...)` call may
  /// be recorded, at least as timing.
  ///
  /// Drops requests that started before replay became active again, or before
  /// the next `setup`, after an invalidation: `optOut`, `stopSessionRecording`,
  /// `reset`, `close`, or a native stop. Replay that has not started yet is not
  /// an invalidation, so cold-start timing is recorded.
  bool isManualStartTimeAllowed(DateTime startTime) {
    final cutoff = _manualCutoffMs;
    return cutoff == null ||
        (!_awaitingActivation && startTime.millisecondsSinceEpoch >= cutoff);
  }

  /// Whether replay and remote header capture have both been on since
  /// [startTime]. A manual call has no start snapshot to compare with.
  bool isManualHeaderCaptureAllowed(DateTime startTime) =>
      _isReplayActiveSince(startTime) && _headersSwitch.enabledSince(startTime);

  /// Body counterpart of [isManualHeaderCaptureAllowed].
  bool isManualBodyCaptureAllowed(DateTime startTime) =>
      _isReplayActiveSince(startTime) && _bodiesSwitch.enabledSince(startTime);

  bool _isReplayActiveSince(DateTime time) {
    final activatedAt = _lastActivatedAtMs;
    return activatedAt != null && time.millisecondsSinceEpoch >= activatedAt;
  }

  /// Evaluates whether a request started with [start] is still allowed to copy
  /// body bytes right now.
  bool isBodyCopyStillAllowed({
    required NetworkCaptureStartSnapshot start,
    required bool localTimingEnabled,
    required bool localBodiesEnabled,
  }) {
    if (!localTimingEnabled || !localBodiesEnabled || _closedHold) {
      return false;
    }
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
    return _remoteNetworkTiming &&
        _remoteNetworkBodies &&
        _bodiesSwitch.disableGeneration == start.bodiesDisableGeneration;
  }

  /// Re-checks runtime and lifecycle gates before or after
  /// `maskCapturedNetworkRequest`.
  NetworkGateEvaluation evaluateGates({
    required NetworkCaptureStartSnapshot start,
    required bool localTimingEnabled,
    required bool localHeadersEnabled,
    required bool localBodiesEnabled,
    bool hasMaskCallback = false,
  }) {
    if (!localTimingEnabled || _closedHold) {
      return const NetworkGateEvaluation.drop();
    }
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
      // Per sdk-specs, unknown mirror with a masking callback MUST drop
      // locally without invoking the callback or forwarding to native.
      if (hasMaskCallback) {
        return const NetworkGateEvaluation.drop();
      }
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
        if (_stopGeneration > 0 || _nativeLifecycleGeneration > 0) {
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
          allowHeaders: localHeadersEnabled &&
              _remoteNetworkHeaders &&
              _headersSwitch.disableGeneration ==
                  start.headersDisableGeneration,
          allowBodies: localBodiesEnabled &&
              _remoteNetworkBodies &&
              _bodiesSwitch.disableGeneration == start.bodiesDisableGeneration,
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
    _headersSwitch = _RemotePayloadSwitch();
    _bodiesSwitch = _RemotePayloadSwitch();
    _pendingSetupOpSeq = null;
    _wasSetUp = false;
    _nativeStateSeen = false;
    _pendingStopOpSeqs.clear();
    _pendingStopFromUnknown = false;
    _pendingNativeStopFloor = null;
    _pendingOptOutOpSeqs.clear();
    _pendingResetOpSeqs.clear();
    _lifecycleOpSeq = 0;
    _closedHold = false;
    _manualCutoffMs = null;
    _awaitingActivation = false;
    _lastActivatedAtMs = null;
    _nowMs = _defaultNowMs;
  }
}
