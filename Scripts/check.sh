#!/bin/bash
# The single check for WonderWhisper. Run it before every push; CI runs the same script.
#
# Usage:  Scripts/check.sh
#
# Steps, in order (a failed build skips the Xcode tests):
#   1. secrets  grep-based scan of tracked files for private keys and common API key shapes
#   2. python   the appcast and webhook-receiver script tests
#   3. build    xcodebuild Debug build with the repo's standard flags
#   4. test     the full Swift Testing suite
#   5. deadcode Periphery dead-code scan of the tests' index store against .periphery-baseline.json
#               (Scripts/check-deadcode.sh --skip-build; needs `brew install periphery`)
#
# Environment:
#   WW_CHECK_DERIVED_DATA  derived data folder (default: build/check, ignored by Git and kept
#                          per worktree so parallel checks never share build products)
#   WW_CHECK_CI=1          for CI runners: build and test without a signing identity (ad-hoc,
#                          no hardened runtime) and skip package macro validation, since a
#                          runner holds neither the team's certificates nor Xcode's macro trust
#
# Exits non-zero when any step fails. Logs go to $WW_CHECK_DERIVED_DATA/logs/.

set -uo pipefail
cd "$(dirname "$0")/.."

DERIVED="${WW_CHECK_DERIVED_DATA:-build/check}"
LOGS="$DERIVED/logs"
mkdir -p "$LOGS"

XCODE_ARGS=(
  -project "WonderWhisper.xcodeproj"
  -scheme "WonderWhisper"
  -destination "platform=macOS"
  -skipPackagePluginValidation
  -derivedDataPath "$DERIVED"
  COMPILER_INDEX_STORE_ENABLE=YES
)
if [ "${WW_CHECK_CI:-0}" = "1" ]; then
  XCODE_ARGS+=(
    -skipMacroValidation
    CODE_SIGN_IDENTITY=-
    CODE_SIGN_STYLE=Manual
    DEVELOPMENT_TEAM=
    ENABLE_HARDENED_RUNTIME=NO
  )
fi

SUMMARY=()
FAILED=0
record() { # step, status, detail
  SUMMARY+=("$(printf '%-8s %-5s %s' "$1" "$2" "$3")")
  [ "$2" = "PASS" ] || [ "$2" = "SKIP" ] || FAILED=1
}
elapsed() { echo "$(( $(date +%s) - $1 ))s"; }

# 1. Secrets. Prints only file:line and the pattern name, never the matched value.
echo "==> secrets"
start=$(date +%s)
SECRET_PATTERNS=(
  "private key:-----BEGIN ([A-Z]+ )?PRIVATE KEY-----"
  "AWS access key:AKIA[0-9A-Z]{16}"
  "GitHub token:gh[pousr]_[A-Za-z0-9]{36,}"
  "OpenAI-style key:sk-(proj-)?[A-Za-z0-9_-]{32,}"
  "Groq key:gsk_[A-Za-z0-9]{40,}"
  "Slack token:xox[abposr]-[A-Za-z0-9-]{10,}"
  "Google API key:AIza[0-9A-Za-z_-]{35}"
)
secret_hits=0
for entry in "${SECRET_PATTERNS[@]}"; do
  name="${entry%%:*}"
  pattern="${entry#*:}"
  while IFS= read -r location; do
    [ -n "$location" ] || continue
    echo "  possible $name at $location"
    secret_hits=$((secret_hits + 1))
  done < <(git grep -nIE -e "$pattern" -- . ':!Scripts/check.sh' | cut -d: -f1,2)
done
if [ "$secret_hits" -eq 0 ]; then
  record secrets PASS "0 hits in tracked files ($(elapsed "$start"))"
else
  record secrets FAIL "$secret_hits possible secret(s) in tracked files"
fi

# 2. Python script tests.
echo "==> python"
start=$(date +%s)
py_failed=0
python3 Scripts/test_update_appcast.py >"$LOGS/python.log" 2>&1 || py_failed=1
python3 Scripts/test_periphery_baseline.py >>"$LOGS/python.log" 2>&1 || py_failed=1
python3 -m unittest discover -s Scripts/webhook-receiver >>"$LOGS/python.log" 2>&1 || py_failed=1
if [ "$py_failed" -eq 0 ]; then
  record python PASS "appcast + periphery baseline + webhook-receiver ($(elapsed "$start"))"
else
  tail -20 "$LOGS/python.log"
  record python FAIL "see $LOGS/python.log"
fi

# 3. Build.
echo "==> build"
start=$(date +%s)
if xcodebuild "${XCODE_ARGS[@]}" -configuration Debug build >"$LOGS/build.log" 2>&1; then
  record build PASS "Debug ($(elapsed "$start"))"
  build_ok=1
else
  grep -E "error:|\*\* BUILD FAILED" "$LOGS/build.log" | head -20
  record build FAIL "see $LOGS/build.log"
  build_ok=0
fi

# 4. Tests.
echo "==> test"
if [ "$build_ok" -eq 1 ]; then
  start=$(date +%s)
  xcodebuild "${XCODE_ARGS[@]}" test >"$LOGS/test.log" 2>&1
  test_exit=$?
  passed=$(grep -c "^Test case '.*' passed on" "$LOGS/test.log")
  failed=$(grep -c "^Test case '.*' failed on" "$LOGS/test.log")
  skipped=$(grep -c "^Test case '.*' skipped on" "$LOGS/test.log")
  counts="$passed passed, $failed failed, $skipped skipped"
  if [ "$test_exit" -eq 0 ] && [ "$failed" -eq 0 ]; then
    record test PASS "$counts ($(elapsed "$start"))"
  else
    grep "^Test case '.*' failed on" "$LOGS/test.log" | sed "s/^Test case '\(.*\)' failed on.*/  failed: \1/"
    if [ "$failed" -eq 0 ]; then
      grep -E "error:|crashed|Restarting after|\*\* TEST FAILED" "$LOGS/test.log" | head -20
    fi
    record test FAIL "$counts, xcodebuild exit $test_exit; see $LOGS/test.log"
  fi
else
  record test SKIP "build failed"
fi

# 5. Dead code. Reuses the index store the build and tests just wrote, so nothing is rebuilt.
echo "==> deadcode"
if [ "$build_ok" -eq 1 ]; then
  start=$(date +%s)
  WW_DERIVED_DATA="$DERIVED" Scripts/check-deadcode.sh --skip-build 2>&1 | tee "$LOGS/deadcode.log"
  deadcode_exit=${PIPESTATUS[0]}
  if [ "$deadcode_exit" -eq 0 ]; then
    record deadcode PASS "$(grep -m1 '^dead code:' "$LOGS/deadcode.log" | cut -d: -f2- \
      | sed 's/^ //') ($(elapsed "$start"))"
  elif [ "$deadcode_exit" -eq 1 ]; then
    record deadcode FAIL "new unused code, listed above; see $LOGS/deadcode.log"
  else
    record deadcode FAIL "scan did not run (exit $deadcode_exit); see $LOGS/deadcode.log"
  fi
else
  record deadcode SKIP "build failed"
fi

echo
echo "==> check summary"
printf '  %s\n' "${SUMMARY[@]}"
if [ "$FAILED" -eq 0 ]; then
  echo "CHECK PASSED"
else
  echo "CHECK FAILED"
fi
exit "$FAILED"
