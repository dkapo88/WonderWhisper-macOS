#!/bin/bash
# Dead-code check: scans WonderWhisper with Periphery and fails on unused declarations that are
# not in the checked-in baseline (.periphery-baseline.json). Scripts/check.sh runs it after the
# tests with --skip-build, reusing their index store instead of building again.
#
# Usage:  Scripts/check-deadcode.sh [--skip-build] [--index-store-path PATH] [--update-baseline]
#
#   (no options)        build app and tests (build-for-testing, incremental) into the derived data
#                       folder, then scan its index store
#   --skip-build        scan the index store already in the derived data folder
#   --index-store-path  scan this index store (implies --skip-build)
#   --update-baseline   rewrite .periphery-baseline.json from this scan, for deliberately deferred
#                       dead code or to drop entries that are gone; commit the result
#
# Environment:
#   WW_DERIVED_DATA        derived data folder; falls back to WW_CHECK_DERIVED_DATA, then build/check
#   WW_CHECK_CI=1          build without a signing identity, as in Scripts/check.sh
#   PERIPHERY              periphery binary (default: periphery on PATH)
#
# Install Periphery: brew install periphery
# Exits 0 when there is no new dead code, 1 when there is, 2 when the scan could not run.

set -uo pipefail
cd "$(dirname "$0")/.."

BASELINE=".periphery-baseline.json"
DERIVED="${WW_DERIVED_DATA:-${WW_CHECK_DERIVED_DATA:-build/check}}"
LOGS="$DERIVED/logs"
SKIP_BUILD=0
INDEX_STORE=""
MODE="check"

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    --index-store-path)
      [ $# -ge 2 ] || { echo "error: --index-store-path needs a path" >&2; exit 2; }
      INDEX_STORE="$2"; SKIP_BUILD=1; shift ;;
    --update-baseline) MODE="update" ;;
    -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option $1 (see Scripts/check-deadcode.sh --help)" >&2; exit 2 ;;
  esac
  shift
done
INDEX_STORE="${INDEX_STORE:-$DERIVED/Index.noindex/DataStore}"
mkdir -p "$LOGS"

PERIPHERY="${PERIPHERY:-periphery}"
if ! command -v "$PERIPHERY" >/dev/null 2>&1; then
  echo "error: periphery-missing: Periphery is not installed, so dead code cannot be checked." >&2
  echo "  Install it with: brew install periphery" >&2
  echo "  (or point PERIPHERY at the binary)" >&2
  exit 2
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
  XCODE_ARGS=(
    -project "WonderWhisper.xcodeproj"
    -scheme "WonderWhisper"
    -destination "platform=macOS"
    -skipPackagePluginValidation
    -derivedDataPath "$DERIVED"
    COMPILER_INDEX_STORE_ENABLE=YES
  )
  if [ "${WW_CHECK_CI:-0}" = "1" ]; then
    XCODE_ARGS+=(-skipMacroValidation CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
      DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO)
  fi
  echo "building app and tests for the index store (log: $LOGS/deadcode-build.log)"
  if ! xcodebuild "${XCODE_ARGS[@]}" build-for-testing >"$LOGS/deadcode-build.log" 2>&1; then
    grep -E "error:|\*\* TEST BUILD FAILED" "$LOGS/deadcode-build.log" | head -20 >&2
    echo "error: deadcode-build-failed: the build failed; see $LOGS/deadcode-build.log" >&2
    exit 2
  fi
fi

if [ ! -d "$INDEX_STORE" ]; then
  echo "error: index-store-missing: no index store at $INDEX_STORE." >&2
  echo "  Build first (run Scripts/check-deadcode.sh without --skip-build), or pass" >&2
  echo "  --index-store-path <DerivedData>/Index.noindex/DataStore" >&2
  exit 2
fi

RESULTS="$LOGS/periphery.json"
echo "periphery $("$PERIPHERY" version 2>/dev/null) scanning $INDEX_STORE"
if ! "$PERIPHERY" scan --config .periphery.yml --skip-build --index-store-path "$INDEX_STORE" \
  --format json --quiet >"$RESULTS" 2>"$LOGS/periphery.log"; then
  tail -20 "$LOGS/periphery.log" >&2
  echo "error: periphery-scan-failed: Periphery did not finish; see $LOGS/periphery.log" >&2
  exit 2
fi

python3 Scripts/periphery_baseline.py "$MODE" --results "$RESULTS" --baseline "$BASELINE" \
  --root "$PWD"
