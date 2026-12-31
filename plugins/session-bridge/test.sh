#!/usr/bin/env bash
# test.sh — Run the full claude-bridge test suite
set -euo pipefail

# Tests that spawn heartbeat-daemon via send-message.sh -> ensure_producer_alive
# get the default 60s interval otherwise, extending suite runtime by ~60s per
# test file that hits the path. test-heartbeat-daemon.sh already overrides
# per-invocation; test-heartbeat-on-traffic.sh uses 60 deliberately.
export HEARTBEAT_INTERVAL=1
# An operator-exported BRIDGE_HOST would change host-dependent behaviour under test.
unset BRIDGE_HOST

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

PASS_TOTAL=0
FAIL_TOTAL=0
FAILED_TESTS=()

# BRIDGE_TEST_DIR lets test-runner-hygiene.sh point the runner at fake test files.
for t in "${BRIDGE_TEST_DIR:-tests}"/test-*.sh; do
  [ "$(basename "$t")" = "test-helpers.sh" ] && continue

  # A failing file must not abort the runner before it is reported.
  OUTPUT=$(bash "$t" 2>&1) && RC=0 || RC=$?
  PASS=$(grep -oE '[0-9]+ passed' <<<"$OUTPUT" | tail -1 | grep -oE '[0-9]+') || PASS=0
  FAIL=$(grep -oE '[0-9]+ failed' <<<"$OUTPUT" | tail -1 | grep -oE '[0-9]+') || FAIL=0
  PASS_TOTAL=$((PASS_TOTAL + PASS))
  FAIL_TOTAL=$((FAIL_TOTAL + FAIL))

  if [ "$FAIL" -gt 0 ]; then
    echo "✘ $(basename "$t") — $PASS passed, $FAIL failed"
    grep "  FAIL:" <<<"$OUTPUT" | sed 's/^/    /' || true
    FAILED_TESTS+=("$(basename "$t")")
  elif [ "$RC" -ne 0 ]; then
    echo "✘ $(basename "$t") — exited $RC (no FAIL lines)"
    tail -n 20 <<<"$OUTPUT" | sed 's/^/    /'
    FAIL_TOTAL=$((FAIL_TOTAL + 1))
    FAILED_TESTS+=("$(basename "$t")")
  else
    echo "✔ $(basename "$t") — $PASS passed"
  fi
done

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Total: $PASS_TOTAL passed, $FAIL_TOTAL failed"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [ "$FAIL_TOTAL" -gt 0 ]; then
  echo ""
  echo "Failed tests: ${FAILED_TESTS[*]}"
  exit 1
fi
