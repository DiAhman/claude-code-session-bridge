#!/usr/bin/env bash
# tests/test-hook-self-heal.sh — check-inbox.sh (hooks run outside any sandbox)
# relaunches a registered session's dead heartbeat-daemon and inbox-watcher,
# without changing its stdout. Models the Codex case: a join run inside the
# sandbox leaves namespace-local PIDs in the pid files, a fresh tick from the
# daemon's first write, and no live daemon.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
S="$PLUGIN_DIR/scripts"
CHECK_INBOX="$S/check-inbox.sh"
source "$S/lib/stale-check.sh"

TEST_TMPDIR=$(mktemp -d)
# Unique project name: inbox-watcher's command line carries only <sid> <project>.
PROJ="heal$$x$RANDOM"

# kill_ours — stop only daemons started for this test: heartbeat-daemons whose
# command line names a session dir under TEST_TMPDIR, watchers for PROJ.
kill_ours() {
  [ -n "$TEST_TMPDIR" ] && [ -d "$TEST_TMPDIR" ] || return 0
  case "$TEST_TMPDIR" in /*/*) ;; *) return 0 ;; esac
  local P
  for P in $(pgrep -f "heartbeat-daemon\.sh $TEST_TMPDIR/" 2>/dev/null || true) \
           $(pgrep -f "inbox-watcher\.sh [a-z0-9]{6} $PROJ\$" 2>/dev/null || true); do
    kill -9 "$P" 2>/dev/null || true
  done
}
cleanup() { kill_ours; rm -rf "$TEST_TMPDIR"; }
trap cleanup EXIT

echo "=== test-hook-self-heal.sh ==="

export BRIDGE_DIR="$TEST_TMPDIR/bridge"
bash "$S/project-create.sh" "$PROJ" > /dev/null

# new_session <name> — join from its own project dir; prints "<sid>|<dir>|<session-dir>"
new_session() {
  local D="$TEST_TMPDIR/$1" SID
  mkdir -p "$D"
  SID=$(PROJECT_DIR="$D" bash "$S/project-join.sh" "$PROJ" --role specialist)
  printf '%s|%s|%s' "$SID" "$D" "$BRIDGE_DIR/projects/$PROJ/sessions/$SID"
}

# count_hb <session-dir> / count_w <sid> — live producers for that session
count_hb() { { pgrep -f "heartbeat-daemon\.sh $1\$" 2>/dev/null || true; } | wc -l | tr -d ' '; }
count_w()  { { pgrep -f "inbox-watcher\.sh $1 $PROJ\$" 2>/dev/null || true; } | wc -l | tr -d ' '; }
count_all_hb() { { pgrep -f "heartbeat-daemon\.sh $TEST_TMPDIR/" 2>/dev/null || true; } | wc -l | tr -d ' '; }

# sandbox_death <sid> <session-dir> — kill this session's producers and leave
# what a sandboxed join leaves behind: foreign PIDs and a fresh tick.
sandbox_death() {
  local SID="$1" SD="$2" P
  for P in $(pgrep -f "heartbeat-daemon\.sh $SD\$" || true) $(pgrep -f "inbox-watcher\.sh $SID $PROJ\$" || true); do
    kill -9 "$P" 2>/dev/null || true
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(count_hb "$SD")" = 0 ] && [ "$(count_w "$SID")" = 0 ] && break
    sleep 0.1
  done
  echo 30 > "$SD/heartbeat-daemon.pid"
  echo 27 > "$SD/watcher.pid"
  date -u -d "@$(( $(date +%s) - 2 ))" +"%Y-%m-%dT%H:%M:%SZ" > "$SD/heartbeat-daemon.tick" 2>/dev/null \
    || date -u -r "$(( $(date +%s) - 2 ))" +"%Y-%m-%dT%H:%M:%SZ" > "$SD/heartbeat-daemon.tick"
}

# run_ci <dir> <host> [args] — check-inbox from that project dir
run_ci() {
  local D="$1" H="$2"; shift 2
  (cd "$D" && env -u BRIDGE_SESSION_ID PROJECT_DIR="$D" BRIDGE_HOST="$H" bash "$CHECK_INBOX" "$@")
}

# ---------------------------------------------------------------------------
for MODE in default rate-limited drain; do
  echo ""
  echo "Test: ${MODE}_heals_dead_producers"
  IFS='|' read -r SID D SD <<< "$(new_session "s-$MODE")"
  ARGS=(); [ "$MODE" != default ] && ARGS=("--$MODE")
  BEFORE=$(run_ci "$D" codex ${ARGS[@]+"${ARGS[@]}"})      # producers alive
  rm -f "$BRIDGE_DIR/.last_inbox_check_$SID"
  sandbox_death "$SID" "$SD"
  OLD_TICK=$(cat "$SD/heartbeat-daemon.tick")
  AFTER=$(run_ci "$D" codex ${ARGS[@]+"${ARGS[@]}"})
  assert_eq "$MODE: stdout unchanged" "$BEFORE" "$AFTER"
  HB=$(cat "$SD/heartbeat-daemon.pid" 2>/dev/null || echo "")
  assert_eq "$MODE: heartbeat-daemon alive (anchored)" "yes" \
    "$(is_producer_alive "$HB" 'heartbeat-daemon\.sh' "$SD" && echo yes || echo no)"
  assert_eq "$MODE: tick refreshed" "yes" "$([ "$(cat "$SD/heartbeat-daemon.tick")" \> "$OLD_TICK" ] && echo yes || echo no)"
  W=$(cat "$SD/watcher.pid" 2>/dev/null || echo "")
  assert_eq "$MODE: watcher alive (anchored)" "yes" \
    "$(is_producer_alive "$W" 'inbox-watcher\.sh' "$SID" "$PROJ" && echo yes || echo no)"
  assert_eq "$MODE: one heartbeat-daemon" "1" "$(count_hb "$SD")"
  assert_eq "$MODE: one watcher" "1" "$(count_w "$SID")"
  # a second run with everything alive spawns nothing
  run_ci "$D" codex ${ARGS[@]+"${ARGS[@]}"} > /dev/null
  assert_eq "$MODE: still one heartbeat-daemon" "1" "$(count_hb "$SD")"
  assert_eq "$MODE: still one watcher" "1" "$(count_w "$SID")"
done

# ---------------------------------------------------------------------------
for MODE in stop-hook summary-only; do
  echo ""
  echo "Test: ${MODE}_does_not_heal"
  IFS='|' read -r SID D SD <<< "$(new_session "n-$MODE")"
  sandbox_death "$SID" "$SD"
  run_ci "$D" codex "--$MODE" > /dev/null
  assert_eq "$MODE: no heartbeat-daemon" "0" "$(count_hb "$SD")"
  assert_eq "$MODE: no watcher" "0" "$(count_w "$SID")"
done

echo ""
echo "Test: mark_post_compact_does_not_heal"
IFS='|' read -r SID D SD <<< "$(new_session "n-mark")"
sandbox_death "$SID" "$SD"
run_ci "$D" devin --mark-post-compact > /dev/null
assert_eq "mark: no heartbeat-daemon" "0" "$(count_hb "$SD")"
assert_eq "mark: no watcher" "0" "$(count_w "$SID")"

echo ""
echo "Test: offline_session_is_not_healed"
IFS='|' read -r SID D SD <<< "$(new_session "n-off")"
sandbox_death "$SID" "$SD"
set_status "$SD/manifest.json" offline
run_ci "$D" codex > /dev/null
assert_eq "offline: no heartbeat-daemon" "0" "$(count_hb "$SD")"
assert_eq "offline: no watcher" "0" "$(count_w "$SID")"

# ---------------------------------------------------------------------------
echo ""
echo "Test: concurrent_hooks_spawn_one_of_each"
IFS='|' read -r SID D SD <<< "$(new_session "c")"
sandbox_death "$SID" "$SD"
run_ci "$D" codex > "$TEST_TMPDIR/c1.out" &
P1=$!
run_ci "$D" codex --rate-limited > "$TEST_TMPDIR/c2.out" &
P2=$!
run_ci "$D" claude-code > "$TEST_TMPDIR/c3.out" &
P3=$!
wait "$P1" "$P2" "$P3"
sleep 0.5
assert_eq "concurrent: exactly one heartbeat-daemon" "1" "$(count_hb "$SD")"
assert_eq "concurrent: exactly one watcher" "1" "$(count_w "$SID")"

# ---------------------------------------------------------------------------
for H in claude-code devin; do
  echo ""
  echo "Test: ${H}_heals_heartbeat_only"
  IFS='|' read -r SID D SD <<< "$(new_session "h-$H")"
  sandbox_death "$SID" "$SD"
  run_ci "$D" "$H" > /dev/null
  assert_eq "$H: one heartbeat-daemon" "1" "$(count_hb "$SD")"
  assert_eq "$H: no watcher spawned" "0" "$(count_w "$SID")"
done

# ---------------------------------------------------------------------------
# Claude Code runs a SessionStart group's hooks in parallel: auto-join's
# resume-session.sh races check-inbox.sh --drain on every restart.
echo ""
echo "Test: resume_and_drain_race_spawn_one_daemon"
IFS='|' read -r SID D SD <<< "$(new_session "race")"
RACE_BAD=0
for I in $(seq 1 20); do
  sandbox_death "$SID" "$SD"
  [ $((I % 2)) = 0 ] && rm -f "$SD/heartbeat-daemon.pid"
  set_status "$SD/manifest.json" stale
  (cd "$D" && env -u BRIDGE_SESSION_ID PROJECT_DIR="$D" BRIDGE_HOST=claude-code bash "$S/resume-session.sh" > /dev/null 2>&1) &
  R1=$!
  run_ci "$D" claude-code --drain > /dev/null &
  R2=$!
  wait "$R1" "$R2" || true
  sleep 0.3
  N_HB=$(count_hb "$SD"); N_W=$(count_w "$SID")
  if [ "$N_HB" != 1 ] || [ "$N_W" != 1 ]; then
    RACE_BAD=$((RACE_BAD + 1)); echo "    iteration $I: daemons=$N_HB watchers=$N_W"
  fi
done
assert_eq "race: exactly one daemon and one watcher in all 20 iterations" "0" "$RACE_BAD"

echo ""
echo "Test: close_session_kills_duplicate_daemon"
IFS='|' read -r SID D SD <<< "$(new_session "dup")"
# A duplicate with no pid file, as an unlocked spawn race would leave.
setsid nohup bash "$S/heartbeat-daemon.sh" "$SD" </dev/null >/dev/null 2>&1 &
sleep 0.5
assert_eq "dup: two daemons before close" "2" "$(count_hb "$SD")"
(cd "$D" && env -u BRIDGE_SESSION_ID PROJECT_DIR="$D" bash "$S/close-session.sh" > /dev/null 2>&1) || true
for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(count_hb "$SD")" = 0 ] && break; sleep 0.2; done
assert_eq "dup: no daemon after close" "0" "$(count_hb "$SD")"

# ---------------------------------------------------------------------------
echo ""
echo "Test: unregistered_cwd_spawns_nothing"
U="$TEST_TMPDIR/unregistered"; mkdir -p "$U"
BEFORE_HB=$(count_all_hb)
OUT=$(cd "$U" && env -u BRIDGE_SESSION_ID PROJECT_DIR="$U" BRIDGE_HOST=codex bash "$CHECK_INBOX")
assert_eq "unregistered: no new heartbeat-daemon" "$BEFORE_HB" "$(count_all_hb)"
assert_eq "unregistered: bare continue" '{"continue": true}' "$OUT"

print_results
