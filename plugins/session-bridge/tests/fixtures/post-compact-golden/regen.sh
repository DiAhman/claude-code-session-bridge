#!/usr/bin/env bash
# tests/fixtures/post-compact-golden/regen.sh — regenerate the golden outputs
# that tests/test-post-compact-marker.sh compares against, from a base revision
# (default 8c7ce58, the last commit before emit_summary). Needs git; the test
# suite itself does not.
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
echo "Regenerated from $REV into $HERE"
