#!/usr/bin/env bash
# tests/test-portable-skills.sh — skills-portable/ (Codex/Devin) matches what
# scripts/dev/build-portable-skills.sh generates, and the manifests point at it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD="$PLUGIN_DIR/../../scripts/dev/build-portable-skills.sh"
PORTABLE="$PLUGIN_DIR/skills-portable"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-portable-skills.sh ==="

# frontmatter <file> — the lines between the first two "---" lines.
frontmatter() { awk 'NR==1 && $0=="---" {f=1; next} f && $0=="---" {exit} f' "$1"; }
# body <file> — everything after the closing "---".
body() { awk 'n>=2 {print; next} $0=="---" {n++}' "$1"; }

echo ""
echo "Test: committed_skills_match_a_fresh_build"
RC=0
bash "$BUILD" "$TEST_TMPDIR/out" > /dev/null 2>&1 || RC=$?
assert_eq "build: exit 0" "0" "$RC"
DRIFT=$(diff -r "$TEST_TMPDIR/out" "$PORTABLE" 2>&1) || true
assert_eq "build: no drift from skills-portable/" "" "$DRIFT"
bash "$BUILD" "$TEST_TMPDIR/out" > /dev/null 2>&1 || true
DRIFT=$(diff -r "$TEST_TMPDIR/out" "$PORTABLE" 2>&1) || true
assert_eq "build: rerun into the same dir is identical" "" "$DRIFT"

echo ""
echo "Test: every_portable_skill_has_name_and_description"
for NAME in bridge bridge-awareness; do
  SKILL="$PORTABLE/$NAME/SKILL.md"
  assert_file_exists "$NAME: SKILL.md" "$SKILL"
  [ -f "$SKILL" ] || continue
  assert_eq "$NAME: name" "name: $NAME" "$(frontmatter "$SKILL" | grep '^name:' || true)"
  assert_not_empty "$NAME: description" "$(frontmatter "$SKILL" | sed -n 's/^description: *//p')"
done

echo ""
echo "Test: bridge_skill_is_the_command_with_portable_frontmatter"
SKILL="$PORTABLE/bridge/SKILL.md"
CMD="$PLUGIN_DIR/commands/bridge.md"
if [ -f "$SKILL" ]; then
  assert_eq "bridge: only name and description keys" "name description" \
    "$(frontmatter "$SKILL" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')"
  assert_eq "bridge: same description as the command" \
    "$(frontmatter "$CMD" | grep '^description:')" "$(frontmatter "$SKILL" | grep '^description:')"
  assert_eq "bridge: body verbatim" "$(body "$CMD")" "$(body "$SKILL")"
fi

echo ""
echo "Test: manifest_and_skill_wiring"
CODEX_SKILLS=$(jq -r '.skills' "$PLUGIN_DIR/.codex-plugin/plugin.json")
assert_eq "codex manifest: skills path" "./skills-portable/" "$CODEX_SKILLS"
assert_dir_exists "codex manifest: skills path exists" "$PLUGIN_DIR/$CODEX_SKILLS"
assert_eq "claude code: no skills/bridge duplicate of /bridge" "no" \
  "$([ -e "$PLUGIN_DIR/skills/bridge" ] && echo yes || echo no)"
assert_contains "awareness skill: explains the Bridge scripts: line" "Bridge scripts:" \
  "$(cat "$PLUGIN_DIR/skills/bridge-awareness/SKILL.md")"
# v0.4.1: the run_in_background / timeout 0 rules are Claude Code's; on Codex
# the skills defer to the injected Standby (codex): line and its wait loop.
for F in skills/bridge-awareness/SKILL.md commands/bridge.md; do
  assert_contains "$F: Codex standby exception" "On Codex, follow the injected \`Standby (codex):\` line" \
    "$(cat "$PLUGIN_DIR/$F")"
  assert_contains "$F: Codex keeps waiting on the session" "write_stdin" "$(cat "$PLUGIN_DIR/$F")"
  assert_contains "$F: silent already_running end is not for Codex" "On Codex, \`already_running\` means" "$(cat "$PLUGIN_DIR/$F")"
done

echo ""
echo "Test: build_replaces_its_output_dirs"
mkdir -p "$TEST_TMPDIR/out/bridge"
touch "$TEST_TMPDIR/out/bridge/stale.md"
bash "$BUILD" "$TEST_TMPDIR/out" > /dev/null 2>&1 || true
assert_eq "build: stale file removed" "no" "$([ -e "$TEST_TMPDIR/out/bridge/stale.md" ] && echo yes || echo no)"

echo ""
echo "Test: build_rejects_descriptions_it_cannot_copy"
# fake_tree <name> <frontmatter> → a throwaway repo holding the build script.
fake_tree() {
  local t="$TEST_TMPDIR/tree-$1"
  mkdir -p "$t/scripts/dev" "$t/plugins/session-bridge/commands" "$t/plugins/session-bridge/skills/bridge-awareness"
  cp "$BUILD" "$t/scripts/dev/"
  printf -- '---\n%b---\nbody\n' "$2" > "$t/plugins/session-bridge/commands/bridge.md"
  echo skill > "$t/plugins/session-bridge/skills/bridge-awareness/SKILL.md"
  echo "$t"
}
for CASE in "ok|name: bridge\ndescription: one\nargument-hint: x\n|0" \
  "none|name: bridge\n|1" \
  "two|description: one\ndescription: two\n|1" \
  "folded|description: one\n  continued\n|1"; do
  IFS='|' read -r NAME FM WANT <<< "$CASE"
  T=$(fake_tree "$NAME" "$FM")
  RC=0
  ERR=$(bash "$T/scripts/dev/build-portable-skills.sh" "$T/out" 2>&1) || RC=$?
  assert_eq "build $NAME description: exit code" "$WANT" "$RC"
  [ "$WANT" = 0 ] || assert_contains "build $NAME description: says why" "description" "$ERR"
done
T=$(fake_tree source "description: one\n")
RC=0
bash "$T/scripts/dev/build-portable-skills.sh" "$T/plugins/session-bridge/skills" > /dev/null 2>&1 || RC=$?
assert_eq "build into the source skills dir: refused" "1" "$RC"
assert_file_exists "build into the source skills dir: source kept" \
  "$T/plugins/session-bridge/skills/bridge-awareness/SKILL.md"

print_results
