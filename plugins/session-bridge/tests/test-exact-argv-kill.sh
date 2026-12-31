#!/usr/bin/env bash
# tests/test-exact-argv-kill.sh — is_producer_alive / producer_pids match a
# process only on its exact argv (Linux /proc): `bash <…>/heartbeat-daemon.sh
# <session-dir>`, `bash <…>/inbox-watcher.sh <sid> <project>`, and a listener
# child whose program is inotifywait/fswatch with the inbox as one whole
# argument. Processes that merely mention those words (grep, pgrep, sh -c with a
# comment, a differently named script) must not match, and close-session.sh
# must leave them running. The bridge dir has a space in it, as the live
# install's script path does.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
S="$PLUGIN_DIR/scripts"
source "$S/lib/stale-check.sh"

TEST_TMPDIR=$(mktemp -d)
PROJ="argv$$x$RANDOM"
DECOYS=()

# kill_ours — only processes started for this test: decoys by PID, daemons
# whose argv names a path under TEST_TMPDIR, watchers for PROJ.
kill_ours() {
  [ -n "$TEST_TMPDIR" ] && [ -d "$TEST_TMPDIR" ] || return 0
  case "$TEST_TMPDIR" in /*/*) ;; *) return 0 ;; esac
  local P
  for P in ${DECOYS[@]+"${DECOYS[@]}"}; do kill -9 "$P" 2>/dev/null || true; done
  for P in $(pgrep -f -- "heartbeat-daemon\.sh $TEST_TMPDIR/" 2>/dev/null || true) \
           $(pgrep -f -- "inbox-watcher\.sh [a-z0-9]{6} $PROJ\$" 2>/dev/null || true); do
    kill -9 "$P" 2>/dev/null || true
  done
}
cleanup() { kill_ours; rm -rf "$TEST_TMPDIR"; }
trap cleanup EXIT

echo "=== test-exact-argv-kill.sh ==="

if [ ! -r /proc/self/cmdline ]; then
  echo "  SKIP: no /proc (exact-argv path is Linux-only)"
  print_results
  exit 0
fi

export BRIDGE_DIR="$TEST_TMPDIR/bridge dir"
PDIR="$TEST_TMPDIR/proj"
mkdir -p "$PDIR"
bash "$S/project-create.sh" "$PROJ" > /dev/null
SID=$(PROJECT_DIR="$PDIR" bash "$S/project-join.sh" "$PROJ" --role specialist)
SD="$BRIDGE_DIR/projects/$PROJ/sessions/$SID"
for _ in $(seq 1 40); do [ -s "$SD/heartbeat-daemon.pid" ] && break; sleep 0.05; done
HB=$(cat "$SD/heartbeat-daemon.pid")
W=$(cat "$SD/watcher.pid")

# A script that only sleeps, whatever its arguments.
DECOY="$TEST_TMPDIR/decoy.sh"
printf '#!/usr/bin/env bash\nsleep 30\n' > "$DECOY"
# A script really named heartbeat-daemon.sh (wrong arity below).
mkdir -p "$TEST_TMPDIR/fake"
cp "$DECOY" "$TEST_TMPDIR/fake/heartbeat-daemon.sh"
cp "$DECOY" "$TEST_TMPDIR/fake/inbox-watcher.sh"

# spawn <argv0> <args...> — start a decoy with that argv; echoes its PID.
spawn() {
  local A0="$1"; shift
  ( exec -a "$A0" "$@" ) </dev/null >/dev/null 2>&1 &
  echo $!
  disown $! 2>/dev/null || true
}
D_GREP=$(spawn grep bash "$DECOY" -r heartbeat-daemon.sh "$SD")
D_PGREP=$(spawn pgrep bash "$DECOY" -fa "heartbeat-daemon.sh $SD")
D_WORDS=$(spawn bash bash "$DECOY" heartbeat-daemon.sh "$SD")
D_ARITY=$(spawn bash bash "$TEST_TMPDIR/fake/heartbeat-daemon.sh" "$SD" extra)
D_SUBDIR=$(spawn bash bash "$TEST_TMPDIR/fake/heartbeat-daemon.sh" "$SD/inbox")
sh -c "sleep 30; : # heartbeat-daemon.sh $SD" </dev/null >/dev/null 2>&1 &
D_SHC=$!
disown "$D_SHC" 2>/dev/null || true
D_W_GREP=$(spawn grep bash "$DECOY" inbox-watcher.sh "$SID" "$PROJ")
D_W_ARITY=$(spawn bash bash "$TEST_TMPDIR/fake/inbox-watcher.sh" "$SID" "$PROJ" extra)
D_L_GREP=$(spawn grep bash "$DECOY" inotifywait "$SD/inbox")
D_L_PREFIX=$(spawn inotifywait bash "$DECOY" -e create "$SD/inbox-other")
DECOYS=("$D_GREP" "$D_PGREP" "$D_WORDS" "$D_ARITY" "$D_SUBDIR" "$D_SHC" "$D_W_GREP" "$D_W_ARITY" "$D_L_GREP" "$D_L_PREFIX")
# A listener-child stand-in with the real shape: argv0 inotifywait, inbox whole.
L_REAL=$(spawn inotifywait bash "$DECOY" -t 600 -e create "$SD/inbox")
DECOYS+=("$L_REAL")
sleep 0.3

yn() { if "$@"; then echo yes; else echo no; fi; }
# alive <pid> — running and not a zombie (decoys are our children; a killed one
# stays a zombie until reaped, and kill -0 succeeds on a zombie).
alive() {
  kill -0 "$1" 2>/dev/null || return 1
  [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ]
}
# gone <pid> — wait up to 5s for <pid> to exit (inbox-watcher sleeps 2s after
# its wait is interrupted before it checks RUNNING).
gone() {
  local _
  for _ in $(seq 1 50); do alive "$1" || return 0; sleep 0.1; done
  return 1
}

echo ""
echo "Test 1: real producers match"
assert_eq "heartbeat-daemon matches its session dir" yes "$(yn is_producer_alive "$HB" 'heartbeat-daemon\.sh' "$SD")"
assert_eq "heartbeat-daemon matches with no anchor" yes "$(yn is_producer_alive "$HB")"
assert_eq "inbox-watcher matches sid+project" yes "$(yn is_producer_alive "$W" 'inbox-watcher\.sh' "$SID" "$PROJ")"
assert_eq "listener child matches its inbox" yes "$(yn is_producer_alive "$L_REAL" '(inotifywait|fswatch)' "$SD/inbox")"
assert_eq "producer_pids lists exactly the real daemon" "$HB" "$(producer_pids 'heartbeat-daemon\.sh' "$SD")"
assert_eq "producer_pids lists exactly the real watcher" "$W" "$(producer_pids 'inbox-watcher\.sh' "$SID" "$PROJ")"

echo ""
echo "Test 2: decoys do not match"
for NAME in D_GREP D_PGREP D_WORDS D_ARITY D_SUBDIR D_SHC; do
  P="${!NAME}"
  assert_eq "$NAME rejected (anchored)" no "$(yn is_producer_alive "$P" 'heartbeat-daemon\.sh' "$SD")"
done
# Without an anchor only the program is checked: a real heartbeat-daemon.sh
# script (D_ARITY, D_SUBDIR) passes, things that merely name it do not.
for NAME in D_GREP D_PGREP D_WORDS D_SHC; do
  P="${!NAME}"
  assert_eq "$NAME rejected (no anchor)" no "$(yn is_producer_alive "$P")"
done
assert_eq "wrong session dir rejected" no "$(yn is_producer_alive "$HB" 'heartbeat-daemon\.sh' "$SD/inbox")"
assert_eq "D_W_GREP rejected" no "$(yn is_producer_alive "$D_W_GREP" 'inbox-watcher\.sh' "$SID" "$PROJ")"
assert_eq "D_W_ARITY rejected" no "$(yn is_producer_alive "$D_W_ARITY" 'inbox-watcher\.sh' "$SID" "$PROJ")"
assert_eq "watcher with swapped args rejected" no "$(yn is_producer_alive "$W" 'inbox-watcher\.sh' "$PROJ" "$SID")"
assert_eq "D_L_GREP rejected" no "$(yn is_producer_alive "$D_L_GREP" '(inotifywait|fswatch)' "$SD/inbox")"
assert_eq "D_L_PREFIX rejected" no "$(yn is_producer_alive "$D_L_PREFIX" '(inotifywait|fswatch)' "$SD/inbox")"

echo ""
echo "Test 3: close-session kills the real producers and spares every decoy"
echo "$D_L_GREP" > "$SD/bridge-listen-child.pid"
BRIDGE_SESSION_ID="$SID" PROJECT_DIR="$PDIR" bash "$S/close-session.sh"
sleep 0.3
assert_eq "real heartbeat-daemon killed" yes "$(yn gone "$HB")"
assert_eq "real inbox-watcher killed" yes "$(yn gone "$W")"
for NAME in D_GREP D_PGREP D_WORDS D_ARITY D_SUBDIR D_SHC D_W_GREP D_W_ARITY D_L_GREP D_L_PREFIX; do
  P="${!NAME}"
  assert_eq "$NAME survives close-session" yes "$(yn alive "$P")"
done

echo ""
echo "Test 4: close-session still kills a real listener child"
echo "$L_REAL" > "$SD/bridge-listen-child.pid"
BRIDGE_SESSION_ID="$SID" PROJECT_DIR="$PDIR" bash "$S/close-session.sh"
sleep 0.2
assert_eq "listener child killed" yes "$(yn gone "$L_REAL")"

print_results
