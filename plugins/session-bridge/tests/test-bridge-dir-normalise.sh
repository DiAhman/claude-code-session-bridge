#!/usr/bin/env bash
# tests/test-bridge-dir-normalise.sh — BRIDGE_DIR is defaulted and stripped of
# trailing slashes in one place (scripts/lib/bridge-dir.sh), so `BRIDGE_DIR=<dir>/`
# builds the same session-dir anchors as `<dir>`: a hook heal under the slashed
# spelling finds the running heartbeat-daemon instead of spawning a duplicate.
# The default (~/.claude/session-bridge) stays byte-identical.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
S="$PLUGIN_DIR/scripts"

TEST_TMPDIR=$(mktemp -d)
PROJ="norm$$x$RANDOM"

kill_ours() {
  [ -n "$TEST_TMPDIR" ] && [ -d "$TEST_TMPDIR" ] || return 0
  case "$TEST_TMPDIR" in /*/*) ;; *) return 0 ;; esac
  local P
  for P in $(pgrep -f -- "heartbeat-daemon\.sh $TEST_TMPDIR/" 2>/dev/null || true) \
           $(pgrep -f -- "inbox-watcher\.sh [a-z0-9]{6} $PROJ\$" 2>/dev/null || true); do
    kill -9 "$P" 2>/dev/null || true
  done
}
cleanup() { kill_ours; rm -rf "$TEST_TMPDIR"; }
trap cleanup EXIT

echo "=== test-bridge-dir-normalise.sh ==="

LIB="$S/lib/bridge-dir.sh"
norm() { env BRIDGE_DIR="$1" bash -c 'source "$1" 2>/dev/null || exit 9; printf "%s" "$BRIDGE_DIR"' _ "$LIB"; }

echo ""
echo "Test 1: lib/bridge-dir.sh strips trailing slashes, keeps the default"
assert_eq "one trailing slash" "$TEST_TMPDIR/b" "$(norm "$TEST_TMPDIR/b/")"
assert_eq "several trailing slashes" "$TEST_TMPDIR/b" "$(norm "$TEST_TMPDIR/b///")"
assert_eq "no trailing slash unchanged" "$TEST_TMPDIR/b" "$(norm "$TEST_TMPDIR/b")"
assert_eq "root stays root" "/" "$(norm "/")"
assert_eq "unset → default, byte-identical" "$HOME/.claude/session-bridge" \
  "$(env -u BRIDGE_DIR bash -c 'source "$1" 2>/dev/null || exit 9; printf "%s" "$BRIDGE_DIR"' _ "$LIB")"
assert_eq "empty → default, byte-identical" "$HOME/.claude/session-bridge" "$(norm "")"

echo ""
echo "Test 2: every script that defaults BRIDGE_DIR goes through the lib"
RAW=$(grep -ln 'BRIDGE_DIR:-\$HOME\|BRIDGE_DIR:=\$HOME' "$S"/*.sh "$S"/lib/*.sh 2>/dev/null \
  | grep -v '/lib/bridge-dir\.sh$' || true)
assert_eq "no script defaults BRIDGE_DIR on its own" "" "$RAW"

echo ""
echo "Test 3: BRIDGE_DIR=<dir>/ resolves the same anchors; a heal adds no daemon"
BD="$TEST_TMPDIR/bridge"
PDIR="$TEST_TMPDIR/proj"
mkdir -p "$PDIR"
BRIDGE_DIR="$BD" bash "$S/project-create.sh" "$PROJ" > /dev/null
SID=$(BRIDGE_DIR="$BD" PROJECT_DIR="$PDIR" bash "$S/project-join.sh" "$PROJ" --role specialist)
SD="$BD/projects/$PROJ/sessions/$SID"
for _ in $(seq 1 40); do [ -s "$SD/heartbeat-daemon.pid" ] && break; sleep 0.05; done

RESOLVED=$(BRIDGE_DIR="$BD/" bash -c 'source "$1/lib/path-resolve.sh"; resolve_session_dir "$2"' _ "$S" "$SID")
assert_eq "resolve_session_dir with <dir>/ gives the unslashed path" "$SD" "$RESOLVED"

count_hb() { { pgrep -f -- "heartbeat-daemon\.sh $BD/+projects/$PROJ/sessions/$SID\$" 2>/dev/null || true; } | wc -l | tr -d ' '; }
assert_eq "one heartbeat-daemon after join" "1" "$(count_hb)"
for H in claude-code codex; do
  BRIDGE_HOST="$H" BRIDGE_DIR="$BD/" BRIDGE_SESSION_ID="$SID" PROJECT_DIR="$PDIR" \
    bash "$S/check-inbox.sh" > /dev/null 2>&1 || true
  assert_eq "$H heal with <dir>/: still one heartbeat-daemon" "1" "$(count_hb)"
done
BRIDGE_DIR="$BD//" BRIDGE_SESSION_ID="$SID" bash "$S/send-message.sh" "$SID" ping "self" > /dev/null 2>&1 || true
assert_eq "send-message with <dir>//: still one heartbeat-daemon" "1" "$(count_hb)"

echo ""
echo "Test 4: a daemon healed under <dir>/ is the one close-session (under <dir>) kills"
for P in $(pgrep -f -- "heartbeat-daemon\.sh $BD/+projects/$PROJ/sessions/$SID\$" 2>/dev/null || true); do
  kill -9 "$P" 2>/dev/null || true
done
for _ in $(seq 1 20); do [ "$(count_hb)" = 0 ] && break; sleep 0.05; done
BRIDGE_HOST=claude-code BRIDGE_DIR="$BD/" BRIDGE_SESSION_ID="$SID" PROJECT_DIR="$PDIR" \
  bash "$S/check-inbox.sh" > /dev/null 2>&1 || true
assert_eq "heal relaunched one heartbeat-daemon" "1" "$(count_hb)"
NEW_ARGV2=$(P=$(cat "$SD/heartbeat-daemon.pid" 2>/dev/null || echo 0); tr '\0' '\n' < "/proc/$P/cmdline" 2>/dev/null | sed -n 3p || true)
assert_eq "relaunched daemon's session-dir argument is unslashed" "$SD" "$NEW_ARGV2"
BRIDGE_DIR="$BD" BRIDGE_SESSION_ID="$SID" PROJECT_DIR="$PDIR" bash "$S/close-session.sh"
for _ in $(seq 1 40); do [ "$(count_hb)" = 0 ] && break; sleep 0.05; done
assert_eq "close-session left no heartbeat-daemon" "0" "$(count_hb)"

print_results
