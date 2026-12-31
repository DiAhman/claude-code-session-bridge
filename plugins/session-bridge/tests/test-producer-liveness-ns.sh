#!/usr/bin/env bash
# tests/test-producer-liveness-ns.sh — Producer liveness when the daemon PID is
# invisible (Codex sandbox PID namespace), and close-session kill guards against
# PID files that point at an unrelated process.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CLOSE="$PLUGIN_DIR/scripts/close-session.sh"
REMOVE="$PLUGIN_DIR/scripts/remove-session.sh"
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
echo "Test 1: heartbeat_is_fresh reads the daemon tick, window 2 * HEARTBEAT_INTERVAL + 5"
S1=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0001")
assert_eq "fresh heartbeat without a tick is not fresh" "1" "$(fresh_rc "$S1")"
stamp 100 > "$S1/heartbeat-daemon.tick"
assert_eq "100s old is fresh at interval 60" "0" "$(fresh_rc "$S1")"
assert_eq "unset interval defaults to 60" "0" "$(unset HEARTBEAT_INTERVAL; fresh_rc "$S1")"
assert_eq "100s old is not fresh at interval 1" "1" "$(HEARTBEAT_INTERVAL=1; fresh_rc "$S1")"
stamp 140 > "$S1/heartbeat-daemon.tick"
assert_eq "140s old is not fresh at interval 60" "1" "$(fresh_rc "$S1")"

echo ""
echo "Test 2: fresh tick + invisible PID does not spawn"
S2=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0002")
stamp 0 > "$S2/heartbeat-daemon.tick"
stamp 3600 > "$S2/heartbeat"
printf '%s' "$DEAD_PID" > "$S2/heartbeat-daemon.pid"
RC=0; ensure_producer_alive "$S2" || RC=$?
assert_eq "ensure_producer_alive returns 0" "0" "$RC"
assert_eq "no daemon spawned" "0" "$(daemon_count "$S2")"
assert_eq "PID file untouched" "$DEAD_PID" "$(cat "$S2/heartbeat-daemon.pid")"

echo ""
echo "Test 3: fresh heartbeat + stale tick + dead PID spawns a daemon that writes the tick"
S3=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0003")
stamp 3600 > "$S3/heartbeat-daemon.tick"
OLD_TICK=$(cat "$S3/heartbeat-daemon.tick")
printf '%s' "$DEAD_PID" > "$S3/heartbeat-daemon.pid"
RC=0; ensure_producer_alive "$S3" || RC=$?
NEW_PID=$(cat "$S3/heartbeat-daemon.pid" 2>/dev/null || echo "")
SPAWNED_PIDS+=("$NEW_PID")
assert_eq "ensure_producer_alive returns 0" "0" "$RC"
assert_eq "one daemon spawned" "1" "$(daemon_count "$S3")"
assert_eq "PID file replaced" "yes" "$([ -n "$NEW_PID" ] && [ "$NEW_PID" != "$DEAD_PID" ] && echo yes || echo no)"
for _ in $(seq 40); do [ "$(cat "$S3/heartbeat-daemon.tick")" != "$OLD_TICK" ] && break; sleep 0.05; done
assert_eq "daemon wrote a fresh tick" "0" "$(fresh_rc "$S3")"
# A later loop iteration rewrites the tick too.
S3B=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns003b")
HEARTBEAT_INTERVAL=1 bash "$PLUGIN_DIR/scripts/heartbeat-daemon.sh" "$S3B" </dev/null >/dev/null 2>&1 &
SPAWNED_PIDS+=("$!")
for _ in $(seq 40); do [ -f "$S3B/heartbeat-daemon.tick" ] && break; sleep 0.05; done
stamp 3600 > "$S3B/heartbeat-daemon.tick"
sleep 1.5
assert_eq "tick rewritten on the next iteration" "0" "$(fresh_rc "$S3B")"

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
echo "Test 5: is_producer_alive rejects bad PIDs and anchors on the session"
for BAD in "" 0 00 -1 abc "12 34"; do
  assert_eq "PID '$BAD' rejected" "1" "$(if is_producer_alive "$BAD"; then echo 0; else echo 1; fi)"
done

