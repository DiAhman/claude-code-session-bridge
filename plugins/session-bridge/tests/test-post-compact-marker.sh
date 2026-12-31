#!/usr/bin/env bash
# tests/test-post-compact-marker.sh — Devin deferred post-compaction summary.
#
# Devin's PreCompact stdout and PostCompaction additionalContext never reach
# the model, and SessionStart doesn't fire after /compact. So Devin's
# PostCompaction hook runs `check-inbox.sh --mark-post-compact`, which touches
# $BRIDGE_DIR/.post_compact_pending_<sid>; the next UserPromptSubmit or
# PostToolUse run of check-inbox.sh emits the bridge summary (plus any pending
# messages) in one additionalContext and removes the marker once that emit
# succeeds. Without a marker, output stays byte-identical to the base commit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CHECK_INBOX="$PLUGIN_DIR/scripts/check-inbox.sh"
CUR_SCRIPTS="$PLUGIN_DIR/scripts"
# Base commit for the golden copies: the last commit before emit_summary.
BASE_REV="8c7ce58"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-post-compact-marker.sh ==="

REAL_JQ="$(command -v jq)"

# fixture <name> → echoes "<bridge>|<project-dir>|<sid>"; one project, two
# sessions (me + a peer) and one open conversation, all with fixed IDs.
fixture() {
  local name="$1"
  local d="$TEST_TMPDIR/$name"
  local bridge="$d/bridge"
  local proj="$d/proj"
  mkdir -p "$proj/.claude"
  setup_project_session "$bridge" "pcm" "me0001" specialist me > /dev/null
  setup_project_session "$bridge" "pcm" "peer01" orchestrator peer > /dev/null
  printf '%s' "me0001" > "$proj/.claude/bridge-session"
  local NOW
  NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  jq -n --arg now "$NOW" '{conversationId: "conv-fixed01", topic: "Fixture thread", status: "waiting", createdAt: $now}' \
    > "$bridge/projects/pcm/conversations/conv-fixed01.json"
  echo "$bridge|$proj|me0001"
}

# queue_msg <bridge> <sid> <msg-id> <body> — a pending message from peer01.
queue_msg() {
  local bridge="$1" sid="$2" id="$3" body="$4"
  jq -n --arg id "$id" --arg to "$sid" --arg body "$body" \
    '{id: $id, from: "peer01", to: $to, type: "query", content: $body, status: "pending",
      conversationId: "conv-fixed01", metadata: {fromProject: "peer", urgency: "normal"}}' \
    > "$bridge/projects/pcm/sessions/$sid/inbox/$id.json"
}

marker_path() { echo "$1/.post_compact_pending_$2"; }

BODY='Post-compact body "q" café'

# ---------------------------------------------------------------------------
echo ""
echo "Test: mark_post_compact_creates_marker_silently"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture mark)"
RC=0
OUT=$(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact) || RC=$?
assert_eq "mark: exit 0" "0" "$RC"
assert_eq "mark: prints nothing" "" "$OUT"
assert_file_exists "mark: marker created" "$(marker_path "$BRIDGE" "$SID")"
assert_eq "mark: no temp files left beside the marker" "" \
  "$(find "$BRIDGE" -maxdepth 1 -name '.post_compact_pending_*.*' 2>/dev/null)"

echo ""
echo "Test: mark_post_compact_non_bridge_cwd_is_silent_noop"
NB="$TEST_TMPDIR/nonbridge"
mkdir -p "$NB/cwd"
RC=0
OUT=$(cd "$NB/cwd" && env -u BRIDGE_SESSION_ID BRIDGE_DIR="$NB/bridge" bash "$CHECK_INBOX" --mark-post-compact) || RC=$?
assert_eq "non-bridge mark: exit 0" "0" "$RC"
assert_eq "non-bridge mark: prints nothing" "" "$OUT"
assert_eq "non-bridge mark: creates nothing" "no" "$([ -e "$NB/bridge" ] && echo yes || echo no)"
assert_eq "non-bridge mark: cwd untouched" "" "$(ls -A "$NB/cwd")"

# ---------------------------------------------------------------------------
echo ""
echo "Test: marker_no_messages_default_devin_emits_summary_once"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture summary-alone)"
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX")
CTX=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")
assert_eq "summary-alone: one JSON document" "1" "$(jq -s 'length' <<<"$OUT")"
assert_eq "summary-alone: event UserPromptSubmit" "UserPromptSubmit" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
assert_contains "summary-alone: state header" "=== CLAUDE BRIDGE STATE ===" "$CTX"
assert_contains "summary-alone: lists the conversation" "conv-fixed01: Fixture thread \\[waiting\\]" "$CTX"
assert_eq "summary-alone: no pending-message header" "no" "$(grep -q 'pending message(s)' <<<"$CTX" && echo yes || echo no)"
assert_eq "summary-alone: marker removed" "no" "$([ -e "$(marker_path "$BRIDGE" "$SID")" ] && echo yes || echo no)"
OUT2=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX")
assert_eq "summary-alone: next call is back to baseline" '{"continue": true}' "$OUT2"

