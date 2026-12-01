#!/bin/bash

# ./scripts/bump-version.sh <new version> [package]
# eg ./scripts/bump-version.sh "3.0.0-alpha.1"
# package defaults to posthog_flutter; any other package only gets its pubspec.yaml version synced

set -eux

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
cd $SCRIPT_DIR/..

NEW_VERSION="$1"
PACKAGE="${2:-posthog_flutter}"

if [ "$PACKAGE" != "posthog_flutter" ]; then
  perl -pi -e "s/^version: .*/version: $NEW_VERSION/" "$PACKAGE/pubspec.yaml"
  exit 0
fi

# Replace iOS `postHogFlutterVersion` with the given version
perl -pi -e "s/postHogFlutterVersion = \".*\"/postHogFlutterVersion = \"$NEW_VERSION\"/" posthog_flutter/darwin/posthog_flutter/Sources/posthog_flutter/PostHogFlutterVersion.swift

# Replace Android `postHogVersion` with the given version
perl -pi -e "s/postHogVersion = \".*\"/postHogVersion = \"$NEW_VERSION\"/" posthog_flutter/android/src/main/kotlin/com/posthog/flutter/PostHogVersion.kt

# Replace Web (Dart) `postHogFlutterVersion` with the given version
perl -pi -e "s/postHogFlutterVersion = '.*'/postHogFlutterVersion = '$NEW_VERSION'/" posthog_flutter/lib/src/posthog_flutter_version.dart

# Replace Flutter `version` with the given version
perl -pi -e "s/^version: .*/version: $NEW_VERSION/" posthog_flutter/pubspec.yaml
