#!/usr/bin/env bash
# tests/test-runner-hygiene.sh — the assertion helpers and test.sh must not lie.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/test-helpers.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-runner-hygiene ==="

# (a) An early match in a large haystack must never report a false FAIL.
# With `echo | grep -q` under pipefail, grep exits first and echo gets SIGPIPE.
FILLER=$(head -c 1048576 /dev/zero | tr '\0' 'x' | fold -w 100)
BIG=$'NEEDLE-AT-START\n'"$FILLER"
FALSE_FAILS=0
for _ in $(seq 200); do
  OUT=$(assert_contains "early needle" "NEEDLE-AT-START" "$BIG")
  [[ "$OUT" == *"PASS:"* ]] || FALSE_FAILS=$((FALSE_FAILS + 1))
done
assert_eq "assert_contains: no false FAILs in 200 runs on a 1 MB haystack" "0" "$FALSE_FAILS"

# (b) The runner reports failing files and still prints the total.
# Guard: a test.sh without the override would run the real suite, this file included.
if ! grep -q 'BRIDGE_TEST_DIR' "$ROOT_DIR/test.sh"; then
  assert_eq "test.sh supports BRIDGE_TEST_DIR" "yes" "no"
  print_results
fi

FAKES="$TEST_TMPDIR/fake tests"
mkdir -p "$FAKES"
cat > "$FAKES/test-a-failing.sh" <<'FAKE'
echo "  FAIL: deliberately broken"
echo "Results: 2 passed, 1 failed"
exit 1
FAKE
cat > "$FAKES/test-b-crashing.sh" <<'FAKE'
echo "crash-marker-output"
exit 7
FAKE
cat > "$FAKES/test-c-passing.sh" <<'FAKE'
echo "Results: 3 passed, 0 failed"
FAKE

RC=0
RUN=$(BRIDGE_TEST_DIR="$FAKES" bash "$ROOT_DIR/test.sh" 2>&1) || RC=$?

assert_eq "runner exits 1" "1" "$RC"
assert_contains "failing file is named with counts" "test-a-failing.sh — 2 passed, 1 failed" "$RUN"
assert_contains "failing assertion is shown" "FAIL: deliberately broken" "$RUN"
assert_contains "crashing file is named with exit code" "test-b-crashing.sh — exited 7 (no FAIL lines)" "$RUN"
assert_contains "crashing file output is shown" "crash-marker-output" "$RUN"
assert_contains "later passing file still runs" "test-c-passing.sh — 3 passed" "$RUN"
assert_contains "total line prints" "Total: 5 passed, 2 failed" "$RUN"
assert_contains "failed list names both" "Failed tests: test-a-failing.sh test-b-crashing.sh" "$RUN"

# A crash alone (no FAIL lines anywhere) must still fail the run.
rm "$FAKES/test-a-failing.sh"
RC=0
RUN=$(BRIDGE_TEST_DIR="$FAKES" bash "$ROOT_DIR/test.sh" 2>&1) || RC=$?
assert_eq "crash-only run exits 1" "1" "$RC"

print_results
