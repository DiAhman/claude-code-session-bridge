#!/usr/bin/env bash
# tests/test-host-lib.sh — Tests for scripts/lib/host.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$PLUGIN_DIR/scripts/lib/host.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-host-lib.sh ==="

# shellcheck source=/dev/null
source "$LIB"

# Run a function with BRIDGE_HOST unset (no arg) or set to $2.
with_host() {
  local FN="$1"
  if [ "$#" -lt 2 ]; then
    (unset BRIDGE_HOST; "$FN")
  else
    (BRIDGE_HOST="$2"; "$FN")
  fi
}

echo ""
echo "Test 1: sourcing is silent and leaves shell options alone"
GOT=$(bash -c 'BEFORE=$-; source "$1"; [ "$BEFORE" = "$-" ] || echo "options changed"' _ "$LIB" 2>&1)
assert_eq "no output, no option changes" "" "$GOT"

echo ""
echo "Test 2: bridge_host"
assert_eq "unset"         "claude-code" "$(with_host bridge_host)"
assert_eq "empty"         "claude-code" "$(with_host bridge_host "")"
assert_eq "claude-code"   "claude-code" "$(with_host bridge_host "claude-code")"
assert_eq "Codex"         "codex"       "$(with_host bridge_host "Codex")"
assert_eq "padded codex"  "codex"       "$(with_host bridge_host " codex ")"
assert_eq "devin"         "devin"       "$(with_host bridge_host "devin")"
assert_eq "aider"         "claude-code" "$(with_host bridge_host "aider")"

echo ""
echo "Test 3: bridge_host_recorded"
assert_eq "unset"  "unknown" "$(with_host bridge_host_recorded)"
assert_eq "aider"  "unknown" "$(with_host bridge_host_recorded "aider")"
assert_eq "devin"  "devin"   "$(with_host bridge_host_recorded "devin")"

echo ""
echo "Test 3b: bridge_host_recorded falls back to model-shell markers"
# rec [VAR=value...] — bridge_host_recorded with BRIDGE_HOST and every marker
# unset, then the given assignments exported.
rec() {
  (
    unset BRIDGE_HOST CLAUDECODE CODEX_THREAD_ID DEVIN_TRACEPARENT CHISEL_SESSION_DB
    for KV in "$@"; do export "${KV?}"; done
    bridge_host_recorded
  )
}
assert_eq "no markers"                 "unknown"     "$(rec)"
assert_eq "CLAUDECODE=1"               "claude-code" "$(rec CLAUDECODE=1)"
assert_eq "CLAUDECODE=0"               "unknown"     "$(rec CLAUDECODE=0)"
assert_eq "CODEX_THREAD_ID"            "codex"       "$(rec CODEX_THREAD_ID=01a2ca76-0372)"
assert_eq "DEVIN_TRACEPARENT"          "devin"       "$(rec DEVIN_TRACEPARENT=00-abc-def-01)"
assert_eq "CHISEL_SESSION_DB"          "devin"       "$(rec CHISEL_SESSION_DB=/x/db)"
assert_eq "empty markers are ignored"  "unknown"     "$(rec CODEX_THREAD_ID= DEVIN_TRACEPARENT= CHISEL_SESSION_DB= CLAUDECODE=)"
assert_eq "codex launched from Claude Code" "codex"  "$(rec CLAUDECODE=1 CODEX_THREAD_ID=x)"
assert_eq "devin launched from Claude Code" "devin"  "$(rec CLAUDECODE=1 DEVIN_TRACEPARENT=x)"
assert_eq "BRIDGE_HOST beats markers"  "devin"       "$(rec CODEX_THREAD_ID=x BRIDGE_HOST=devin)"
assert_eq "unrecognized BRIDGE_HOST falls back to markers" "codex" "$(rec BRIDGE_HOST=aider CODEX_THREAD_ID=x)"
assert_eq "bridge_host ignores markers" "claude-code" \
  "$( (unset BRIDGE_HOST; export CODEX_THREAD_ID=x DEVIN_TRACEPARENT=y; bridge_host) )"

echo ""
echo "Test 4: emit_context is the same on every host"
for H in claude-code codex devin; do
  OUT=$(BRIDGE_HOST="$H"; emit_context PostToolUse "hi")
  assert_eq "$H event"    "PostToolUse" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
  assert_eq "$H context"  "hi"          "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
  assert_eq "$H continue" "true"        "$(jq -r '.continue' <<<"$OUT")"
  assert_eq "$H suppressOutput" "false" "$(jq -r '.suppressOutput' <<<"$OUT")"
done

echo ""
echo "Test 5: emit_stop_block shapes"
OUT=$(BRIDGE_HOST=claude-code; emit_stop_block 2 "BODY")
assert_eq "claude-code decision" "block" "$(jq -r '.decision' <<<"$OUT")"
assert_eq "claude-code reason" "2 bridge message(s) pending" "$(jq -r '.reason' <<<"$OUT")"
assert_eq "claude-code context" "BODY" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
assert_eq "claude-code event" "Stop" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
for H in codex devin; do
  OUT=$(BRIDGE_HOST="$H"; emit_stop_block 2 "BODY")
  assert_eq "$H decision" "block" "$(jq -r '.decision' <<<"$OUT")"
  assert_eq "$H reason" "BODY" "$(jq -r '.reason' <<<"$OUT")"
  assert_eq "$H no hookSpecificOutput" "false" "$(jq -r 'has("hookSpecificOutput")' <<<"$OUT")"
