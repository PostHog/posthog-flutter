#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
PACKAGE="posthog_flutter"
UPDATE=false

while (( "$#" )); do
  key="$1"
  shift
  case "$key" in
    -u|--update)
      UPDATE=true
      ;;
    -\?|-h|--help)
      cat <<'EOF'
Usage: scripts/check-api-dart.sh [--update] [package]

Checks the public Dart API of package (default posthog_flutter) against api/<package>.api.json.
Use --update after intentional public API changes.
EOF
      exit
      ;;
    -*)
      echo "Unknown option: $key" >&2
      exit 1
      ;;
    *)
      PACKAGE="$key"
      ;;
  esac
done
PACKAGE="${PACKAGE%/}"

if [[ ! -d "$ROOT_DIR/$PACKAGE" ]]; then
  echo "Unknown package: $PACKAGE" >&2
  exit 1
fi

SNAPSHOT_FILE="$ROOT_DIR/api/$PACKAGE.api.json"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

RAW_API="$TMP_DIR/$PACKAGE.raw.api.json"
GENERATED_API="$TMP_DIR/$PACKAGE.api.json"

cd "$ROOT_DIR/$PACKAGE"
dart run dart_apitool:main extract \
  --input . \
  --output "$RAW_API" \
  --force-use-flutter

dart run "$ROOT_DIR/scripts/annotate-api-dart.dart" "$RAW_API" "$ROOT_DIR/$PACKAGE"

python3 - "$RAW_API" "$GENERATED_API" "$SNAPSHOT_FILE" <<'PY'
import json
import sys
from pathlib import Path

raw_path = Path(sys.argv[1])
out_path = Path(sys.argv[2])
data = json.loads(raw_path.read_text())
package_api = data.get("packageApi", {})
# dart_apitool writes a temporary package path that changes on every run.
package_api.pop("packagePath", None)
# Keep the checked-in public API snapshot independent from release bumps.
package_api["packageVersion"] = "<version>"
for dependency in package_api.get("packageDependencies", []):
    if dependency["packageName"] == "posthog_flutter":
        dependency["packageVersion"] = "<version>"
# File enumeration order differs between platforms. Preserve the baseline's
# declaration order without sorting parameters or other ordered API members.
snapshot_path = Path(sys.argv[3])
baseline = json.loads(snapshot_path.read_text()).get("packageApi", {}) if snapshot_path.exists() else {}
for collection in ("interfaceDeclarations", "executableDeclarations", "fieldDeclarations", "typeAliasDeclarations"):
    order = {
        (item.get("relativePath", ""), item["name"]): index
        for index, item in enumerate(baseline.get(collection, []))
    }
    package_api.get(collection, []).sort(key=lambda item: (
        order.get((item.get("relativePath", ""), item["name"]), len(order)),
        item.get("relativePath", ""),
        item["name"],
    ))
out_path.write_text(json.dumps(data, indent=4, sort_keys=True) + "\n")
PY

if $UPDATE; then
  mkdir -p "$(dirname "$SNAPSHOT_FILE")"
  cp "$GENERATED_API" "$SNAPSHOT_FILE"
  echo "Updated $SNAPSHOT_FILE"
  exit
fi

if [[ ! -f "$SNAPSHOT_FILE" ]]; then
  echo "Missing public API snapshot: $SNAPSHOT_FILE" >&2
  echo "Run scripts/check-api-dart.sh --update $PACKAGE to create it." >&2
  exit 1
fi

if diff -u "$SNAPSHOT_FILE" "$GENERATED_API"; then
  echo "$PACKAGE public API snapshot is up to date."
else
  echo "$PACKAGE public API changed. Run scripts/check-api-dart.sh --update $PACKAGE if intentional." >&2
  exit 1
fi