# spawn_decoy <args...> — a TERM-able process whose cmdline carries <args>. Sets DECOY.
DECOY_SCRIPT="$TEST_TMPDIR/decoy.sh"
printf '%s\n' 'trap '\''kill "$!" 2>/dev/null; exit 0'\'' TERM' 'sleep 300 &' 'wait' > "$DECOY_SCRIPT"
spawn_decoy() {
  bash "$DECOY_SCRIPT" "$@" </dev/null >/dev/null 2>&1 &
  DECOY=$!
  SPAWNED_PIDS+=("$DECOY")
  sleep 0.2
}
alive() { kill -0 "$1" 2>/dev/null && echo yes || echo no; }
# spawn_as <argv0> <args...> — a decoy-script process whose exact argv is
# <argv0> <args...>, the shape a real producer has. Sets DECOY. Matching is on
# exact argv, so "this session's own" processes must look like real launches:
# bash <…>/heartbeat-daemon.sh <dir>, bash <…>/inbox-watcher.sh <sid> <proj>,
# timeout <n> fswatch --one-event <inbox>.
mkdir -p "$TEST_TMPDIR/fake"
cp "$DECOY_SCRIPT" "$TEST_TMPDIR/fake/heartbeat-daemon.sh"
cp "$DECOY_SCRIPT" "$TEST_TMPDIR/fake/inbox-watcher.sh"
spawn_as() {
  local A0="$1"; shift
  ( exec -a "$A0" "$@" ) </dev/null >/dev/null 2>&1 &
  DECOY=$!
  SPAWNED_PIDS+=("$DECOY")
  sleep 0.2
}

echo ""
echo "Test 6: close-session and remove-session only kill this session's processes"
for SCRIPT in close remove; do
  # Unrelated processes that merely mention the script names (a different
  # script, `bash decoy.sh heartbeat-daemon.sh <dir>`, is never a match).
  SID="${SCRIPT}-x"
  S=$(setup_project_session "$BRIDGE_DIR" "proj-$SCRIPT" "$SID")
  spawn_decoy heartbeat-daemon.sh "$S-other"; D_HB=$DECOY
  spawn_decoy inbox-watcher.sh otherid "proj-$SCRIPT"; D_W=$DECOY
  spawn_decoy inotifywait -e create "$S-other/inbox"; D_L=$DECOY
  printf '%s' "$D_HB" > "$S/heartbeat-daemon.pid"
  printf '%s' "$D_W" > "$S/watcher.pid"
  printf '%s' "$D_L" > "$S/bridge-listen-child.pid"
  stamp 0 > "$S/heartbeat-daemon.tick"
  if [ "$SCRIPT" = close ]; then
    BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="$SID" bash "$CLOSE"
    assert_file_exists "close keeps the tick" "$S/heartbeat-daemon.tick"
  else
    BRIDGE_DIR="$BRIDGE_DIR" bash "$REMOVE" "$SID"
  fi
  sleep 0.2
  assert_eq "$SCRIPT: other daemon survives" "yes" "$(alive "$D_HB")"
  assert_eq "$SCRIPT: other watcher survives" "yes" "$(alive "$D_W")"
  assert_eq "$SCRIPT: other listener child survives" "yes" "$(alive "$D_L")"

  # This session's own processes.
  SID="${SCRIPT}-y"
  S=$(setup_project_session "$BRIDGE_DIR" "proj-$SCRIPT" "$SID")
  spawn_as bash bash "$TEST_TMPDIR/fake/heartbeat-daemon.sh" "$S"; D_HB=$DECOY
  spawn_as bash bash "$TEST_TMPDIR/fake/inbox-watcher.sh" "$SID" "proj-$SCRIPT"; D_W=$DECOY
  spawn_as timeout bash "$DECOY_SCRIPT" fswatch --one-event "$S/inbox"; D_L=$DECOY
  printf '%s' "$D_HB" > "$S/heartbeat-daemon.pid"
  printf '%s' "$D_W" > "$S/watcher.pid"
  printf '%s' "$D_L" > "$S/bridge-listen-child.pid"
  if [ "$SCRIPT" = close ]; then
    BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="$SID" bash "$CLOSE"
  else
    BRIDGE_DIR="$BRIDGE_DIR" bash "$REMOVE" "$SID"
  fi
  sleep 0.2
  assert_eq "$SCRIPT: own daemon killed" "no" "$(alive "$D_HB")"
  assert_eq "$SCRIPT: own watcher killed" "no" "$(alive "$D_W")"
  assert_eq "$SCRIPT: own listener child killed" "no" "$(alive "$D_L")"
done

# A real inotifywait child, as bridge-listen.sh launches it.
if command -v inotifywait >/dev/null 2>&1; then
  S=$(setup_project_session "$BRIDGE_DIR" "proj-ns" "ns0007")
  inotifywait -t 30 -e create "$S/inbox" >/dev/null 2>&1 &
  IW=$!
  SPAWNED_PIDS+=("$IW")
  sleep 0.2
  printf '%s' "$IW" > "$S/bridge-listen-child.pid"
  BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="ns0007" bash "$CLOSE"
  sleep 0.2
  assert_eq "real inotifywait child killed" "no" "$(alive "$IW")"
fi

print_results
