#!/usr/bin/env bash
# tests/fixtures/post-compact-golden/regen.sh — regenerate the golden outputs
# that tests/test-post-compact-marker.sh compares against, from a base revision
# (default 8c7ce58, the last commit before emit_summary). Needs git; the test
# suite itself does not. Intended differences from the base revision are then
# re-applied: codex and devin add a "Bridge scripts:" line before END BRIDGE in
# --drain and --summary-only output, and an empty --drain sends that line alone
# instead of bare continue. unset and claude-code stay as at the base.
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
for F in "$HERE"/drain.empty.codex.out "$HERE"/drain.empty.devin.out; do
  jq -n --arg line 'Bridge scripts: "@SCRIPTS@"' \
    '{continue: true, suppressOutput: false, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $line}}' > "$F"
done
echo "Regenerated from $REV into $HERE"