done

echo ""
echo "Test 6: awkward text survives round-trip"
BODY=$'say "hi" \\ path\nline2 café ✓'
OUT=$(BRIDGE_HOST=codex; emit_stop_block 1 "$BODY")
if jq -e . <<<"$OUT" >/dev/null 2>&1; then PARSES=yes; else PARSES=no; fi
assert_eq "codex output parses" "yes" "$PARSES"
assert_eq "codex reason is exact" "$BODY" "$(jq -r '.reason' <<<"$OUT")"

echo ""
echo "Test 7: claude-code output is byte-identical to check-inbox.sh's jq calls"
# cmp on files, so trailing newlines and whitespace count.
jq -n --arg reason "3 bridge message(s) pending" --arg ctx "$BODY" \
  '{decision: "block", reason: $reason, hookSpecificOutput: {hookEventName: "Stop", additionalContext: $ctx}}' \
  > "$TEST_TMPDIR/stop.expected"
(BRIDGE_HOST=claude-code; emit_stop_block 3 "$BODY") > "$TEST_TMPDIR/stop.actual"
if cmp -s "$TEST_TMPDIR/stop.expected" "$TEST_TMPDIR/stop.actual"; then SAME=yes; else SAME=no; fi
assert_eq "stop block bytes" "yes" "$SAME"
jq -n --arg msg "$BODY" --arg event "UserPromptSubmit" \
  '{continue: true, suppressOutput: false, hookSpecificOutput: {hookEventName: $event, additionalContext: $msg}}' \
  > "$TEST_TMPDIR/ctx.expected"
emit_context UserPromptSubmit "$BODY" > "$TEST_TMPDIR/ctx.actual"
if cmp -s "$TEST_TMPDIR/ctx.expected" "$TEST_TMPDIR/ctx.actual"; then SAME=yes; else SAME=no; fi
assert_eq "context bytes" "yes" "$SAME"

echo ""
echo "Test 8: emitters return jq's exit status"
mkdir -p "$TEST_TMPDIR/failbin"
printf '#!/bin/sh\nexit 3\n' > "$TEST_TMPDIR/failbin/jq"
chmod +x "$TEST_TMPDIR/failbin/jq"
RC=0; (PATH="$TEST_TMPDIR/failbin:$PATH"; emit_context Stop x) >/dev/null || RC=$?
assert_eq "emit_context status" "3" "$RC"
for H in claude-code codex; do
  RC=0; (PATH="$TEST_TMPDIR/failbin:$PATH"; BRIDGE_HOST="$H"; emit_stop_block 1 x) >/dev/null || RC=$?
  assert_eq "emit_stop_block status ($H)" "3" "$RC"
done

echo ""
echo "Test 9: emit_summary is bare text off Devin, additionalContext on Devin"
SUMMARY=$'=== CLAUDE BRIDGE STATE ===\nProject: p "q" café\n=== END BRIDGE ==='
printf '%s\n' "$SUMMARY" > "$TEST_TMPDIR/summary.expected"
for H in unset claude-code codex; do
  if [ "$H" = unset ]; then
    (unset BRIDGE_HOST; emit_summary PreCompact "$SUMMARY") > "$TEST_TMPDIR/summary.actual"
  else
    (BRIDGE_HOST="$H"; emit_summary PreCompact "$SUMMARY") > "$TEST_TMPDIR/summary.actual"
  fi
  if cmp -s "$TEST_TMPDIR/summary.expected" "$TEST_TMPDIR/summary.actual"; then SAME=yes; else SAME=no; fi
  assert_eq "$H summary bytes are printf '%s\\n'" "yes" "$SAME"
done
OUT=$(BRIDGE_HOST=devin; emit_summary PostCompaction "$SUMMARY")
assert_eq "devin summary event" "PostCompaction" "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$OUT")"
assert_eq "devin summary context" "$SUMMARY" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
(BRIDGE_HOST=devin; emit_context PostCompaction "$SUMMARY") > "$TEST_TMPDIR/dsum.expected"
(BRIDGE_HOST=devin; emit_summary PostCompaction "$SUMMARY") > "$TEST_TMPDIR/dsum.actual"
if cmp -s "$TEST_TMPDIR/dsum.expected" "$TEST_TMPDIR/dsum.actual"; then SAME=yes; else SAME=no; fi
assert_eq "devin summary bytes equal emit_context" "yes" "$SAME"
RC=0; (PATH="$TEST_TMPDIR/failbin:$PATH"; BRIDGE_HOST=devin; emit_summary PreCompact x) >/dev/null || RC=$?
assert_eq "emit_summary status (devin)" "3" "$RC"

print_results
