#!/usr/bin/env bash
# tests/test-hooks-config.sh — Per-host hook wiring: Claude Code hooks.json,
# Codex hooks/manifest/marketplace, Devin hooks/manifest, and no-op behaviour in non-bridge sessions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$PLUGIN_DIR/../.." && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

CLAUDE_HOOKS="$PLUGIN_DIR/hooks/hooks.json"
CODEX_HOOKS="$PLUGIN_DIR/hooks/codex-hooks.json"
DEVIN_HOOKS="$PLUGIN_DIR/hooks/devin-hooks.json"
CLAUDE_MANIFEST="$PLUGIN_DIR/.claude-plugin/plugin.json"
CODEX_MANIFEST="$PLUGIN_DIR/.codex-plugin/plugin.json"
DEVIN_MANIFEST="$PLUGIN_DIR/.devin-plugin/plugin.json"
MARKETPLACE="$REPO_ROOT/.agents/plugins/marketplace.json"

commands_of() {
  jq -r '.hooks[][].hooks[].command' "$1" 2>/dev/null || true
}

echo "=== test-hooks-config.sh ==="

# --- Command prefixes and referenced scripts ---
for PAIR in "claude-code:$CLAUDE_HOOKS" "codex:$CODEX_HOOKS" "devin:$DEVIN_HOOKS"; do
  HOST="${PAIR%%:*}"
  FILE="${PAIR#*:}"
  PREFIX="BRIDGE_HOST=$HOST bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/"
  COUNT=0
  BAD_PREFIX=""
  BAD_SCRIPT=""
  while IFS= read -r CMD; do
    [ -n "$CMD" ] || continue
    COUNT=$((COUNT + 1))
    case "$CMD" in
      "$PREFIX"*) ;;
      *) BAD_PREFIX="$BAD_PREFIX [$CMD]" ;;
    esac
    REL="${CMD#*\$\{CLAUDE_PLUGIN_ROOT\}/}"
    REL="${REL%%\"*}"
    [ -s "$PLUGIN_DIR/$REL" ] || BAD_SCRIPT="$BAD_SCRIPT [$REL]"
  done < <(commands_of "$FILE")
  assert_eq "$HOST hooks: file has commands" "yes" "$([ "$COUNT" -gt 0 ] && echo yes || echo no)"
  assert_eq "$HOST hooks: every command starts with the host prefix" "" "$BAD_PREFIX"
  assert_eq "$HOST hooks: every referenced script exists and is non-empty" "" "$BAD_SCRIPT"

  ASYNC=$(jq '[.hooks[][].hooks[] | select(.async == true)] | length' "$FILE" 2>/dev/null || echo "unreadable")
  assert_eq "$HOST hooks: no handler is async" "0" "$ASYNC"
done

# --- Codex events and handler table ---
EVENTS=$(jq -r '.hooks | keys_unsorted | join(" ")' "$CODEX_HOOKS" 2>/dev/null || echo "")
assert_eq "codex hooks: event set" \
  "SessionStart UserPromptSubmit PostToolUse Stop PreCompact SessionEnd" "$EVENTS"

# handler_table <file> — one "<event> <matcher|-> <script> [args]" line per handler.
handler_table() {
  jq -r '
    .hooks | to_entries[] | .key as $event | .value[]
    | (if (.matcher // "") == "" then "-" else .matcher end) as $matcher | .hooks[]
    | "\($event) \($matcher) \(.command | sub("^.*/scripts/"; "") | sub("\""; ""))"
  ' "$1" 2>/dev/null || true
}

CLAUDE_EXPECTED_TABLE='SessionStart - auto-join.sh
SessionStart - check-inbox.sh --drain
SessionStart compact clear-compacting.sh
UserPromptSubmit - clear-compacting.sh
UserPromptSubmit - check-inbox.sh
PostToolUse - check-inbox.sh --rate-limited
Stop - check-inbox.sh --stop-hook
SessionEnd - close-session.sh
PreCompact - pre-compact.sh
PreCompact - check-inbox.sh --summary-only'
assert_eq "claude-code hooks: matchers, scripts, args and order" \
  "$CLAUDE_EXPECTED_TABLE" "$(handler_table "$CLAUDE_HOOKS")"

