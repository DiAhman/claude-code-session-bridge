#!/usr/bin/env bash
# scripts/lib/host-session.sh — Bind a bridge session to the host thread that
# owns it (v0.4.1, Codex and Devin only).
# Sourced only: defines functions, never sets shell options, exits or prints.
#
# Several host threads can share one cwd, and so one .claude/bridge-session:
# the Codex TUI can open an empty thread next to a resumed one, and its
# SessionEnd used to close the session the live thread was using. The hooks'
# stdin JSON carries the host's thread id as session_id; SessionStart records it
# as manifest.hostSessionId and SessionEnd from any other thread is ignored.
#
# Functions:
#   host_session_tracked             → 0 when bridge_host is codex or devin
#                                      (needs lib/host.sh)
#   read_hook_payload                → the hook's stdin, or nothing. Never blocks:
#                                      skips a terminal, gives up after
#                                      BRIDGE_HOOK_STDIN_TIMEOUT seconds (0.5)
#   hook_payload_field <json> <key>  → a string field of the payload, or nothing
#   host_session_bind_reason <manifest> <session-dir> <incoming-id>
#                                    → prints why <incoming-id> may own the
#                                      session and returns 0, else returns 1
#                                      (needs lib/stale-check.sh)

host_session_tracked() {
  case "$(bridge_host)" in
    codex|devin) return 0 ;;
  esac
  return 1
}

read_hook_payload() {
  [ -t 0 ] && return 0
  local P=""
  # read returns non-zero at EOF and on timeout; P holds what arrived either way.
  # Hooks write the payload and close stdin, so this returns at once there.
  IFS= read -r -d '' -t "${BRIDGE_HOOK_STDIN_TIMEOUT:-0.5}" P 2>/dev/null || true
  printf '%s' "$P"
}

hook_payload_field() {
  [ -n "$1" ] || return 0
  jq -r --arg k "$2" 'if type == "object" then (.[$k] // empty | strings) else empty end' \
    <<<"$1" 2>/dev/null || true
}

# Rebind policy: a SessionStart may take the session only when it is unbound
# (legacy manifest), its status is offline/stale/removed, or it is the owner
# itself (resume, compact, clear of the same thread). The is_stale check (dead
# producer, old heartbeat) is a backstop only: hooks self-heal the detached
# heartbeat-daemon, so a crashed owner's session practically never gets there.
# Recovery from a crashed owner is the explicit, operator-confirmed takeover
# (a model-run resume-session.sh on Codex). A side thread that starts while the
# owner is live (a /new thread, a subagent) must not take over, or its
# SessionEnd would close the owner's session.
host_session_bind_reason() {
  local MANIFEST="$1" SESSION_DIR="$2" INCOMING="$3" OWNER STATUS
  OWNER=$(jq -r '.hostSessionId // "" | strings' "$MANIFEST" 2>/dev/null || echo "")
  STATUS=$(jq -r '.status // "" | strings' "$MANIFEST" 2>/dev/null || echo "")
  if [ -z "$OWNER" ]; then
    echo "unbound"
  elif [ "$OWNER" = "$INCOMING" ]; then
    echo "owner"
  else
    case "$STATUS" in
      offline|stale|removed) echo "status=$STATUS" ;;
      *)
        if is_stale "$SESSION_DIR"; then
          echo "heartbeat-stale"
        else
          return 1
        fi
        ;;
    esac
  fi
}
