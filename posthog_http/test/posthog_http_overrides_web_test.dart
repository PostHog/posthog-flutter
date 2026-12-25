@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_http/posthog_http.dart';

/// Compiles the web stub selected by `dart.library.js_interop`, which the VM
/// tests never build.
void main() {
  test('PostHogHttpOverrides.install is a no-op on web', () {
    expect(PostHogHttpOverrides.install, returnsNormally);
  });

  test(
      'PostHogHttpClient does not invoke maskCapturedNetworkRequest on web and completes normally',
      () async {
    var maskCalled = false;
    final config = PostHogConfig('test_project_token')
      ..sessionReplay = true
      ..sessionReplayConfig.captureNetworkTelemetry = true
      ..sessionReplayConfig.captureNetworkHeaders = true
      ..sessionReplayConfig.captureNetworkBodies = true
      ..sessionReplayConfig.maskCapturedNetworkRequest = (request) {
        maskCalled = true;
        return request;
      };
    await Posthog().setup(config);
    addTearDown(Posthog().close);

    final client = PostHogHttpClient(
      inner: MockClient((_) async => http.Response('hello web', 200)),
    );
    addTearDown(client.close);

    final response = await client.get(Uri.parse('https://example.com/web'));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(response.statusCode, 200);
    expect(response.body, 'hello web');
    expect(maskCalled, isFalse);
  });
}
