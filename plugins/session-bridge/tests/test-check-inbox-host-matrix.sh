#!/usr/bin/env bash
# tests/test-check-inbox-host-matrix.sh — check-inbox.sh hook output per
# BRIDGE_HOST. Codex and Devin only show the model `reason` on Stop, so the
# message bodies must be there; claude-code (and unset) keep the baseline shape.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SEND_MSG="$PLUGIN_DIR/scripts/send-message.sh"
CHECK_INBOX="$PLUGIN_DIR/scripts/check-inbox.sh"
CREATE_PROJ="$PLUGIN_DIR/scripts/project-create.sh"
JOIN="$PLUGIN_DIR/scripts/project-join.sh"

# Stops inbox watchers and heartbeat daemons under <dir>. A live daemon writes
# every HEARTBEAT_INTERVAL, which breaks the "nothing written" snapshots and can
# make the final rm -rf fail. SIGKILL so the daemon's EXIT trap does not run.
# Matched by command line: the daemon may not have written its pid file yet.
# An empty <dir> kills nothing: the pattern would match every live daemon.
kill_watchers() {
  local dir="$1"
  [ -n "$dir" ] || return 0
  pkill -KILL -f -- "heartbeat-daemon\.sh $dir/" 2>/dev/null || true
  for pidfile in "$dir"/projects/*/sessions/*/watcher.pid "$dir"/*/bridge/projects/*/sessions/*/watcher.pid; do
    [ -f "$pidfile" ] || continue
    kill_pidfile_if_ours "$pidfile" "$dir"
    rm -f "$pidfile"
  done
  return 0
}

TEST_TMPDIR=$(mktemp -d)
trap 'kill_watchers "$TEST_TMPDIR" 2>/dev/null; rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-check-inbox-host-matrix.sh ==="

# Shared fixture: one project, two sessions (A sends, B receives).
setup_fixture() {
  local proj="$1"
  local d="$TEST_TMPDIR/$proj"
  local bridge="$d/bridge"
  local proj_a="$d/proj-a"
  local proj_b="$d/proj-b"
  mkdir -p "$proj_a" "$proj_b"
  BRIDGE_DIR="$bridge" bash "$CREATE_PROJ" "$proj" > /dev/null
  local sid_a sid_b
  sid_a=$(BRIDGE_DIR="$bridge" PROJECT_DIR="$proj_a" bash "$JOIN" "$proj" --name sender)
  sid_b=$(BRIDGE_DIR="$bridge" PROJECT_DIR="$proj_b" bash "$JOIN" "$proj" --name receiver)
  kill_watchers "$bridge"
  echo "$bridge|$proj_a|$proj_b|$sid_a|$sid_b"
}

BODY='Hello host matrix "q" café'

# --- codex Stop: the body must be in reason ---
echo ""
echo "Test: codex_stop_delivers_body_in_reason"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture codex-stop)"
MSG_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY")
OUTPUT=$(BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --stop-hook)
INBOX_DIR="$BRIDGE/projects/codex-stop/sessions/$SID_B/inbox"
assert_eq "codex stop: decision is block" "block" "$(echo "$OUTPUT" | jq -r '.decision')"
assert_contains "codex stop: reason carries the body" "$BODY" "$(echo "$OUTPUT" | jq -r '.reason')"
assert_eq "codex stop: no hookSpecificOutput" "false" "$(echo "$OUTPUT" | jq 'has("hookSpecificOutput")')"
assert_file_exists "codex stop: message archived to .delivered/" "$INBOX_DIR/.delivered/$MSG_ID.json"

# --- devin Stop: same shape as codex, body only in reason ---
echo ""
echo "Test: devin_stop_delivers_body_in_reason"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture devin-stop)"
MSG_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY")
OUTPUT=$(BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --stop-hook)
INBOX_DIR="$BRIDGE/projects/devin-stop/sessions/$SID_B/inbox"
assert_eq "devin stop: decision is block" "block" "$(echo "$OUTPUT" | jq -r '.decision')"
assert_contains "devin stop: reason carries the body" "$BODY" "$(echo "$OUTPUT" | jq -r '.reason')"
assert_eq "devin stop: no hookSpecificOutput" "false" "$(echo "$OUTPUT" | jq 'has("hookSpecificOutput")')"
assert_file_exists "devin stop: message archived to .delivered/" "$INBOX_DIR/.delivered/$MSG_ID.json"

# --- devin --drain: SessionStart additionalContext ---
echo ""
echo "Test: devin_drain_emits_session_start_context"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture devin-drain)"
MSG_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY")
OUTPUT=$(BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" PROJECT_DIR="$PROJ_B" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --drain)
INBOX_DIR="$BRIDGE/projects/devin-drain/sessions/$SID_B/inbox"
assert_eq "devin drain: hookEventName is SessionStart" "SessionStart" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.hookEventName')"
assert_contains "devin drain: body in additionalContext" "$BODY" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.additionalContext')"
assert_file_exists "devin drain: message archived to .delivered/" "$INBOX_DIR/.delivered/$MSG_ID.json"

# --- claude-code and unset Stop: unchanged baseline, identical to each other ---
echo ""
echo "Test: claude_code_and_unset_stop_output_identical_baseline"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture claude-stop)"
MSG_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY")
INBOX_DIR="$BRIDGE/projects/claude-stop/sessions/$SID_B/inbox"
cp "$INBOX_DIR/$MSG_ID.json" "$TEST_TMPDIR/claude-stop.msg"
OUT_CLAUDE=$(BRIDGE_HOST=claude-code BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --stop-hook)
# Re-queue the very same message so both runs see identical input.
cp "$TEST_TMPDIR/claude-stop.msg" "$INBOX_DIR/$MSG_ID.json"
OUT_UNSET=$(env -u BRIDGE_HOST BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --stop-hook)
assert_eq "claude-code and unset stop output are byte-identical" "$OUT_CLAUDE" "$OUT_UNSET"
assert_eq "claude-code stop: reason is the count line" "1 bridge message(s) pending" "$(echo "$OUT_CLAUDE" | jq -r '.reason')"
assert_contains "claude-code stop: body in additionalContext" "$BODY" "$(echo "$OUT_CLAUDE" | jq -r '.hookSpecificOutput.additionalContext')"

# --- codex default and --rate-limited: additionalContext, per-event name ---
echo ""
echo "Test: codex_default_and_rate_limited_use_additionalContext"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture codex-context)"
BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY" > /dev/null
OUTPUT=$(BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE" PROJECT_DIR="$PROJ_B" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX")
assert_eq "codex default: hookEventName is UserPromptSubmit" "UserPromptSubmit" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.hookEventName')"
assert_contains "codex default: body in additionalContext" "$BODY" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.additionalContext')"

BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY" > /dev/null
rm -f "$BRIDGE/.last_inbox_check_${SID_B}"
OUTPUT=$(BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE" PROJECT_DIR="$PROJ_B" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --rate-limited)
assert_eq "codex rate-limited: hookEventName is PostToolUse" "PostToolUse" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.hookEventName')"
assert_contains "codex rate-limited: body in additionalContext" "$BODY" "$(echo "$OUTPUT" | jq -r '.hookSpecificOutput.additionalContext')"

# --- codex Stop at the safety cap: allow stop, leave the message alone ---
echo ""
echo "Test: codex_stop_cap_leaves_message_pending"
IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture codex-cap)"
echo "10" > "$BRIDGE/.stop_counter_${SID_B}"
MSG_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY")
set +e
OUTPUT=$(BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" --stop-hook)
RC=$?
set -e
INBOX_DIR="$BRIDGE/projects/codex-cap/sessions/$SID_B/inbox"
assert_eq "codex stop cap: empty stdout" "" "$OUTPUT"
assert_eq "codex stop cap: exit 0" "0" "$RC"
assert_json_field "codex stop cap: message still pending in inbox/" "$INBOX_DIR/$MSG_ID.json" ".status" "pending"
assert_eq "codex stop cap: not delivered" "false" "$([ -f "$INBOX_DIR/.delivered/$MSG_ID.json" ] && echo true || echo false)"

# --- "Bridge scripts:" line: codex/devin only, on --drain and summaries ---
# The model's shell there has no CLAUDE_PLUGIN_ROOT, so the path is injected.

# context_of <output> — the model-facing text, from hook JSON or bare stdout.
context_of() {
  jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$1" 2>/dev/null || printf '%s\n' "$1"
}

# standby_line <scripts-dir> — the codex-only standby instruction, verbatim.
standby_line() {
  printf 'Standby (codex): run bash "%s/bridge-listen.sh" <session-id> 280 in the FOREGROUND. If the shell tool returns a running session or process id instead of an exit code, the listener is still running: do not end your turn; immediately wait on that same session with a long yield (e.g. write_stdin with empty input and yield_time_ms 300000, or wait on a yielded exec cell) and repeat until it exits. Never end the turn while the listener runs. When it exits, handle the message (or the timeout), then run it again. If it prints BRIDGE_STATUS=already_running, an earlier listener is still running (Esc does not stop it): wait on the earlier listener'\''s session id if you still have it, otherwise tell the operator; do not end your turn silently.' "$1"
}

# The standby line's contract (v0.4.1): Codex returns a session id when a
# command outlives exec_command's yield (250-30000 ms), and an empty write_stdin
# poll waits at most 300000 ms. The model must keep waiting, not end its turn,
# and one 300 s wait must outlast the listener timeout even after a 250 ms
# first yield.
SB=$(standby_line /x)
assert_contains "standby: names write_stdin" "write_stdin" "$SB"
assert_contains "standby: names yield_time_ms" "yield_time_ms" "$SB"
assert_contains "standby: never end the turn" "Never end the turn while the listener runs" "$SB"
assert_contains "standby: running session id case" "returns a running session or process id" "$SB"
assert_contains "standby: already_running is not a silent end" "If it prints BRIDGE_STATUS=already_running, an earlier listener is still running" "$SB"
assert_contains "standby: already_running → tell the operator" "otherwise tell the operator; do not end your turn silently" "$SB"
SB_TIMEOUT=$(sed -n 's|.*bridge-listen.sh" <session-id> \([0-9]*\) .*|\1|p' <<<"$SB")
assert_eq "standby: one 300 s wait covers the timeout" "yes" \
  "$([ -n "$SB_TIMEOUT" ] && [ $((SB_TIMEOUT * 1000)) -lt 300000 ] && echo yes || echo no)"

# check_scripts_line <label> <host|-> <text>
check_scripts_line() {
  local label="$1" host="$2" text="$3" line dir
  assert_contains "$label: has a bridge block" "=== END BRIDGE ===" "$text"
  line=$(grep -B1 -x '=== END BRIDGE ===' <<<"$text" | head -1 || true)
  if [ "$host" = codex ]; then
    # codex: the foreground-standby line follows the Bridge scripts line
    assert_eq "$label: Standby (codex) line precedes END BRIDGE" "$(standby_line "$PLUGIN_DIR/scripts")" "$line"
    line=$(grep -B2 -x '=== END BRIDGE ===' <<<"$text" | head -1 || true)
  else
    assert_eq "$label: no Standby line" "0" "$(grep -c '^Standby (' <<<"$text" || true)"
  fi
  case "$host" in
    codex|devin)
      dir=$(sed -n 's/^Bridge scripts: "\(.*\)"$/\1/p' <<<"$line")
      assert_eq "$label: Bridge scripts line precedes END BRIDGE" "$PLUGIN_DIR/scripts" "$dir"
      assert_dir_exists "$label: injected dir exists" "$dir"
      ;;
    *)
      assert_eq "$label: no Bridge scripts line" "0" "$(grep -c 'Bridge scripts:' <<<"$text" || true)"
      ;;
  esac
}

for H in - claude-code codex devin; do
  HN="$H"; [ "$H" = "-" ] && HN=unset
  echo ""
  echo "Test: ${HN}_bridge_scripts_line"
  IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture "line-$HN")"
  HOSTENV=(env -u BRIDGE_HOST)
  [ "$H" != "-" ] && HOSTENV=(env BRIDGE_HOST="$H")
  run_inbox() {
    "${HOSTENV[@]}" BRIDGE_DIR="$BRIDGE" PROJECT_DIR="$PROJ_B" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX" "$@"
  }
  BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" query "$BODY" > /dev/null
  check_scripts_line "$HN drain" "$H" "$(context_of "$(run_inbox --drain)")"
  check_scripts_line "$HN summary-only" "$H" "$(context_of "$(run_inbox --summary-only)")"
  run_inbox --mark-post-compact
  check_scripts_line "$HN post-compact" "$H" "$(context_of "$(run_inbox)")"
done

# --- --drain with nothing to deliver still hands codex/devin the script path ---
# snapshot <dir...> — every path with its size and mtime, to detect any write.
snapshot() { find "$@" -printf '%p %s %T@\n' 2>/dev/null | sort; }
# snapshot_msgs <sid> <dirs...> — snapshot minus what check-inbox's producer
# self-heal writes for a registered session: the daemons' own files, and the
# session dir's mtime that changes when they appear.
snapshot_msgs() {
  local SID="$1"; shift
  snapshot "$@" | grep -vE "/sessions/$SID( |/(heartbeat|heartbeat-daemon\.[a-z]+|watcher\.(pid|lock)|bridge-listen\.log) )" || true
}

for H in codex devin - claude-code; do
  HN="$H"; [ "$H" = "-" ] && HN=unset
  HOSTENV=(env -u BRIDGE_HOST -u BRIDGE_SESSION_ID -u PROJECT_DIR)
  [ "$H" != "-" ] && HOSTENV+=("BRIDGE_HOST=$H")
  for STATE in unregistered registered-empty stale-session; do
    echo ""
    echo "Test: ${HN}_drain_${STATE}"
    IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture "empty-$HN-$STATE")"
    CWD="$TEST_TMPDIR/empty-$HN-$STATE/cwd"
    mkdir -p "$CWD"
    IDENV=()
    case "$STATE" in
      registered-empty) IDENV=("BRIDGE_SESSION_ID=$SID_B") ;;
      stale-session) IDENV=("BRIDGE_SESSION_ID=gone00") ;;
    esac
    if [ "$STATE" = registered-empty ]; then
      BEFORE=$(snapshot_msgs "$SID_B" "$BRIDGE" "$CWD")
    else
      BEFORE=$(snapshot "$BRIDGE" "$CWD")
    fi
    RC=0
    OUT=$(cd "$CWD" && "${HOSTENV[@]}" ${IDENV[@]+"${IDENV[@]}"} BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --drain) || RC=$?
    assert_eq "$HN $STATE: exit 0" "0" "$RC"
    if [ "$STATE" = registered-empty ]; then
      # Self-heal relaunches the producers; nothing else may change.
      assert_eq "$HN $STATE: nothing written but producer files" "$BEFORE" "$(snapshot_msgs "$SID_B" "$BRIDGE" "$CWD")"
      kill_watchers "$BRIDGE"
    else
      assert_eq "$HN $STATE: nothing written" "$BEFORE" "$(snapshot "$BRIDGE" "$CWD")"
    fi
    EXPECT_CTX="Bridge scripts: \"$PLUGIN_DIR/scripts\""
    [ "$H" = codex ] && EXPECT_CTX="${EXPECT_CTX}"$'\n'"$(standby_line "$PLUGIN_DIR/scripts")"
    case "$H" in
      codex|devin)
        assert_eq "$HN $STATE: valid JSON" "yes" "$(jq -e . <<<"$OUT" >/dev/null 2>&1 && echo yes || echo no)"
        assert_eq "$HN $STATE: hookEventName" "SessionStart" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
        assert_eq "$HN $STATE: context is exactly the line(s)" "$EXPECT_CTX" \
          "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
        assert_dir_exists "$HN $STATE: injected dir exists" \
          "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" | sed -n 's/^Bridge scripts: "\(.*\)"$/\1/p')"
        ;;
      *)
        assert_eq "$HN $STATE: bare continue" '{"continue": true}' "$OUT"
        ;;
    esac
  done
done

# --- A ping has no conversation: its To-respond line must not end in a bare
# --conversation, and the command it shows must parse and run. ---
for H in - claude-code codex devin; do
  HN="$H"; [ "$H" = "-" ] && HN=unset
  echo ""
  echo "Test: ${HN}_ping_to_respond_line_complete"
  IFS='|' read -r BRIDGE PROJ_A PROJ_B SID_A SID_B <<< "$(setup_fixture "ping-$HN")"
  HOSTENV=(env -u BRIDGE_HOST)
  [ "$H" != "-" ] && HOSTENV=(env BRIDGE_HOST="$H")
  PING_ID=$(BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_A" bash "$SEND_MSG" "$SID_B" ping "are you there")
  OUT=$("${HOSTENV[@]}" BRIDGE_DIR="$BRIDGE" PROJECT_DIR="$PROJ_B" BRIDGE_SESSION_ID="$SID_B" bash "$CHECK_INBOX")
  LINE=$(context_of "$OUT" | grep '^To respond: ' || true)
  CMD="${LINE#To respond: }"
  assert_contains "$HN ping: To respond line present" "--reply-to $PING_ID" "$LINE"
  assert_eq "$HN ping: no --conversation" "0" "$(grep -c -- '--conversation' <<<"$LINE" || true)"
  assert_eq "$HN ping: line does not end in a flag" "no" "$([[ "$CMD" =~ (^|[[:space:]])--[a-z-]+[[:space:]]*$ ]] && echo yes || echo no)"
  assert_eq "$HN ping: command parses" "0" "$(bash -n -c "$CMD" 2>/dev/null && echo 0 || echo 1)"
  # Run it, with a conversation open between the two so a response is allowed
  # (send-message.sh attaches to it; without one a project-scoped response is
  # refused by the conversation protocol, not by argument parsing).
  BRIDGE_DIR="$BRIDGE" BRIDGE_SESSION_ID="$SID_B" bash "$SEND_MSG" "$SID_A" query "open a thread" > /dev/null
  RC=0
  RUN_ERR=$(BRIDGE_DIR="$BRIDGE" bash -c "$CMD" 2>&1 >/dev/null) || RC=$?
  assert_eq "$HN ping: shown command exits 0" "0" "$RC"
  [ "$RC" = 0 ] || echo "    stderr: $RUN_ERR"
  REPLY=$(ls "$BRIDGE/projects/ping-$HN/sessions/$SID_A/inbox/"*.json 2>/dev/null | xargs -r grep -l '"type": *"response"' | head -1 || true)
  assert_eq "$HN ping: reply landed, inReplyTo the ping" "$PING_ID" "$(jq -r '.inReplyTo // ""' "${REPLY:-/dev/null}" 2>/dev/null || true)"
done

echo ""
echo "Test: codex_legacy_summary_has_bridge_scripts_line"
LEGACY="$TEST_TMPDIR/legacy"
mkdir -p "$LEGACY/bridge/sessions/leg001/inbox" "$LEGACY/cwd"
echo '{"sessionId": "leg001", "projectName": "legacy"}' > "$LEGACY/bridge/sessions/leg001/manifest.json"
OUT=$(cd "$LEGACY/cwd" && BRIDGE_HOST=codex BRIDGE_DIR="$LEGACY/bridge" BRIDGE_SESSION_ID=leg001 bash "$CHECK_INBOX" --summary-only)
assert_eq "legacy: took the legacy branch (no Project: line)" "0" "$(grep -c '^Project:' <<<"$OUT" || true)"
check_scripts_line "codex legacy summary" codex "$OUT"

print_results
