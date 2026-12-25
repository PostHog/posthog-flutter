import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/replay/network_capture_state.dart';

// Its own file so no earlier test has created the platform instance, as in an
// app where native auto-init ran before the first Dart call.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('posthog_flutter');
  const replayStateChannel = MethodChannel('posthog_flutter/replay_state');

  void pushFromNative(
    MethodChannel channel,
    String method,
    Map<String, Object?> arguments,
  ) {
    ServicesBinding.instance.channelBuffers.push(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  void pushReplayState({required bool isActive, required int stopGeneration}) {
    pushFromNative(replayStateChannel, 'onSessionReplayStateChanged', {
      'isActive': isActive,
      'explicitlyStopped': !isActive,
      'optedOut': false,
      'remoteNetworkTiming': true,
      'remoteNetworkHeaders': true,
      'remoteNetworkBodies': false,
      'replayActivationGeneration': 1,
      'stopGeneration': stopGeneration,
      'lifecycleGeneration': 0,
    });
  }

  test('replay states sent before the first SDK call keep the flags load',
      () async {
    final state = PostHogNetworkCaptureState.instance;
    addTearDown(state.resetForTesting);

    pushFromNative(channel, 'onFeatureFlagsCallback', {
      'generation': 0,
      'variants': {'auto-init-flag': true},
      'errorsLoading': false,
    });
    pushReplayState(isActive: true, stopGeneration: 0);
    pushReplayState(isActive: false, stopGeneration: 1);
    await pumpEventQueue();
    expect(state.mirrorState, PostHogNetworkReplayMirrorState.unknown);

    final received = <PostHogFeatureFlagsLoaded>[];
    final subscription = Posthog().onFeatureFlags(received.add);
    addTearDown(subscription.unsubscribe);
    await pumpEventQueue();

    expect(received.map((loaded) => loaded.variants), [
      {'auto-init-flag': true}
    ]);
    expect(state.mirrorState, PostHogNetworkReplayMirrorState.knownInactive);
    expect(state.explicitlyStopped, isTrue);
  });
}
