#!/usr/bin/env bash
# tests/test-producer-liveness-ns.sh — Producer liveness when the daemon PID is
# invisible (Codex sandbox PID namespace), and close-session kill guards against
# PID files that point at an unrelated process.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CLOSE="$PLUGIN_DIR/scripts/close-session.sh"
source "$PLUGIN_DIR/scripts/lib/stale-check.sh"

# The freshness window depends on the interval; test.sh exports 1.
export HEARTBEAT_INTERVAL=60

TEST_TMPDIR=$(mktemp -d)
SPAWNED_PIDS=()
cleanup() {
  local p
  for p in "${SPAWNED_PIDS[@]:-}"; do
    [ -n "$p" ] && kill "$p" 2>/dev/null || true
  done
  pkill -f "$TEST_TMPDIR" 2>/dev/null || true
  rm -rf "$TEST_TMPDIR"
}
trap cleanup EXIT

BRIDGE_DIR="$TEST_TMPDIR/bridge"
DEAD_PID=999999

# stamp <seconds-ago> — ISO 8601 UTC timestamp in the past.
stamp() {
  local E=$(( $(date -u +%s) - $1 ))
  date -u -r "$E" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -d "@$E" +"%Y-%m-%dT%H:%M:%SZ"
}

daemon_count() {
  pgrep -f "heartbeat-daemon.sh $1" 2>/dev/null | wc -l | tr -d ' '
}

fresh_rc() {
  if heartbeat_is_fresh "$1"; then echo 0; else echo 1; fi
}

echo "=== test-producer-liveness-ns.sh ==="

echo ""
echo "Test 1: heartbeat_is_fresh window is 2 * HEARTBEAT_INTERVAL + 5"
S1=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0001")
stamp 100 > "$S1/heartbeat"
assert_eq "100s old is fresh at interval 60" "0" "$(fresh_rc "$S1")"
stamp 140 > "$S1/heartbeat"
assert_eq "140s old is not fresh at interval 60" "1" "$(fresh_rc "$S1")"
assert_eq "unset interval defaults to 60" "0" "$(stamp 100 > "$S1/heartbeat"; unset HEARTBEAT_INTERVAL; fresh_rc "$S1")"
assert_eq "100s old is not fresh at interval 1" "1" "$(HEARTBEAT_INTERVAL=1; fresh_rc "$S1")"
rm -f "$S1/heartbeat"
assert_eq "missing heartbeat is not fresh" "1" "$(fresh_rc "$S1")"

echo ""
echo "Test 2: fresh heartbeat + invisible PID does not spawn"
S2=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0002")
printf '%s' "$DEAD_PID" > "$S2/heartbeat-daemon.pid"
RC=0; ensure_producer_alive "$S2" || RC=$?
assert_eq "ensure_producer_alive returns 0" "0" "$RC"
assert_eq "no daemon spawned" "0" "$(daemon_count "$S2")"
assert_eq "PID file untouched" "$DEAD_PID" "$(cat "$S2/heartbeat-daemon.pid")"

echo ""
echo "Test 3: stale heartbeat + dead PID spawns a daemon"
S3=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0003")
stamp 3600 > "$S3/heartbeat"
printf '%s' "$DEAD_PID" > "$S3/heartbeat-daemon.pid"
RC=0; ensure_producer_alive "$S3" || RC=$?
NEW_PID=$(cat "$S3/heartbeat-daemon.pid" 2>/dev/null || echo "")
SPAWNED_PIDS+=("$NEW_PID")
assert_eq "ensure_producer_alive returns 0" "0" "$RC"
assert_eq "one daemon spawned" "1" "$(daemon_count "$S3")"
assert_eq "PID file replaced" "yes" "$([ -n "$NEW_PID" ] && [ "$NEW_PID" != "$DEAD_PID" ] && echo yes || echo no)"

echo ""
echo "Test 4: close-session does not kill an unrelated process named in PID files"
S4=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0004")
sleep 300 &
BYSTANDER=$!
SPAWNED_PIDS+=("$BYSTANDER")
printf '%s' "$BYSTANDER" > "$S4/heartbeat-daemon.pid"
printf '%s' "$BYSTANDER" > "$S4/watcher.pid"
BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="ns0004" bash "$CLOSE"
sleep 0.2
assert_eq "bystander still alive" "yes" "$(kill -0 "$BYSTANDER" 2>/dev/null && echo yes || echo no)"
assert_json_field "status is offline" "$S4/manifest.json" '.status' "offline"

echo ""
echo "Test 5: close-session still kills a real inbox-watcher"
S5=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0005")
FAKE_WATCHER="$TEST_TMPDIR/inbox-watcher.sh"
printf '%s\n' 'trap '\''kill "$!" 2>/dev/null; exit 0'\'' TERM' 'sleep 300 &' 'wait' > "$FAKE_WATCHER"
bash "$FAKE_WATCHER" </dev/null >/dev/null 2>&1 &
W_PID=$!
SPAWNED_PIDS+=("$W_PID")
sleep 0.2
printf '%s' "$W_PID" > "$S5/watcher.pid"
BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="ns0005" bash "$CLOSE"
RC=0; wait "$W_PID" 2>/dev/null || RC=$?
assert_eq "watcher exited on TERM" "0" "$RC"

print_results
