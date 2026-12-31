#!/usr/bin/env bash
# scripts/resume-session.sh — Re-bind a Claude Code session to its existing bridge identity.
# Called by auto-join.sh (SessionStart hook target).
# Reads .claude/bridge-role for project context and .claude/bridge-session for prior SID.
# If valid: flips status active, restarts heartbeat-daemon, outputs SID.
# If invalid (session dir gone): emits loud error to stderr, does NOT silently
# create a new SID. Returns nonzero so auto-join.sh surfaces the error.
set -euo pipefail

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"
PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
BRIDGE_SESSION_FILE="$PROJECT_DIR/.claude/bridge-session"
BRIDGE_ROLE_FILE="$PROJECT_DIR/.claude/bridge-role"

if [ ! -f "$BRIDGE_ROLE_FILE" ]; then
  echo "Error: no .claude/bridge-role in $PROJECT_DIR — run /bridge project join first" >&2
  exit 1
fi
if [ ! -f "$BRIDGE_SESSION_FILE" ]; then
  echo "Error: no .claude/bridge-session in $PROJECT_DIR — run /bridge project join first" >&2
  exit 1
fi

PROJECT_NAME=$(jq -r '.project // ""' "$BRIDGE_ROLE_FILE")
SESSION_ID=$(cat "$BRIDGE_SESSION_FILE" 2>/dev/null | head -c 6)

if [ -z "$PROJECT_NAME" ] || [ -z "$SESSION_ID" ]; then
  echo "Error: corrupt .claude/bridge-* files in $PROJECT_DIR" >&2
  exit 1
fi

SESSION_DIR="$BRIDGE_DIR/projects/$PROJECT_NAME/sessions/$SESSION_ID"
MANIFEST="$SESSION_DIR/manifest.json"

if [ ! -d "$SESSION_DIR" ] || [ ! -f "$MANIFEST" ]; then
  cat >&2 <<EOF
=== BRIDGE RESUME FAILED ===
Session $SESSION_ID no longer exists in project $PROJECT_NAME.
This means the session was explicitly removed (/bridge remove)
or destroyed (long-term cleanup).
Run: /bridge project join $PROJECT_NAME
to re-register with a new ID. Existing conversations addressed
to the old ID will need to be re-routed.
=== END BRIDGE ===
EOF
  exit 1
fi

# Update manifest: flip status → active, refresh heartbeat field, apply role updates if changed.
# host is only written when known: a rejoin from the agent's own shell has no
# BRIDGE_HOST and must not overwrite what the SessionStart hook recorded.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/host.sh
source "$SCRIPT_DIR/lib/host.sh"
SAVED_ROLE=$(jq -r '.role // ""' "$BRIDGE_ROLE_FILE")
SAVED_SPEC=$(jq -r '.specialty // ""' "$BRIDGE_ROLE_FILE")
SAVED_NAME=$(jq -r '.name // ""' "$BRIDGE_ROLE_FILE")

# shellcheck source=lib/stale-check.sh
source "$SCRIPT_DIR/lib/stale-check.sh"

# Host thread binding (Codex/Devin, lib/host-session.sh). auto-join.sh passes
# the SessionStart hook's session_id (and BRIDGE_HOOK_INVOKED=1); decide before
# the status flips to active.
HOST_SESSION_BIND=""
if [ -n "${BRIDGE_HOOK_SESSION_ID:-}" ]; then
  # shellcheck source=lib/host-session.sh
  source "$SCRIPT_DIR/lib/host-session.sh"
  _bind_log() {
    echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] ($$ resume-session) $*" >> "$SESSION_DIR/bridge-listen.log" 2>/dev/null || true
  }
  if BIND_REASON=$(host_session_bind_reason "$MANIFEST" "$SESSION_DIR" "$BRIDGE_HOOK_SESSION_ID"); then
    HOST_SESSION_BIND="$BRIDGE_HOOK_SESSION_ID"
    [ "$BIND_REASON" = owner ] || _bind_log "BIND host session $BRIDGE_HOOK_SESSION_ID ($BIND_REASON)"
  else
    _bind_log "KEEP host session owner=$(jq -r '.hostSessionId' "$MANIFEST") incoming=$BRIDGE_HOOK_SESSION_ID"
  fi
elif [ -z "${BRIDGE_HOOK_INVOKED:-}" ] && [ -n "${CODEX_THREAD_ID:-}" ] && [ "$(bridge_host_recorded)" = codex ]; then
  # Explicit takeover: the Codex model ran this script itself (the KEEP notice
  # tells it to when the owning thread is gone). Its thread id is
  # $CODEX_THREAD_ID, as in project-join.sh; bind it unconditionally.
  HOST_SESSION_BIND="$CODEX_THREAD_ID"
  OLD_OWNER=$(jq -r '.hostSessionId // "none" | strings' "$MANIFEST" 2>/dev/null || echo none)
  if [ "$OLD_OWNER" != "$CODEX_THREAD_ID" ]; then
    echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] ($$ resume-session) TAKEOVER old=${OLD_OWNER:-none} new=$CODEX_THREAD_ID" \
      >> "$SESSION_DIR/bridge-listen.log" 2>/dev/null || true
  fi
fi

NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
TMP=$(mktemp "$SESSION_DIR/manifest.XXXXXX")
jq --arg hb "$NOW" \
   --arg hsid "$HOST_SESSION_BIND" \
   --arg status "active" \
   --arg role "$SAVED_ROLE" \
   --arg spec "$SAVED_SPEC" \
   --arg name "$SAVED_NAME" \
   --arg host "$(bridge_host_recorded)" \
   '.lastHeartbeat = $hb | .status = $status | .lifecycle = "normal" | .role = (if $role == "" then .role else $role end) | .specialty = (if $spec == "" then .specialty else $spec end) | .projectName = (if $name == "" then .projectName else $name end) | if $host == "unknown" then . else .host = $host end | if $hsid == "" then . else .hostSessionId = $hsid end' \
   "$MANIFEST" > "$TMP" && mv "$TMP" "$MANIFEST" || { rm -f "$TMP"; exit 1; }

# Restart inbox-watcher if dead (lib/stale-check.sh: anchored liveness check,
# flock, detached relaunch, watcher.pid). Shared with check-inbox.sh's self-heal.
ensure_watcher_alive "$SESSION_DIR" "$SESSION_ID" "$PROJECT_NAME" || true

# Restart heartbeat-daemon if dead. Same lock as check-inbox.sh's self-heal:
# Claude Code runs SessionStart hooks in parallel, so auto-join (→ here) races
# check-inbox.sh --drain, and an unlocked spawn here could add a second daemon.
ensure_producer_alive "$SESSION_DIR" --host-view || true

# Emit the SID for auto-join.sh
echo -n "$SESSION_ID"