TABLE=$(handler_table "$CODEX_HOOKS")
EXPECTED_TABLE='SessionStart startup|resume|clear|compact auto-join.sh
SessionStart startup|resume|clear|compact check-inbox.sh --drain
SessionStart ^compact$ clear-compacting.sh
SessionStart ^compact$ check-inbox.sh --summary-only
UserPromptSubmit - clear-compacting.sh
UserPromptSubmit - check-inbox.sh
PostToolUse - check-inbox.sh --rate-limited
Stop - check-inbox.sh --stop-hook
PreCompact - pre-compact.sh
SessionEnd - close-session.sh'
assert_eq "codex hooks: matchers, scripts, args and order" "$EXPECTED_TABLE" "$TABLE"

EXTRA_KEYS=$(jq -r '[.hooks[][].hooks[] | keys[]] | unique | join(" ")' "$CODEX_HOOKS" 2>/dev/null || echo "")
assert_eq "codex hooks: handlers carry only type and command" "command type" "$EXTRA_KEYS"

# --- Codex manifest ---
WANT_VERSION=$(jq -r '.version' "$CLAUDE_MANIFEST")
assert_json_field "codex manifest: name" "$CODEX_MANIFEST" '.name' "session-bridge"
assert_json_field "codex manifest: version matches Claude manifest" "$CODEX_MANIFEST" '.version' "$WANT_VERSION"
assert_json_field "codex manifest: skills dir" "$CODEX_MANIFEST" '.skills' "./skills-portable/"
HOOKS_REL=$(jq -r '.hooks // ""' "$CODEX_MANIFEST" 2>/dev/null || echo "")
assert_file_exists "codex manifest: hooks points to an existing file" "$PLUGIN_DIR/${HOOKS_REL:-missing}"

# --- Devin events and handler table ---
EVENTS=$(jq -r '.hooks | keys_unsorted | join(" ")' "$DEVIN_HOOKS" 2>/dev/null || echo "")
assert_eq "devin hooks: event set" \
  "SessionStart UserPromptSubmit PostToolUse Stop PreCompact PostCompaction SessionEnd" "$EVENTS"

DEVIN_EXPECTED_TABLE='SessionStart - auto-join.sh
SessionStart - check-inbox.sh --drain
UserPromptSubmit - clear-compacting.sh
UserPromptSubmit - check-inbox.sh
PostToolUse - check-inbox.sh --rate-limited
Stop - check-inbox.sh --stop-hook
PreCompact - pre-compact.sh
PostCompaction - clear-compacting.sh
PostCompaction - check-inbox.sh --mark-post-compact
SessionEnd - close-session.sh'
assert_eq "devin hooks: matchers, scripts, args and order" \
  "$DEVIN_EXPECTED_TABLE" "$(handler_table "$DEVIN_HOOKS")"

EXTRA_KEYS=$(jq -r '[.hooks[][].hooks[] | keys[]] | unique | join(" ")' "$DEVIN_HOOKS" 2>/dev/null || echo "")
assert_eq "devin hooks: handlers carry only type and command" "command type" "$EXTRA_KEYS"

# --- Devin manifest ---
assert_json_field "devin manifest: name" "$DEVIN_MANIFEST" '.name' "session-bridge"
assert_json_field "devin manifest: version matches Claude manifest" "$DEVIN_MANIFEST" '.version' "$WANT_VERSION"
assert_json_field "devin manifest: description matches Codex manifest" "$DEVIN_MANIFEST" \
  '.description' "$(jq -r '.description' "$CODEX_MANIFEST")"
# Exclusive keeps Devin from also loading the other hosts' files under hooks/.
assert_json_field "devin manifest: hooks are exclusive" "$DEVIN_MANIFEST" '.hooks.exclusive == true' "true"
assert_json_field "devin manifest: only the Devin hooks file" "$DEVIN_MANIFEST" \
  '.hooks.paths | tojson' '["hooks/devin-hooks.json"]'

