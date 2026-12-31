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
# Only a single-line description can be copied: reject a missing or repeated key,
# and an indented line after it (a folded or multi-line value).
DESC=$(head -n "$END" "$CMD" | awk '
  /^description:/ { n++; line = $0; after = NR + 1 }
  NR == after && /^[[:space:]]/ { bad = 1 }
  END { if (n != 1 || bad) exit 1; print line }') \
  || { echo "error: $CMD needs exactly one single-line description" >&2; exit 1; }

# The output dirs are replaced, so never let them be the source skill.
[ ! "$OUT/bridge-awareness" -ef "$PLUGIN_DIR/skills/bridge-awareness" ] \
  || { echo "error: $OUT holds the source skill" >&2; exit 1; }
rm -rf "$OUT/bridge" "$OUT/bridge-awareness"
mkdir -p "$OUT/bridge-awareness" "$OUT/bridge"
cp "$PLUGIN_DIR/skills/bridge-awareness/SKILL.md" "$OUT/bridge-awareness/SKILL.md"
{
  printf -- '---\nname: bridge\n%s\n---\n' "$DESC"
  tail -n "+$((END + 1))" "$CMD"
} > "$OUT/bridge/SKILL.md"