# ---------------------------------------------------------------------------
echo ""
echo "Test: marker_plus_pending_message_single_emission"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture with-msg)"
INBOX="$BRIDGE/projects/pcm/sessions/$SID/inbox"
queue_msg "$BRIDGE" "$SID" "msg-pcm000000001" "$BODY"
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX")
CTX=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")
assert_eq "with-msg: one JSON document" "1" "$(jq -s 'length' <<<"$OUT")"
assert_contains "with-msg: summary present" "=== CLAUDE BRIDGE STATE ===" "$CTX"
assert_contains "with-msg: message header present" "=== CLAUDE BRIDGE: 1 pending message(s) ===" "$CTX"
assert_contains "with-msg: body present" "$BODY" "$CTX"
SUM_LINE=$(grep -n '=== CLAUDE BRIDGE STATE ===' <<<"$CTX" | cut -d: -f1 || true)
MSG_LINE=$(grep -n 'pending message(s) ===' <<<"$CTX" | cut -d: -f1 || true)
assert_eq "with-msg: summary precedes messages" "yes" "$([ -n "$SUM_LINE" ] && [ -n "$MSG_LINE" ] && [ "$SUM_LINE" -lt "$MSG_LINE" ] && echo yes || echo no)"
assert_file_exists "with-msg: message archived" "$INBOX/.delivered/msg-pcm000000001.json"
assert_eq "with-msg: inbox copy gone" "no" "$([ -e "$INBOX/msg-pcm000000001.json" ] && echo yes || echo no)"
assert_eq "with-msg: marker removed" "no" "$([ -e "$(marker_path "$BRIDGE" "$SID")" ] && echo yes || echo no)"

# ---------------------------------------------------------------------------
echo ""
echo "Test: marker_rate_limited_within_window_still_emits"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture rate)"
date +%s > "$BRIDGE/.last_inbox_check_${SID}"   # inside the 5s window
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --rate-limited)
assert_eq "rate: event PostToolUse" "PostToolUse" "$(jq -r '.hookSpecificOutput.hookEventName // ""' <<<"$OUT")"
assert_contains "rate: summary emitted" "=== CLAUDE BRIDGE STATE ===" "$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$OUT")"
assert_eq "rate: marker removed" "no" "$([ -e "$(marker_path "$BRIDGE" "$SID")" ] && echo yes || echo no)"
OUT2=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --rate-limited)
assert_eq "rate: next call in window is throttled again" '{"continue": true}' "$OUT2"

# ---------------------------------------------------------------------------
echo ""
echo "Test: emit_failure_keeps_marker_and_message"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture fail)"
INBOX="$BRIDGE/projects/pcm/sessions/$SID/inbox"
queue_msg "$BRIDGE" "$SID" "msg-pcm000000002" "$BODY"
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
# jq stub that fails only for the hook-output emission.
mkdir -p "$TEST_TMPDIR/failbin"
cat > "$TEST_TMPDIR/failbin/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *hookSpecificOutput*) exit 3 ;; esac
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$TEST_TMPDIR/failbin/jq"
RC=0
OUT=$(cd "$PROJ" && PATH="$TEST_TMPDIR/failbin:$PATH" BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX") || RC=$?
assert_eq "fail: exit 0" "0" "$RC"
assert_file_exists "fail: marker kept" "$(marker_path "$BRIDGE" "$SID")"
assert_json_field "fail: message still pending" "$INBOX/msg-pcm000000002.json" ".status" "pending"
assert_eq "fail: not archived" "no" "$([ -e "$INBOX/.delivered/msg-pcm000000002.json" ] && echo yes || echo no)"
# Recovery: the next healthy call delivers both and clears the marker.
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX")
CTX=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")
assert_contains "fail-recovery: summary" "=== CLAUDE BRIDGE STATE ===" "$CTX"
assert_contains "fail-recovery: body" "$BODY" "$CTX"
assert_eq "fail-recovery: marker removed" "no" "$([ -e "$(marker_path "$BRIDGE" "$SID")" ] && echo yes || echo no)"

echo ""
echo "Test: emit_failure_no_messages_keeps_marker"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture fail-alone)"
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
RC=0
(cd "$PROJ" && PATH="$TEST_TMPDIR/failbin:$PATH" BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX") > /dev/null || RC=$?
assert_eq "fail-alone: exit 0" "0" "$RC"
assert_file_exists "fail-alone: marker kept" "$(marker_path "$BRIDGE" "$SID")"

# ---------------------------------------------------------------------------
echo ""
echo "Test: stop_and_drain_ignore_marker"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture stop-drain)"
(cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --stop-hook)
assert_eq "stop: empty output with no messages" "" "$OUT"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --drain)
assert_eq "drain: baseline output with no messages" '{"continue": true}' "$OUT"
assert_file_exists "stop/drain: marker untouched" "$(marker_path "$BRIDGE" "$SID")"

