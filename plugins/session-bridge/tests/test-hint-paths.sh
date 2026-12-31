#!/usr/bin/env bash
# tests/test-hint-paths.sh — Model-facing hints carry resolved, quoted script paths
# Devin and Codex don't set CLAUDE_PLUGIN_ROOT in the model's shell, so a hint
# must be runnable exactly as printed. The plugin is copied under a path with a
# space in it to prove the quoting holds.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT
unset CLAUDE_PLUGIN_ROOT BRIDGE_HOST BRIDGE_SESSION_ID BRIDGE_STANDBY_IGNORE_PENDING

COPY_DIR="$TEST_TMPDIR/with space/session-bridge"
mkdir -p "$COPY_DIR"
cp -r "$PLUGIN_DIR/scripts" "$COPY_DIR/scripts"

REGISTER="$COPY_DIR/scripts/register.sh"
SEND_MSG="$COPY_DIR/scripts/send-message.sh"
CHECK_INBOX="$COPY_DIR/scripts/check-inbox.sh"
LISTEN="$COPY_DIR/scripts/bridge-listen.sh"

SEND_HINT="bash \"$COPY_DIR/scripts/send-message.sh\""
CHECK_HINT="bash \"$COPY_DIR/scripts/check-inbox.sh\""

export BRIDGE_DIR="$TEST_TMPDIR/bridge"
export PROJECT_DIR="$TEST_TMPDIR/no-project"
mkdir -p "$TEST_TMPDIR/project-a" "$TEST_TMPDIR/project-b"

assert_hint() {
  local desc="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    echo "  PASS: $desc"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (looking for '$needle')"; FAIL=$((FAIL + 1))
  fi
  if printf '%s' "$haystack" | grep -qF "CLAUDE_PLUGIN_ROOT"; then
    echo "  FAIL: $desc — literal CLAUDE_PLUGIN_ROOT present"; FAIL=$((FAIL + 1))
  else
    echo "  PASS: $desc — no literal CLAUDE_PLUGIN_ROOT"; PASS=$((PASS + 1))
  fi
}

# The command printed after "To respond: ". Message text joins its lines with a
# literal backslash-n, so the command ends at the first one.
respond_command() {
  local TEXT="${1#*To respond: }"
  printf '%s' "${TEXT%%\\n*}"
}

# Run a printed command verbatim and check that the response reaches the inbox.
assert_runnable() {
  local desc="$1" cmd="$2" inbox="$3" rc=0 id
  id=$( (set +eu; eval "$cmd") 2>/dev/null ) || rc=$?
  assert_eq "$desc: exit 0" "0" "$rc"
  assert_json_field "$desc: response lands in sender inbox" "$inbox/$id.json" '.type' "response"
}

A_ID=$(PROJECT_DIR="$TEST_TMPDIR/project-a" bash "$REGISTER")
B_ID=$(PROJECT_DIR="$TEST_TMPDIR/project-b" bash "$REGISTER")
A_INBOX="$BRIDGE_DIR/sessions/$A_ID/inbox"

send_query() {
  BRIDGE_SESSION_ID="$A_ID" bash "$SEND_MSG" "$B_ID" query "What APIs do you expose?" >/dev/null
}

echo "=== test-hint-paths.sh ==="

echo ""
echo "Test 1: Default mode hint"
send_query
CTX=$(BRIDGE_SESSION_ID="$B_ID" bash "$CHECK_INBOX" | jq -r '.hookSpecificOutput.additionalContext')
assert_hint "default mode" "$SEND_HINT" "$CTX"
assert_runnable "default mode hint" "$(respond_command "$CTX")" "$A_INBOX"

echo ""
echo "Test 2: --drain hint"
send_query
CTX=$(BRIDGE_SESSION_ID="$B_ID" bash "$CHECK_INBOX" --drain | jq -r '.hookSpecificOutput.additionalContext')
assert_hint "drain mode" "$SEND_HINT" "$CTX"
assert_runnable "drain mode hint" "$(respond_command "$CTX")" "$A_INBOX"

echo ""
echo "Test 3: --summary-only hint (legacy)"
OUT=$(BRIDGE_SESSION_ID="$B_ID" bash "$CHECK_INBOX" --summary-only)
assert_hint "legacy summary" "$SEND_HINT <peer-id>" "$OUT"

echo ""
echo "Test 4: bridge-listen pending-guard hint"
send_query
ERR=$(bash "$LISTEN" "$B_ID" 1 2>&1 >/dev/null) || true
assert_hint "pending guard" "$CHECK_HINT" "$ERR"

echo ""
echo "Test 5: Project-scoped hints"
setup_project_session "$BRIDGE_DIR" proj aaaaaa >/dev/null
setup_project_session "$BRIDGE_DIR" proj bbbbbb >/dev/null
BRIDGE_SESSION_ID=aaaaaa bash "$SEND_MSG" bbbbbb query "Which schema?" >/dev/null
CTX=$(BRIDGE_SESSION_ID=bbbbbb bash "$CHECK_INBOX" | jq -r '.hookSpecificOutput.additionalContext')
assert_hint "project message" "$SEND_HINT" "$CTX"
assert_runnable "project message hint" "$(respond_command "$CTX")" \
  "$BRIDGE_DIR/projects/proj/sessions/aaaaaa/inbox"
OUT=$(BRIDGE_SESSION_ID=bbbbbb bash "$CHECK_INBOX" --summary-only)
assert_hint "project summary" "$SEND_HINT <peer-id>" "$OUT"

print_results
