#!/bin/bash

# ./scripts/bump-version.sh <new version> [package]
# eg ./scripts/bump-version.sh "6.6.0"
# package defaults to posthog_flutter

set -eux

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
cd $SCRIPT_DIR/..

NEW_VERSION="$1"
PACKAGE="${2:-posthog_flutter}"

if [ "$PACKAGE" = "posthog_flutter" ]; then
  if ! [[ "$NEW_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "posthog_flutter version '$NEW_VERSION' is not X.Y.Z, and the adapters can't pin a pre-release" >&2
    exit 1
  fi
  # Replace iOS `postHogFlutterVersion` with the given version
  perl -pi -e "s/postHogFlutterVersion = \".*\"/postHogFlutterVersion = \"$NEW_VERSION\"/" posthog_flutter/darwin/posthog_flutter/Sources/posthog_flutter/PostHogFlutterVersion.swift

  # Replace Android `postHogVersion` with the given version
  perl -pi -e "s/postHogVersion = \".*\"/postHogVersion = \"$NEW_VERSION\"/" posthog_flutter/android/src/main/kotlin/com/posthog/flutter/PostHogVersion.kt

  # Replace Web (Dart) `postHogFlutterVersion` with the given version
  perl -pi -e "s/postHogFlutterVersion = '.*'/postHogFlutterVersion = '$NEW_VERSION'/" posthog_flutter/lib/src/posthog_flutter_version.dart
else
  # An adapter pins the core version it ships with. Core is bumped first, so its pubspec is current.
  CORE_VERSION=$(sed -n 's/^version: *//p' posthog_flutter/pubspec.yaml | tr -d '[:space:]')
  if ! [[ "$CORE_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "posthog_flutter version '$CORE_VERSION' is not X.Y.Z, so $PACKAGE can't pin it" >&2
    exit 1
  fi
  NEXT_PATCH="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
  # perl -pi does nothing when nothing matches, so check the line exists first
  if ! grep -q '^  posthog_flutter: ' "$PACKAGE/pubspec.yaml"; then
    echo "$PACKAGE/pubspec.yaml has no posthog_flutter dependency" >&2
    exit 1
  fi
  # A range, not a bare version: pub publish fails validation on a dependency that allows only one version.
  perl -pi -e "s/^  posthog_flutter: .*/  posthog_flutter: '>=$CORE_VERSION <$NEXT_PATCH'/" "$PACKAGE/pubspec.yaml"
fi

# Replace Flutter `version` with the given version
perl -pi -e "s/^version: .*/version: $NEW_VERSION/" "$PACKAGE/pubspec.yaml"
