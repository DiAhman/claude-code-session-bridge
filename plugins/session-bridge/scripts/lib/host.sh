#!/usr/bin/env bash
# scripts/lib/host.sh — Agent host detection and host-shaped hook output.
# Sourced only: defines functions, never sets shell options, exits or prints.
#
# Functions:
#   bridge_host                      → claude-code|devin|codex (default claude-code)
#   bridge_host_recorded             → claude-code|devin|codex|unknown (falls back
#                                      to model-shell markers when BRIDGE_HOST is unset)
#   emit_context <event> <text>      → hook JSON that adds <text> to context
#   emit_stop_block <count> <text>   → Stop hook JSON that blocks and delivers <text>
#   emit_summary <event> <text>      → bridge-state summary: bare text on claude-code
#                                      and codex, emit_context <event> on devin
# The emit_* functions return jq's exit status (emit_summary: printf's off Devin).

# $BRIDGE_HOST trimmed and lowercased if it names a known host, else empty.
# tr rather than ${var,,}: macOS ships bash 3.2.
_bridge_host_normalize() {
  local H="${BRIDGE_HOST:-}"
  H="${H#"${H%%[![:space:]]*}"}"
  H="${H%"${H##*[![:space:]]}"}"
  H=$(printf '%s' "$H" | tr '[:upper:]' '[:lower:]')
  case "$H" in
    claude-code|devin|codex) printf '%s' "$H" ;;
  esac
}

bridge_host() {
  local H
  H=$(_bridge_host_normalize)
  echo "${H:-claude-code}"
}

# Host of the model's shell, from variables the host sets there (names only,
# values never read beyond "set"). Hook commands set BRIDGE_HOST; a model that
# runs project-join.sh itself does not. Codex and Devin markers win over
# CLAUDECODE, which leaks into a Codex or Devin launched from Claude Code.
#   codex: CODEX_THREAD_ID   devin: DEVIN_TRACEPARENT or CHISEL_SESSION_DB
#   claude-code: CLAUDECODE=1
_bridge_host_from_markers() {
  if [ -n "${CODEX_THREAD_ID:-}" ]; then
    printf 'codex'
  elif [ -n "${DEVIN_TRACEPARENT:-}" ] || [ -n "${CHISEL_SESSION_DB:-}" ]; then
    printf 'devin'
  elif [ "${CLAUDECODE:-}" = 1 ]; then
    printf 'claude-code'
  fi
}

# For the manifest only. BRIDGE_HOST > shell markers > unknown. bridge_host,
# which selects hook output shapes, does not read the markers.
bridge_host_recorded() {
  local H
  H=$(_bridge_host_normalize)
  [ -n "$H" ] || H=$(_bridge_host_from_markers)
  echo "${H:-unknown}"
}

emit_context() {
  jq -n \
    --arg msg "$2" \
    --arg event "$1" \
    '{continue: true, suppressOutput: false, hookSpecificOutput: {hookEventName: $event, additionalContext: $msg}}'
}

# Claude Code's PreCompact and Codex's SessionStart(compact) take the summary as
# bare stdout; Devin only shows the model hook JSON additionalContext.
emit_summary() {
  case "$(bridge_host)" in
    devin) emit_context "$1" "$2" ;;
    *) printf '%s\n' "$2" ;;
  esac
}

emit_stop_block() {
  local COUNT="$1" TEXT="$2"
  case "$(bridge_host)" in
    codex|devin)
      # Codex rejects the whole output if hookSpecificOutput is present; Devin
      # drops additionalContext on Stop. Only reason reaches the model.
      jq -n --arg reason "$TEXT" '{decision: "block", reason: $reason}'
      ;;
    *)
      jq -n --arg reason "${COUNT} bridge message(s) pending" \
        --arg ctx "$TEXT" \
        '{decision: "block", reason: $reason, hookSpecificOutput: {hookEventName: "Stop", additionalContext: $ctx}}'
      ;;
  esac
}
