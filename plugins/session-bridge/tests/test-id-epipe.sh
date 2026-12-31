#!/usr/bin/env bash
# tests/test-id-epipe.sh — ID generators must stay quiet when SIGPIPE is
# ignored (Codex runs model commands that way; `tr … </dev/urandom | head`
# then prints "tr: write error: Broken pipe" on every send).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
S="$PLUGIN_DIR/scripts"

TEST_TMPDIR=$(mktemp -d)
cleanup() {
  for PIDF in "$TEST_TMPDIR"/bridge/projects/*/sessions/*/{watcher,heartbeat-daemon}.pid; do
    [ -f "$PIDF" ] && kill "$(cat "$PIDF")" 2>/dev/null || true
  done
  rm -rf "$TEST_TMPDIR"
}
trap cleanup EXIT

echo "=== test-id-epipe.sh ==="

echo ""
echo "Test 1: no script pipes tr from /dev/urandom into an early-exiting reader"
HITS=$(grep -rnE 'tr -dc[^|]*<[[:space:]]*/dev/urandom[[:space:]]*\|' "$S" || true)
assert_eq "no tr </dev/urandom | head pattern" "" "$HITS"

export BRIDGE_DIR="$TEST_TMPDIR/bridge"
A="$TEST_TMPDIR/a"; B="$TEST_TMPDIR/b"; L="$TEST_TMPDIR/legacy"
mkdir -p "$A" "$B" "$L"
bash "$S/project-create.sh" ep > /dev/null

# quiet <label> <regex> <cmd...> — run with SIGPIPE ignored; stdout (kept in
# $OUT) must match <regex>, stderr must be empty.
quiet() {
  local label="$1" re="$2"; shift 2
  local ERR
  OUT=$( (trap '' PIPE; "$@") 2>"$TEST_TMPDIR/err") || true
  ERR=$(cat "$TEST_TMPDIR/err")
  assert_eq "$label: empty stderr" "" "$ERR"
  assert_eq "$label: ID format" "yes" "$([[ "$OUT" =~ $re ]] && echo yes || echo no)"
}

echo ""
echo "Test 2: IDs under ignored SIGPIPE"
quiet "project-join" '^[a-z0-9]{6}$' env PROJECT_DIR="$A" bash "$S/project-join.sh" ep --role orchestrator
SID_A="$OUT"
quiet "project-join 2" '^[a-z0-9]{6}$' env PROJECT_DIR="$B" bash "$S/project-join.sh" ep --role specialist
SID_B="$OUT"
# no --conversation: also creates a conversation (conversation-create.sh)
quiet "send-message" '^msg-[a-z0-9]{12}$' env PROJECT_DIR="$A" BRIDGE_SESSION_ID="$SID_A" bash "$S/send-message.sh" "$SID_B" query "e2e ping"
quiet "conversation-create" '^conv-[a-z0-9]{8}$' bash "$S/conversation-create.sh" ep "$SID_A" "$SID_B" "topic"
quiet "register" '^[a-z0-9]{6}$' env PROJECT_DIR="$L" bash "$S/register.sh"

print_results
