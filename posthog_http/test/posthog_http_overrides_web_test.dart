@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_http/posthog_http.dart';

/// Compiles the web stub selected by `dart.library.js_interop`, which the VM
/// tests never build.
void main() {
  test('PostHogHttpOverrides.install is a no-op on web', () {
    expect(PostHogHttpOverrides.install, returnsNormally);
  });
}
