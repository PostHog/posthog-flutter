#!/bin/bash

# ./scripts/bump-version.sh <new version> [package]
# eg ./scripts/bump-version.sh "3.0.0-alpha.1"
# package defaults to posthog_flutter

set -eux

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
cd $SCRIPT_DIR/..

NEW_VERSION="$1"
PACKAGE="${2:-posthog_flutter}"

if [ "$PACKAGE" = "posthog_flutter" ]; then
  # Replace iOS `postHogFlutterVersion` with the given version
  perl -pi -e "s/postHogFlutterVersion = \".*\"/postHogFlutterVersion = \"$NEW_VERSION\"/" posthog_flutter/darwin/posthog_flutter/Sources/posthog_flutter/PostHogFlutterVersion.swift

  # Replace Android `postHogVersion` with the given version
  perl -pi -e "s/postHogVersion = \".*\"/postHogVersion = \"$NEW_VERSION\"/" posthog_flutter/android/src/main/kotlin/com/posthog/flutter/PostHogVersion.kt

  # Replace Web (Dart) `postHogFlutterVersion` with the given version
  perl -pi -e "s/postHogFlutterVersion = '.*'/postHogFlutterVersion = '$NEW_VERSION'/" posthog_flutter/lib/src/posthog_flutter_version.dart
else
  # An adapter must accept the core version it ships with. Core is bumped first, so its pubspec is current.
  CORE_VERSION=$(sed -n 's/^version: *//p' posthog_flutter/pubspec.yaml | tr -d '[:space:]')
  # perl -pi does nothing when nothing matches, so check the line exists first
  if ! grep -q '^  posthog_flutter: ' "$PACKAGE/pubspec.yaml"; then
    echo "$PACKAGE/pubspec.yaml has no posthog_flutter dependency" >&2
    exit 1
  fi
  perl -pi -e "s/^  posthog_flutter: .*/  posthog_flutter: ^$CORE_VERSION/" "$PACKAGE/pubspec.yaml"
fi

# Replace Flutter `version` with the given version
perl -pi -e "s/^version: .*/version: $NEW_VERSION/" "$PACKAGE/pubspec.yaml"
