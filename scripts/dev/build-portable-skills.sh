#!/usr/bin/env bash
# scripts/dev/build-portable-skills.sh — generate the skills Codex and Devin
# load. Claude Code already exposes commands/bridge.md as session-bridge:bridge,
# so these live outside skills/ to avoid a second /bridge there.
# Writes <out-dir>/bridge-awareness/SKILL.md (copy) and <out-dir>/bridge/SKILL.md
# (commands/bridge.md, frontmatter reduced to name + description).
# Usage: bash scripts/dev/build-portable-skills.sh <out-dir>
# Regenerate the committed copy after editing either source:
#   bash scripts/dev/build-portable-skills.sh plugins/session-bridge/skills-portable
set -euo pipefail

[ $# -eq 1 ] && [ -n "$1" ] || { echo "Usage: $0 <out-dir>" >&2; exit 2; }
OUT="$1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$HERE/../../plugins/session-bridge"
CMD="$PLUGIN_DIR/commands/bridge.md"

# Line number of the frontmatter's closing "---" (the file must open with one).
END=$(awk 'NR==1 { if ($0 != "---") exit; next } $0 == "---" { print NR; exit }' "$CMD")
[ -n "$END" ] || { echo "error: no frontmatter in $CMD" >&2; exit 1; }
DESC=$(head -n "$END" "$CMD" | grep '^description:') \
  || { echo "error: no description in $CMD" >&2; exit 1; }

mkdir -p "$OUT/bridge-awareness" "$OUT/bridge"
cp "$PLUGIN_DIR/skills/bridge-awareness/SKILL.md" "$OUT/bridge-awareness/SKILL.md"
{
  printf -- '---\nname: bridge\n%s\n---\n' "$DESC"
  tail -n "+$((END + 1))" "$CMD"
} > "$OUT/bridge/SKILL.md"
