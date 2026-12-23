import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:posthog_flutter/src/replay/network_capture_state.dart';
import 'package:posthog_flutter/src/util/logging.dart';

class NativeCommunicator {
  static const MethodChannel _channel = MethodChannel('posthog_flutter');

  /// Returns false when the channel call fails. Callers must not treat a
  /// failed send as delivered.
  Future<bool> sendFullSnapshot(
    Uint8List imageBytes, {
    required int id,
    required int x,
    required int y,
    int? width,
    int? height,
    bool secureAtCapture = false,
  }) async {
    try {
      await _channel.invokeMethod('sendFullSnapshot', {
        'imageBytes': imageBytes,
        'id': id,
        'x': x,
        'y': y,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        'secureAtCapture': secureAtCapture,
      });
      return true;
    } catch (e) {
      printIfDebug('Error sending full snapshot to native: $e');
      return false;
    }
  }

  /// Returns false when the channel call fails. Callers must not treat a
  /// failed send as delivered.
  Future<bool> sendMetaEvent({
    required int width,
    required int height,
    required String? screen,
  }) async {
    try {
      await _channel.invokeMethod('sendMetaEvent', {
        'width': width,
        'height': height,
        'screen': screen,
      });
      return true;
    } catch (e) {
      printIfDebug('Error sending meta event to native: $e');
      return false;
    }
  }

  /// Reads the native replay state for one capture tick: whether capture should
  /// run at all, and the session id the captured frame belongs to. The two
  /// travel together so the capturer can key its per-session reset on the id the
  /// native SDK actually holds without a second round trip per tick.
  ///
  /// Non-mutating on both platforms, so a rotation is observed one tick late.
  /// `secure` reports whether the Android window has FLAG_SECURE; it is always
  /// false elsewhere.
  Future<
      ({
        bool isActive,
        String? sessionId,
        bool secure,
        bool? maskAllTexts,
        bool? maskAllImages,
        bool remoteNetworkTiming,
        bool remoteNetworkHeaders,
        bool remoteNetworkBodies,
        bool explicitlyStopped,
        int replayActivationGeneration,
        int stopGeneration,
        int lifecycleGeneration,
        bool optedOut,
      })> getSessionReplayState() async {
    if (kIsWeb) {
      // Flutter doesn't capture screenshots on web, JS SDK handles session replay
      return (
        isActive: false,
        sessionId: null,
        secure: false,
        maskAllTexts: null,
        maskAllImages: null,
        remoteNetworkTiming: false,
        remoteNetworkHeaders: false,
        remoteNetworkBodies: false,
        explicitlyStopped: false,
        replayActivationGeneration: 0,
        stopGeneration: 0,
        lifecycleGeneration: 0,
        optedOut: false,
      );
    }
    try {
      final state = await _channel.invokeMapMethod<String, Object?>(
        'getSessionReplayState',
      );
      final isActive = state?['isActive'] as bool? ?? false;
      final remoteNetworkTiming = _boolOrNull(state?['remoteNetworkTiming']);
      final remoteNetworkHeaders = _boolOrNull(state?['remoteNetworkHeaders']);
      final remoteNetworkBodies = _boolOrNull(state?['remoteNetworkBodies']);
      final explicitlyStopped = _boolOrNull(state?['explicitlyStopped']);
      final replayActivationGeneration =
          _intOrNull(state?['replayActivationGeneration']);
      final stopGeneration = _intOrNull(state?['stopGeneration']);
      final lifecycleGeneration = _intOrNull(state?['lifecycleGeneration']);
      final optedOut = _boolOrNull(state?['optedOut']);

      if (state != null) {
        PostHogNetworkCaptureState.instance.applyNativeState(
          isActive: isActive,
          explicitlyStopped: explicitlyStopped,
          optedOut: optedOut,
          replayActivationGeneration: replayActivationGeneration,
          stopGeneration: stopGeneration,
          lifecycleGeneration: lifecycleGeneration,
          remoteNetworkTiming: remoteNetworkTiming,
          remoteNetworkHeaders: remoteNetworkHeaders,
          remoteNetworkBodies: remoteNetworkBodies,
        );
      }

      return (
        isActive: isActive,
        sessionId: state?['sessionId'] as String?,
        secure: state?['secure'] as bool? ?? false,
        maskAllTexts: _boolOrNull(state?['maskAllTexts']),
        maskAllImages: _boolOrNull(state?['maskAllImages']),
        remoteNetworkTiming: remoteNetworkTiming ?? false,
        remoteNetworkHeaders: remoteNetworkHeaders ?? false,
        remoteNetworkBodies: remoteNetworkBodies ?? false,
        explicitlyStopped: explicitlyStopped ?? false,
        replayActivationGeneration: replayActivationGeneration ?? 0,
        stopGeneration: stopGeneration ?? 0,
        lifecycleGeneration: lifecycleGeneration ?? 0,
        optedOut: optedOut ?? false,
      );
    } catch (e) {
      printIfDebug('Error checking session replay status: $e');
      return (
        isActive: false,
        sessionId: null,
        secure: false,
        maskAllTexts: null,
        maskAllImages: null,
        remoteNetworkTiming: false,
        remoteNetworkHeaders: false,
        remoteNetworkBodies: false,
        explicitlyStopped: false,
        replayActivationGeneration: 0,
        stopGeneration: 0,
        lifecycleGeneration: 0,
        optedOut: false,
      );
    }
  }

  static bool? _boolOrNull(Object? value) => value is bool ? value : null;

  static int? _intOrNull(Object? value) => value is num ? value.toInt() : null;

  Future<List<Uint8List?>> captureNativeScreenshots(
      List<Map<String, int>> views) async {
    if (kIsWeb || views.isEmpty) {
      return List.filled(views.length, null);
    }
    try {
      final raw = await _channel.invokeListMethod<Object?>(
        'captureNativeScreenshots',
        {'views': views},
      ).timeout(
        const Duration(seconds: 5),
        onTimeout: () => null,
      );
      if (raw == null) return List.filled(views.length, null);
      return raw.map((e) => e as Uint8List?).toList();
    } catch (e) {
      printIfDebug('Error capturing native screenshots: $e');
      return List.filled(views.length, null);
    }
  }

  /// Asks the native occlusion detector to bridge-capture native screens for
  /// the current occlusion episode; the native side disables bridging itself
  /// when the episode ends. [episode] lets the native side decline a stale
  /// request that arrives after its episode ended — accepting one would re-arm
  /// the bridge for an episode Dart never asked about. Returns false when the
  /// native side declined, so the caller can fall back to a placeholder.
  Future<bool> enableNativeBridge({required int episode}) async {
    if (kIsWeb) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>(
            'enableNativeBridge',
            {'episode': episode},
          ) ??
          false;
    } catch (e) {
      printIfDebug('Error enabling native bridge: $e');
      return false;
    }
  }
}
