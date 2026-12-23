@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

void main() {
  test('network capture config, model, and call are web-safe no-ops', () {
    final config = PostHogConfig('test_project_token')
      ..sessionReplayConfig.captureNetworkHeaders = true
      ..sessionReplayConfig.captureNetworkBodies = true
      ..sessionReplayConfig.maskCapturedNetworkRequest = (request) => request;

    final record = PostHogCapturedNetworkRequest(
      url: 'https://example.com/api',
      method: 'POST',
      statusCode: 200,
      requestHeaders: {'content-type': 'application/json'},
      responseHeaders: {'x-test': '1'},
      requestBody: '{"a":1}',
      responseBody: '{"b":2}',
      startTime: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      duration: const Duration(milliseconds: 12),
      transferSize: 64,
    );

    expect(config.sessionReplayConfig.captureNetworkHeaders, isTrue);
    expect(config.sessionReplayConfig.captureNetworkBodies, isTrue);
    expect(config.sessionReplayConfig.maskCapturedNetworkRequest, isNotNull);
    expect(record.url, 'https://example.com/api');

    expect(
      () => Posthog().captureNetworkRequest(
        url: Uri.parse('https://example.com/api'),
        method: 'POST',
        statusCode: 200,
        startTime: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        duration: const Duration(milliseconds: 12),
        transferSize: 64,
        requestHeaders: {'content-type': 'application/json'},
        responseHeaders: {'x-test': '1'},
        requestBody: '{"a":1}',
        responseBody: '{"b":2}',
      ),
      returnsNormally,
    );
  });
}
