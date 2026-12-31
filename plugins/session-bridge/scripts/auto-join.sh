#!/usr/bin/env bash
# scripts/auto-join.sh — Automatically rejoin a bridge project on session start.
# Called by the SessionStart hook. Checks for .claude/bridge-role in the
# current project directory. If found, silently rejoins the project with
# the persisted role/specialty/name.
# Outputs JSON for the hook system. Reports join success or failure: as a
# systemMessage on Claude Code (unchanged, literal \n), and as SessionStart
# additionalContext with real newlines on Codex and Devin, where it reaches the model.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/host.sh"
case "$(bridge_host)" in
  codex|devin) N=$'\n' ;;
  *) N='\n' ;;
esac
# notice <text> — print the hook JSON that carries <text>.
notice() {
  case "$(bridge_host)" in
    codex|devin) emit_context SessionStart "$1" ;;
    *) jq -n --arg msg "$1" '{continue: true, suppressOutput: false, systemMessage: $msg}' ;;
  esac
}

PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
BRIDGE_ROLE_FILE="$PROJECT_DIR/.claude/bridge-role"

# No saved config — nothing to do
if [ ! -f "$BRIDGE_ROLE_FILE" ]; then
  echo '{"continue": true}'
  exit 0
fi

command -v jq >/dev/null 2>&1 || { echo '{"continue": true}'; exit 0; }

PROJECT_NAME=$(jq -r '.project // ""' "$BRIDGE_ROLE_FILE" 2>/dev/null)
if [ -z "$PROJECT_NAME" ]; then
  echo '{"continue": true}'
  exit 0
fi

# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"

# Verify project still exists
if [ ! -d "$BRIDGE_DIR/projects/$PROJECT_NAME" ]; then
  ERRMSG="=== BRIDGE AUTO-JOIN FAILED ===${N}Project '${PROJECT_NAME}' no longer exists.${N}Run: /bridge project create ${PROJECT_NAME}${N}=== END BRIDGE ==="
  notice "$ERRMSG"
  exit 0
fi

# Codex/Devin: the hook's stdin names the host thread (session_id).
# resume-session.sh binds the session to it when it has no live owner, so
# another thread's SessionEnd in this cwd cannot close it (lib/host-session.sh).
# Claude Code never reads stdin here.
# shellcheck source=lib/host-session.sh
source "$SCRIPT_DIR/lib/host-session.sh"
HOOK_SESSION_ID=""
if host_session_tracked; then
  HOOK_SESSION_ID=$(hook_payload_field "$(read_hook_payload)" session_id)
fi

# Rejoin — project-join.sh reads role/specialty/name from bridge-role automatically
JOIN_ERR_FILE=$(mktemp /tmp/bridge-join-err.XXXXXX 2>/dev/null || echo "/tmp/bridge-join-err.$$")
SESSION_ID=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_DIR" BRIDGE_HOOK_SESSION_ID="$HOOK_SESSION_ID" \
  BRIDGE_HOOK_INVOKED=1 bash "$SCRIPT_DIR/resume-session.sh" </dev/null 2>"$JOIN_ERR_FILE") || {
  DETAIL=$(head -12 "$JOIN_ERR_FILE" 2>/dev/null || echo "unknown error")
  rm -f "$JOIN_ERR_FILE" 2>/dev/null
  ERRMSG="=== BRIDGE RESUME FAILED ===${N}Could not resume session in project '${PROJECT_NAME}'.${N}Detail: ${DETAIL}${N}Run: /bridge project join ${PROJECT_NAME}${N}=== END BRIDGE ==="
  notice "$ERRMSG"
  exit 0
}
rm -f "$JOIN_ERR_FILE" 2>/dev/null

# Read back the manifest for the status message
ROLE=$(jq -r '.role // "specialist"' "$BRIDGE_ROLE_FILE")
SPECIALTY=$(jq -r '.specialty // ""' "$BRIDGE_ROLE_FILE")
SESSION_NAME=$(jq -r '.name // ""' "$BRIDGE_ROLE_FILE")

# Count active peers
PEER_COUNT=0
for MANIFEST in "$BRIDGE_DIR/projects/$PROJECT_NAME/sessions"/*/manifest.json; do
  [ -f "$MANIFEST" ] || continue
  PEER_COUNT=$((PEER_COUNT + 1))
done
PEER_COUNT=$((PEER_COUNT - 1))  # Exclude self

MSG="=== BRIDGE AUTO-JOINED ===${N}Project: ${PROJECT_NAME}${N}Session: ${SESSION_ID} (${SESSION_NAME})${N}Role: ${ROLE}"
if [ -n "$SPECIALTY" ]; then
  MSG="${MSG}${N}Specialty: ${SPECIALTY}"
fi
if [ "$PEER_COUNT" -gt 0 ]; then
  MSG="${MSG}${N}${PEER_COUNT} peer(s) online"
fi
# KEEP path (Codex only: the takeover in resume-session.sh is Codex-only).
# Another thread owns this session (lib/host-session.sh). A crashed owner leaves
# its heartbeat-daemon running, so the session never looks stale on its own; the
# model cannot tell a crash from a live /new or side thread, so takeover waits
# for the operator.
if [ -n "$HOOK_SESSION_ID" ] && [ "$(bridge_host)" = codex ]; then
  OWNER=$(jq -r '.hostSessionId // "" | strings' \
    "$BRIDGE_DIR/projects/$PROJECT_NAME/sessions/$SESSION_ID/manifest.json" 2>/dev/null || echo "")
  if [ -n "$OWNER" ] && [ "$OWNER" != "$HOOK_SESSION_ID" ]; then
    MSG="${MSG}${N}Bridge session ${SESSION_ID} belongs to another host thread (${OWNER}). If you are a /new or side thread and that thread may still be open, do nothing. Take over only when the operator confirms ${OWNER} has exited or crashed: run bash \"${SCRIPT_DIR}/resume-session.sh\"."
  fi
fi
MSG="${MSG}${N}=== END BRIDGE ==="

notice "$MSG"
