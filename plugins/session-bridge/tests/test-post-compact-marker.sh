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
# Checked-in golden outputs, generated once from the base commit (8c7ce58, the
# last commit before emit_summary) by fixtures/post-compact-golden/regen.sh.
GOLDEN_DIR="$SCRIPT_DIR/fixtures/post-compact-golden"
# Set by regen.sh: a dir holding the base check-inbox.sh + lib/host.sh. In that
# mode the golden cases write fixtures instead of comparing against them.
GOLDEN_REGEN_FROM="${GOLDEN_REGEN_FROM:-}"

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
assert_file_exists "fail: marker moved back" "$(marker_path "$BRIDGE" "$SID")"
assert_eq "fail: no claimed marker left" "" "$(find "$BRIDGE" -maxdepth 1 -name '.post_compact_pending_*.claimed.*')"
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
assert_eq "drain: only the script path with no messages (no summary)" \
  "Bridge scripts: \"$CUR_SCRIPTS\"" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
assert_file_exists "stop/drain: marker untouched" "$(marker_path "$BRIDGE" "$SID")"

# ---------------------------------------------------------------------------
# Golden comparisons: without a marker, every mode's stdout must match the base
# commit byte for byte. Script dirs are normalized to @SCRIPTS@.
if [ -n "$GOLDEN_REGEN_FROM" ]; then
  GOLDEN_SCRIPT="$GOLDEN_REGEN_FROM/check-inbox.sh"
  GOLDEN_SCRIPT_DIR="$GOLDEN_REGEN_FROM"
  mkdir -p "$GOLDEN_DIR"
else
  GOLDEN_SCRIPT="$CHECK_INBOX"
  GOLDEN_SCRIPT_DIR="$CUR_SCRIPTS"
fi

# golden_case <name> <host|-> <with-msg yes|no> [args...]
golden_case() {
  local name="$1" host="$2" withmsg="$3"; shift 3
  local bridge proj sid
  IFS='|' read -r bridge proj sid <<< "$(fixture "g-$name")"
  if [ "$withmsg" = yes ]; then
    queue_msg "$bridge" "$sid" "msg-golden000001" "$BODY"
  fi
  local hostenv=(env -u BRIDGE_HOST)
  [ "$host" != "-" ] && hostenv=(env BRIDGE_HOST="$host")
  local out="$TEST_TMPDIR/g-$name.out"
  (cd "$proj" && "${hostenv[@]}" BRIDGE_DIR="$bridge" bash "$GOLDEN_SCRIPT" "$@") \
    | sed "s#$GOLDEN_SCRIPT_DIR#@SCRIPTS@#g" > "$out"
  if [ -n "$GOLDEN_REGEN_FROM" ]; then
    cp "$out" "$GOLDEN_DIR/$name.out"
    echo "  wrote $name.out"
    return 0
  fi
  if [ -f "$GOLDEN_DIR/$name.out" ] && cmp -s "$GOLDEN_DIR/$name.out" "$out"; then SAME=yes; else SAME=no; fi
  assert_eq "golden: $name byte-identical" "yes" "$SAME"
}

echo ""
echo "Test: golden_no_marker_outputs_match_base"
for H in - claude-code codex devin; do
  HN="$H"; [ "$H" = "-" ] && HN=unset
  if [ "$H" != devin ]; then
    golden_case "summary-only.$HN" "$H" no --summary-only
  fi
  for M in default rate-limited stop-hook drain; do
    if [ "$M" = default ]; then
      golden_case "$M.empty.$HN" "$H" no
      golden_case "$M.msg.$HN" "$H" yes
    else
      golden_case "$M.empty.$HN" "$H" no "--$M"
      golden_case "$M.msg.$HN" "$H" yes "--$M"
    fi
  done
done
if [ -z "$GOLDEN_REGEN_FROM" ]; then
  assert_contains "golden: summary fixture is bare text" "=== CLAUDE BRIDGE STATE ===" "$(head -1 "$GOLDEN_DIR/summary-only.unset.out")"
  assert_contains "golden: message fixture carries the body" "Post-compact body" "$(cat "$GOLDEN_DIR/default.msg.devin.out")"
fi

# ---------------------------------------------------------------------------
echo ""
echo "Test: corrupt_file_never_blocks_delivery"
for CORRUPT in conv manifest; do
  IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture "corrupt-$CORRUPT")"
  INBOX="$BRIDGE/projects/pcm/sessions/$SID/inbox"
  if [ "$CORRUPT" = conv ]; then
    printf '{"status": "wait' > "$BRIDGE/projects/pcm/conversations/conv-bad.json"
  else
    printf '{"sessionId": ' > "$BRIDGE/projects/pcm/sessions/peer01/manifest.json"
  fi
  queue_msg "$BRIDGE" "$SID" "msg-corrupt00001" "$BODY"
  (cd "$PROJ" && BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --mark-post-compact)
  RC=0
  OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" 2>/dev/null) || RC=$?
  assert_eq "corrupt $CORRUPT: exit 0" "0" "$RC"
  assert_eq "corrupt $CORRUPT: valid JSON" "yes" "$(jq -e . <<<"$OUT" >/dev/null 2>&1 && echo yes || echo no)"
  CTX=$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$OUT" 2>/dev/null || true)
  assert_contains "corrupt $CORRUPT: body delivered" "$BODY" "$CTX"
  assert_contains "corrupt $CORRUPT: summary still present" "=== CLAUDE BRIDGE STATE ===" "$CTX"
  assert_file_exists "corrupt $CORRUPT: message archived" "$INBOX/.delivered/msg-corrupt00001.json"
  assert_eq "corrupt $CORRUPT: marker cleared" "" "$(find "$BRIDGE" -maxdepth 1 -name '.post_compact_pending_*')"
