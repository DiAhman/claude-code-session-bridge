#!/usr/bin/env bash
# tests/fixtures/post-compact-golden/regen.sh — regenerate the golden outputs
# that tests/test-post-compact-marker.sh compares against, from a base revision
# (default 8c7ce58, the last commit before emit_summary). Needs git; the test
# suite itself does not. Intended differences from the base revision are then
# re-applied: codex and devin add a "Bridge scripts:" line before END BRIDGE in
# --drain and --summary-only output, and an empty --drain sends that line alone
# instead of bare continue. codex also adds its "Standby (codex):" line right
# after the "Bridge scripts:" line (v0.4.1 text: keep polling the running
# listener session, timeout 280). unset and claude-code stay as at the base.
# Deliberate delta on every host, claude-code included (v0.4.0 I2): the
# "To respond:" line adds " --conversation <id>" only when the message has a
# conversation id; before, a null-conversation message (ping, routing-query,
# session-ended, recipient-stale) got a bare trailing "--conversation ". The
# fixture message is a query in conversation conv-fixed01, so no fixture
# changes and nothing needs re-applying here. A null-conversation fixture
# would need its "--conversation " suffix stripped after regeneration.
# Usage: bash tests/fixtures/post-compact-golden/regen.sh [<rev>]
set -euo pipefail
REV="${1:-8c7ce58}"
HERE="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$HERE/../../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/scripts/lib"
git -C "$PLUGIN_DIR" show "$REV:plugins/session-bridge/scripts/check-inbox.sh" > "$TMP/scripts/check-inbox.sh"
git -C "$PLUGIN_DIR" show "$REV:plugins/session-bridge/scripts/lib/host.sh" > "$TMP/scripts/lib/host.sh"
GOLDEN_REGEN_FROM="$TMP/scripts" bash "$PLUGIN_DIR/tests/test-post-compact-marker.sh" | grep -E '^  wrote ' || true
# JSON fixtures hold the block as one escaped string, bare-text ones as lines.
for F in "$HERE"/summary-only.codex.out "$HERE"/drain.msg.codex.out "$HERE"/drain.msg.devin.out; do
  # (backslash-newline, not \n: BSD sed has no \n in replacements)
  sed -e 's|^=== END BRIDGE ===$|Bridge scripts: "@SCRIPTS@"\
&|' \
      -e 's|\\n=== END BRIDGE ===|\\nBridge scripts: \\"@SCRIPTS@\\"&|' "$F" > "$TMP/fixture"
  cp "$TMP/fixture" "$F"
done
STANDBY='Standby (codex): run bash "@SCRIPTS@/bridge-listen.sh" <session-id> 280 in the FOREGROUND. If the shell tool returns a running session or process id instead of an exit code, the listener is still running: do not end your turn; immediately wait on that same session with a long yield (e.g. write_stdin with empty input and yield_time_ms 300000, or wait on a yielded exec cell) and repeat until it exits. Never end the turn while the listener runs. When it exits, handle the message (or the timeout), then run it again. If it prints BRIDGE_STATUS=already_running, an earlier listener is still running (Esc does not stop it): wait on the earlier listener'\''s session id if you still have it, otherwise tell the operator; do not end your turn silently.'
# codex: the standby line goes after the Bridge scripts line (bare text and JSON)
STANDBY_JSON=$(jq -n --arg s "$STANDBY" '$s' | sed 's/^"//; s/"$//')
for F in "$HERE"/summary-only.codex.out "$HERE"/drain.msg.codex.out; do
  SB="$STANDBY" SBJ="$STANDBY_JSON" awk '
    BEGIN { sb = ENVIRON["SB"]; sbj = ENVIRON["SBJ"]; gsub(/&/, "\\\\&", sbj) }
    $0 == "Bridge scripts: \"@SCRIPTS@\"" { print; print sb; next }
    { gsub(/\\nBridge scripts: \\"@SCRIPTS@\\"/, "&\\n" sbj); print }' "$F" > "$TMP/fixture"
  cp "$TMP/fixture" "$F"
done
for F in "$HERE"/drain.empty.codex.out "$HERE"/drain.empty.devin.out; do
  LINE='Bridge scripts: "@SCRIPTS@"'
  case "$F" in *codex*) LINE="$LINE"$'\n'"$STANDBY" ;; esac
  jq -n --arg line "$LINE" \
    '{continue: true, suppressOutput: false, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $line}}' > "$F"
done
echo "Regenerated from $REV into $HERE"