# ---------------------------------------------------------------------------
# Golden comparisons against the base commit's check-inbox.sh + lib/host.sh.
BASE_DIR="$TEST_TMPDIR/base/scripts"
mkdir -p "$BASE_DIR/lib"
HAVE_BASE=no
if git -C "$PLUGIN_DIR" show "$BASE_REV:plugins/session-bridge/scripts/check-inbox.sh" > "$BASE_DIR/check-inbox.sh" 2>/dev/null \
  && git -C "$PLUGIN_DIR" show "$BASE_REV:plugins/session-bridge/scripts/lib/host.sh" > "$BASE_DIR/lib/host.sh" 2>/dev/null; then
  HAVE_BASE=yes
fi
assert_eq "golden: base commit $BASE_REV scripts available" "yes" "$HAVE_BASE"

# run_both <label> <host|-> <args...>: run base and current against identical
# input (the inbox is snapshotted and restored between runs), normalize the
# script dirs, and compare bytes.
run_both() {
  local label="$1" host="$2"; shift 2
  local inbox="$BRIDGE/projects/pcm/sessions/$SID/inbox"
  rm -rf "$TEST_TMPDIR/snap"; cp -a "$inbox" "$TEST_TMPDIR/snap"
  rm -f "$BRIDGE/.last_inbox_check_${SID}"
  local hostenv=(env -u BRIDGE_HOST)
  [ "$host" != "-" ] && hostenv=(env BRIDGE_HOST="$host")
  (cd "$PROJ" && "${hostenv[@]}" BRIDGE_DIR="$BRIDGE" bash "$BASE_DIR/check-inbox.sh" "$@") \
    | sed "s#$BASE_DIR#@SCRIPTS@#g" > "$TEST_TMPDIR/golden.out"
  rm -rf "$inbox"; cp -a "$TEST_TMPDIR/snap" "$inbox"
  rm -f "$BRIDGE/.last_inbox_check_${SID}"
  (cd "$PROJ" && "${hostenv[@]}" BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" "$@") \
    | sed "s#$CUR_SCRIPTS#@SCRIPTS@#g" > "$TEST_TMPDIR/current.out"
  if cmp -s "$TEST_TMPDIR/golden.out" "$TEST_TMPDIR/current.out"; then SAME=yes; else SAME=no; fi
  assert_eq "golden: $label byte-identical" "yes" "$SAME"
}

if [ "$HAVE_BASE" = yes ]; then
  echo ""
  echo "Test: golden_summary_only_unchanged_off_devin"
  IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture golden-summary)"
  for H in - claude-code codex; do
    run_both "summary-only host=$H" "$H" --summary-only
  done
  assert_contains "golden: summary is bare text" "=== CLAUDE BRIDGE STATE ===" "$(head -1 "$TEST_TMPDIR/current.out")"

  echo ""
  echo "Test: golden_no_marker_default_and_rate_limited_unchanged"
  IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture golden-default)"
  for H in - claude-code codex devin; do
    run_both "default empty host=$H" "$H"
    run_both "rate-limited empty host=$H" "$H" --rate-limited
    queue_msg "$BRIDGE" "$SID" "msg-golden000001" "$BODY"
    run_both "default 1 msg host=$H" "$H"
    queue_msg "$BRIDGE" "$SID" "msg-golden000002" "$BODY"
    run_both "rate-limited 1 msg host=$H" "$H" --rate-limited
  done
fi

# ---------------------------------------------------------------------------
echo ""
echo "Test: devin_summary_only_event_flag"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture devin-summary)"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only --event PostCompaction)
assert_eq "devin summary: valid JSON" "yes" "$(jq -e . <<<"$OUT" >/dev/null 2>&1 && echo yes || echo no)"
assert_eq "devin summary: hookEventName" "PostCompaction" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
assert_contains "devin summary: carries the summary" "=== CLAUDE BRIDGE STATE ===" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only)
assert_eq "devin summary: --event defaults to PreCompact" "PreCompact" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
OUT=$(cd "$PROJ" && BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only --event PostCompaction)
assert_eq "codex summary ignores --event (bare text)" "=== CLAUDE BRIDGE STATE ===" "$(head -1 <<<"$OUT")"

print_results