done

echo ""
echo "Test: summary_only_corrupt_conversation_claude_code"
# Base 8c7ce58 aborted here: rc=4, no stdout, jq parse error on stderr. Now the
# unparseable file is skipped and the rest of the summary is printed.
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture corrupt-summary)"
printf '{"status": "wait' > "$BRIDGE/projects/pcm/conversations/conv-bad.json"
RC=0
OUT=$(cd "$PROJ" && BRIDGE_HOST=claude-code BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only 2>/dev/null) || RC=$?
assert_eq "corrupt summary-only: exit 0" "0" "$RC"
assert_eq "corrupt summary-only: bare-text header" "=== CLAUDE BRIDGE STATE ===" "$(head -1 <<<"$OUT")"
assert_contains "corrupt summary-only: good conversation listed" "conv-fixed01" "$OUT"
assert_eq "corrupt summary-only: bad conversation skipped" "no" "$(grep -q 'conv-bad' <<<"$OUT" && echo yes || echo no)"

# ---------------------------------------------------------------------------
echo ""
echo "Test: emit_failure_keeps_newer_marker"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture fail-newer)"
MARKER="$(marker_path "$BRIDGE" "$SID")"
echo "OLD" > "$MARKER"
# jq stub: a new compaction (fresh marker) lands mid-emit, then the emit fails.
mkdir -p "$TEST_TMPDIR/newerbin"
{
  echo '#!/usr/bin/env bash'
  echo 'case "$*" in *hookSpecificOutput*) echo NEW > "$STUB_MARKER"; exit 3 ;; esac'
  echo "exec \"$REAL_JQ\" \"\$@\""
} > "$TEST_TMPDIR/newerbin/jq"
chmod +x "$TEST_TMPDIR/newerbin/jq"
RC=0
(cd "$PROJ" && STUB_MARKER="$MARKER" PATH="$TEST_TMPDIR/newerbin:$PATH" BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX") > /dev/null || RC=$?
assert_eq "newer: exit 0" "0" "$RC"
assert_eq "newer: the newer marker survives" "NEW" "$(cat "$MARKER" 2>/dev/null || true)"
assert_eq "newer: claimed copy removed" "" "$(find "$BRIDGE" -maxdepth 1 -name '.post_compact_pending_*.claimed.*')"

echo ""
echo "Test: claim_from_dead_process_is_recovered"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture dead-claim)"
MARKER="$(marker_path "$BRIDGE" "$SID")"
DEAD_PID=$(sh -c 'echo $$')
while kill -0 "$DEAD_PID" 2>/dev/null; do sleep 0.1; done
echo "x" > "$MARKER.claimed.$DEAD_PID"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX")
assert_contains "dead-claim: summary emitted" "=== CLAUDE BRIDGE STATE ===" "$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$OUT")"
assert_eq "dead-claim: nothing left behind" "" "$(find "$BRIDGE" -maxdepth 1 -name '.post_compact_pending_*')"

# ---------------------------------------------------------------------------
echo ""
echo "Test: event_flag_rejects_flag_like_value"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture event-reject)"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --event --summary-only)
assert_eq "event-reject: --summary-only not swallowed (JSON)" "yes" "$(jq -e . <<<"$OUT" >/dev/null 2>&1 && echo yes || echo no)"
assert_eq "event-reject: default event kept" "PreCompact" "$(jq -r '.hookSpecificOutput.hookEventName // ""' <<<"$OUT" 2>/dev/null || true)"
LOG="$BRIDGE/projects/pcm/sessions/$SID/bridge-listen.log"
assert_contains "event-reject: logged" "WARN --event value rejected (--summary-only)" "$(cat "$LOG" 2>/dev/null || true)"
OUT=$(cd "$PROJ" && BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only --event)
assert_eq "event-reject: trailing --event keeps default" "PreCompact" "$(jq -r '.hookSpecificOutput.hookEventName // ""' <<<"$OUT" 2>/dev/null || true)"

echo ""
echo "Test: devin_summary_only_emit_failure_is_logged"
IFS='|' read -r BRIDGE PROJ SID <<< "$(fixture summary-fail)"
RC=0
OUT=$(cd "$PROJ" && PATH="$TEST_TMPDIR/failbin:$PATH" BRIDGE_HOST=devin BRIDGE_DIR="$BRIDGE" bash "$CHECK_INBOX" --summary-only --event PostCompaction) || RC=$?
assert_eq "summary-fail: exit 0" "0" "$RC"
assert_eq "summary-fail: no stdout" "" "$OUT"
LOG="$BRIDGE/projects/pcm/sessions/$SID/bridge-listen.log"
assert_contains "summary-fail: FAIL logged" "FAIL mode=summary-only event=PostCompaction reason=emit-failed" "$(cat "$LOG" 2>/dev/null || true)"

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
