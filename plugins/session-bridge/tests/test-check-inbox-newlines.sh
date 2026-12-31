#!/usr/bin/env bash
# tests/test-check-inbox-newlines.sh — Injected bridge text uses real line
# breaks, so a copied "To respond:" command ends where its line ends. Sender
# content is data: a typed backslash-n must arrive exactly as typed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTER="$PLUGIN_DIR/scripts/register.sh"
SEND_MSG="$PLUGIN_DIR/scripts/send-message.sh"
CHECK_INBOX="$PLUGIN_DIR/scripts/check-inbox.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT
unset BRIDGE_HOST BRIDGE_SESSION_ID

export BRIDGE_DIR="$TEST_TMPDIR/bridge"
export PROJECT_DIR="$TEST_TMPDIR/no-project"

BODY='a\nb'  # literal backslash-n, as typed by a sender

assert_line() {
  local desc="$1" line="$2" text="$3"
  if printf '%s\n' "$text" | grep -qxF -- "$line"; then
    echo "  PASS: $desc"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (no line '$line')"; FAIL=$((FAIL + 1))
  fi
}

# No backslash-n anywhere except the copies of the sender's own content.
assert_no_template_escapes() {
  local desc="$1" text="$2"
  local rest="${text//"$BODY"/}"
  assert_eq "$desc: no literal backslash-n" "0" \
    "$(printf '%s\n' "$rest" | grep -cF '\n' || true)"
}

# assert_message_text <desc> <text> <header-regex> <respond-line-tail>
assert_message_text() {
  local desc="$1" text="$2" header="$3" tail="$4" respond
  assert_no_template_escapes "$desc" "$text"
  assert_eq "$desc: header is a line of its own" "1" \
    "$(printf '%s\n' "$text" | grep -cxE -- "$header" || true)"
  assert_line "$desc: footer line" "=== END BRIDGE ===" "$text"
  assert_line "$desc: content survives unchanged" "Content: $BODY" "$text"
  respond=$(printf '%s\n' "$text" | grep '^To respond: ' || true)
  assert_eq "$desc: To respond line ends at its last argument" "$tail" "${respond: -${#tail}}"
}

PENDING='=== CLAUDE BRIDGE: 1 pending message\(s\) ==='
QUEUED='=== CLAUDE BRIDGE: 1 pre-queued message\(s\) — respond BEFORE launching /bridge standby ==='

echo "=== test-check-inbox-newlines.sh ==="

setup_project_session "$BRIDGE_DIR" proj aaaaaa >/dev/null
setup_project_session "$BRIDGE_DIR" proj bbbbbb >/dev/null

# Sends a query and leaves its id and conversation in MSG_ID / CONV_ID.
send_project_query() {
  MSG_ID=$(BRIDGE_SESSION_ID=aaaaaa bash "$SEND_MSG" bbbbbb query "$BODY")
  CONV_ID=$(jq -r '.conversationId' "$BRIDGE_DIR/projects/proj/sessions/bbbbbb/inbox/$MSG_ID.json")
  TAIL="--reply-to $MSG_ID --conversation $CONV_ID"
}

check_inbox_b() {
  BRIDGE_SESSION_ID=bbbbbb bash "$CHECK_INBOX" "$@"
}

echo ""
echo "Test 1: Default mode"
send_project_query
TEXT=$(check_inbox_b | jq -r '.hookSpecificOutput.additionalContext')
assert_message_text "default" "$TEXT" "$PENDING" "$TAIL"

echo ""
echo "Test 2: --drain"
send_project_query
TEXT=$(check_inbox_b --drain | jq -r '.hookSpecificOutput.additionalContext')
assert_message_text "drain" "$TEXT" "$QUEUED" "$TAIL"

echo ""
echo "Test 3: Stop hook, claude-code"
send_project_query
TEXT=$(BRIDGE_HOST=claude-code check_inbox_b --stop-hook | jq -r '.hookSpecificOutput.additionalContext')
assert_message_text "stop claude-code" "$TEXT" "$PENDING" "$TAIL"

echo ""
echo "Test 4: Stop hook, codex"
send_project_query
TEXT=$(BRIDGE_HOST=codex check_inbox_b --stop-hook | jq -r '.reason')
assert_message_text "stop codex" "$TEXT" "$PENDING" "$TAIL"

echo ""
echo "Test 5: --summary-only (project)"
TEXT=$(check_inbox_b --summary-only)
assert_no_template_escapes "project summary" "$TEXT"
assert_line "project summary: header" "=== CLAUDE BRIDGE STATE ===" "$TEXT"
assert_line "project summary: session line" "- proj (aaaaaa) [specialist, active]" "$TEXT"
assert_line "project summary: conversation line keeps topic" "- $CONV_ID: $BODY [waiting]" "$TEXT"
assert_line "project summary: footer" "=== END BRIDGE ===" "$TEXT"

# Legacy (no project) sessions have their own string builders.
mkdir -p "$TEST_TMPDIR/project-a" "$TEST_TMPDIR/project-b"
A_ID=$(PROJECT_DIR="$TEST_TMPDIR/project-a" bash "$REGISTER")
B_ID=$(PROJECT_DIR="$TEST_TMPDIR/project-b" bash "$REGISTER")

echo ""
echo "Test 6: Default mode (legacy)"
MSG_ID=$(BRIDGE_SESSION_ID="$A_ID" bash "$SEND_MSG" "$B_ID" query "$BODY")
TEXT=$(BRIDGE_SESSION_ID="$B_ID" bash "$CHECK_INBOX" | jq -r '.hookSpecificOutput.additionalContext')
assert_message_text "legacy default" "$TEXT" "$PENDING" "\"Your answer\" $MSG_ID"

echo ""
echo "Test 7: --summary-only (legacy)"
TEXT=$(BRIDGE_SESSION_ID="$B_ID" bash "$CHECK_INBOX" --summary-only)
assert_no_template_escapes "legacy summary" "$TEXT"
assert_line "legacy summary: header" "=== CLAUDE BRIDGE STATE ===" "$TEXT"
assert_line "legacy summary: session list heading" "Active sessions:" "$TEXT"
assert_line "legacy summary: footer" "=== END BRIDGE ===" "$TEXT"

print_results