# --- Repo-root marketplace ---
assert_json_field "marketplace: name" "$MARKETPLACE" '.name' "session-bridge"
assert_json_field "marketplace: display name" "$MARKETPLACE" '.interface.displayName' "Session Bridge"
assert_json_field "marketplace: exactly one plugin" "$MARKETPLACE" '.plugins | length' "1"
assert_json_field "marketplace: plugin name" "$MARKETPLACE" '.plugins[0].name' "session-bridge"
assert_json_field "marketplace: source kind" "$MARKETPLACE" '.plugins[0].source.source' "local"
assert_json_field "marketplace: source path" "$MARKETPLACE" '.plugins[0].source.path' "./plugins/session-bridge"
assert_json_field "marketplace: installation policy" "$MARKETPLACE" '.plugins[0].policy.installation' "AVAILABLE"
assert_json_field "marketplace: authentication policy" "$MARKETPLACE" '.plugins[0].policy.authentication' "ON_INSTALL"
assert_json_field "marketplace: category" "$MARKETPLACE" '.plugins[0].category' "Developer Tools"

# --- Every codex and devin hook is a no-op in a non-bridge session ---
# Each command runs exactly as configured, from an empty unrelated directory.
for PAIR in "codex:$CODEX_HOOKS" "devin:$DEVIN_HOOKS"; do
HOST="${PAIR%%:*}"
FILE="${PAIR#*:}"
N=0
while IFS= read -r CMD; do
  [ -n "$CMD" ] || continue
  N=$((N + 1))
  CASE_DIR="$TEST_TMPDIR/case-$HOST-$N"
  mkdir -p "$CASE_DIR/unrelated" "$CASE_DIR/home"
  SHORT="${CMD#*/scripts/}"
  LABEL="$HOST non-bridge #$N ${SHORT/\"/}"

  RC=0
  OUT=$(cd "$CASE_DIR/unrelated" && env -u BRIDGE_SESSION_ID -u BRIDGE_HOST -u PROJECT_DIR -u STALE_CONV_DAYS -u CLAUDE_ENV_FILE \
    HOME="$CASE_DIR/home" CLAUDE_PLUGIN_ROOT="$PLUGIN_DIR" BRIDGE_DIR="$CASE_DIR/bridge" \
    bash -c "$CMD" </dev/null 2>/dev/null) || RC=$?

  assert_eq "$LABEL: exit 0" "0" "$RC"
  case "$SHORT" in
    *check-inbox.sh*--drain*)
      # Codex/Devin drain may also hand the model the script path (one line;
      # codex adds its foreground-standby line after it).
      OUT_OK="$OUT"
      LINE="Bridge scripts: \"$PLUGIN_DIR/scripts\""
      [ "$HOST" = codex ] && LINE="$LINE"$'\n'"Standby (codex): run bash \"$PLUGIN_DIR/scripts/bridge-listen.sh\" <session-id> 280 in the FOREGROUND. If the shell tool returns a running session or process id instead of an exit code, the listener is still running: do not end your turn; immediately wait on that same session with a long yield (e.g. write_stdin with empty input and yield_time_ms 300000, or wait on a yielded exec cell) and repeat until it exits. Never end the turn while the listener runs. When it exits, handle the message (or the timeout), then run it again. If it prints BRIDGE_STATUS=already_running, an earlier listener is still running (Esc does not stop it): wait on the earlier listener's session id if you still have it, otherwise tell the operator; do not end your turn silently."
      if [ "$OUT" = '{"continue": true}' ] || jq -e --arg line "$LINE" \
        '. == {continue: true, suppressOutput: false, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $line}}' \
        <<<"$OUT" > /dev/null 2>&1; then
        OUT_OK=yes
      fi
      assert_eq "$LABEL: stdout bare continue or the script path line" "yes" "$OUT_OK"
      ;;
    *)
      case "$OUT" in
        ""|'{"continue": true}') OUT_OK=yes ;;
        *) OUT_OK="$OUT" ;;
      esac
      assert_eq "$LABEL: stdout empty or bare continue" "yes" "$OUT_OK"
      ;;
  esac
  assert_eq "$LABEL: cwd left empty" "" "$(find "$CASE_DIR/unrelated" -mindepth 1)"
  LEFT=""
  [ -e "$CASE_DIR/bridge" ] && LEFT=$(find "$CASE_DIR/bridge" -mindepth 1)
  assert_eq "$LABEL: bridge dir untouched" "" "$LEFT"
  assert_eq "$LABEL: home left empty" "" "$(find "$CASE_DIR/home" -mindepth 1)"
done < <(commands_of "$FILE")
assert_eq "non-bridge: all 10 $HOST hook commands exercised" "10" "$N"
done

print_results
