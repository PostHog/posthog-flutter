#!/usr/bin/env bash
set -euo pipefail

# Compiles the latest published adapters against this checkout's posthog_flutter.
# Their published constraint accepts newer core versions, so a core change that breaks
# them breaks apps too, and the in-repo adapter code (already updated by the same PR) can't show it.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="$ROOT_DIR/posthog_flutter"

has_core_major_changeset() {
  local file
  for file in "$ROOT_DIR"/.changeset/*.md; do
    [ -e "$file" ] || continue
    if awk '
      FNR == 1 { delimiters = 0 }
      /^---[[:space:]]*$/ { delimiters++; next }
      delimiters == 1 && /^[[:space:]]*["\047]?posthog_flutter["\047]?[[:space:]]*:[[:space:]]*["\047]?major["\047]?[[:space:]]*$/ { found = 1 }
      END { exit !found }
    ' "$file"; then
      return 0
    fi
  done
  return 1
}

if has_core_major_changeset; then
  echo "::notice::A pending changeset bumps posthog_flutter by a major. Published adapters don't accept that version, so the published adapter check is skipped."
  exit 0
fi

packages="$(node "$ROOT_DIR/scripts/release-packages.cjs" list --exclude-core)"
if [ -z "$packages" ]; then
  echo "::error::No adapter packages found"
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

errors=0
broken=""

for package in $packages; do
  echo "== $package =="
  dir="$WORK_DIR/$package"
  mkdir -p "$dir/src"

  status="$(curl -sS --retry 3 --retry-all-errors --connect-timeout 10 --max-time 60 \
    -o "$dir/meta.json" -w '%{http_code}' "https://pub.dev/api/packages/$package")" || {
    echo "::error::Could not reach pub.dev for $package"
    errors=$((errors + 1))
    continue
  }
  if [ "$status" = "404" ]; then
    echo "::notice::$package is not published yet, skipping"
    continue
  fi
  if [ "$status" != "200" ]; then
    echo "::error::pub.dev returned HTTP $status for $package"
    errors=$((errors + 1))
    continue
  fi

  version="$(jq -er '.latest.version' "$dir/meta.json")"
  archive_url="$(jq -er '.latest.archive_url' "$dir/meta.json")"
  curl -sSfL --retry 3 --retry-all-errors --connect-timeout 10 --max-time 120 \
    -o "$dir/archive.tar.gz" "$archive_url" || {
    echo "::error::Could not download $package $version"
    errors=$((errors + 1))
    continue
  }
  tar -xzf "$dir/archive.tar.gz" -C "$dir/src"

  grep -v '^resolution: workspace[[:space:]]*$' "$dir/src/pubspec.yaml" > "$dir/pubspec.yaml"
  mv "$dir/pubspec.yaml" "$dir/src/pubspec.yaml"
  printf 'dependency_overrides:\n  posthog_flutter:\n    path: %s\n' "$CORE_DIR" > "$dir/src/pubspec_overrides.yaml"

  if ! (cd "$dir/src" && flutter pub get); then
    echo "::error::flutter pub get failed for $package $version against this core"
    errors=$((errors + 1))
    continue
  fi

  echo "Analyzing published $package $version"
  if ! (cd "$dir/src" && dart analyze --no-fatal-warnings lib); then
    broken="$broken $package $version"
  fi
done

set -- $broken
while [ $# -gt 0 ]; do
  echo "::error::The published $1 $2 doesn't compile against this core. Keep the old API working or make the change a core major."
  errors=$((errors + 1))
  shift 2
done

[ "$errors" -eq 0 ]
