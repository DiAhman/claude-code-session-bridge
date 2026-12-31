#!/usr/bin/env bash
# scripts/check-inbox.sh — Check session inbox for pending messages.
# v3: rate limiting, early exit for non-bridge sessions, project-scoped scanning, Stop hook support.
# v4: --drain mode for SessionStart (#27) — surfaces each pending message
# individually as actionable additionalContext, gated by the same
# EMIT_SUCCESS archival check as Default mode (#28).
# v5: --summary-only emits through emit_summary (--event names the hook for
# Devin). --mark-post-compact (Devin's PostCompaction hook) leaves a marker; the
# next Default or --rate-limited run prepends the bridge summary to its single
# emission and removes the marker once that emission succeeds.
# Usage: check-inbox.sh [--rate-limited] [--summary-only [--event E]] [--stop-hook] [--drain]
#                       [--mark-post-compact] [--stale-conv-days N]
# Env: BRIDGE_DIR (default: ~/.claude/session-bridge), BRIDGE_SESSION_ID, PROJECT_DIR,
#      BRIDGE_HOST (claude-code|devin|codex — shapes the hook output, see lib/host.sh)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NL=$'\n'  # line break for the injected bridge text; message content is never escape-expanded
source "$SCRIPT_DIR/lib/host.sh"
# shellcheck source=lib/stale-check.sh
source "$SCRIPT_DIR/lib/stale-check.sh"
# Codex and Devin leave CLAUDE_PLUGIN_ROOT unset in the model's shell, so their
# --drain and summary blocks carry the resolved path for the skills to use.
# --drain sends the line on its own when it has nothing else to say.
SCRIPT_PATH_LINE=""
# Codex also gets its standby launch: its TUI does not wake the model when a
# background terminal exits, so a backgrounded listener would deliver unseen.
# exec_command yields after at most 30 s and hands back a session id while the
# command runs; the model must keep polling that session (an empty write_stdin
# waits up to 300 s) rather than end its turn. A 280 s listener timeout fits
# inside one such wait (v0.4.1). Esc leaves the listener running as a
# background terminal; a later launch then gets already_running, and its PID
# lives in another sandbox PID namespace, so no --stop-existing is offered.
case "$(bridge_host)" in
  codex) SCRIPT_PATH_LINE="${NL}Bridge scripts: \"${SCRIPT_DIR}\"${NL}Standby (codex): run bash \"${SCRIPT_DIR}/bridge-listen.sh\" <session-id> 280 in the FOREGROUND. If the shell tool returns a running session or process id instead of an exit code, the listener is still running: do not end your turn; immediately wait on that same session with a long yield (e.g. write_stdin with empty input and yield_time_ms 300000, or wait on a yielded exec cell) and repeat until it exits. Never end the turn while the listener runs. When it exits, handle the message (or the timeout), then run it again. If it prints BRIDGE_STATUS=already_running, an earlier listener is still running (Esc does not stop it): wait on the earlier listener's session id if you still have it, otherwise tell the operator; do not end your turn silently." ;;
  devin) SCRIPT_PATH_LINE="${NL}Bridge scripts: \"${SCRIPT_DIR}\"" ;;
esac

# --- 1. Parse flags ---
RATE_LIMITED=false
SUMMARY_ONLY=false
STOP_HOOK=false
DRAIN=false
STOP_COUNTER=0
STOP_COUNTER_FILE=""
STALE_CONV_DAYS_ARG=""
SUMMARY_EVENT="PreCompact"
MARK_POST_COMPACT=false
EVENT_ARG_REJECTED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rate-limited) RATE_LIMITED=true; shift ;;
    --summary-only) SUMMARY_ONLY=true; shift ;;
    --stop-hook) STOP_HOOK=true; shift ;;
    --drain) DRAIN=true; shift ;;
    --mark-post-compact) MARK_POST_COMPACT=true; shift ;;
    --event)
      # A missing or flag-like value keeps the default, so `--event --summary-only`
      # can't swallow the next flag. Logged once the log file is known.
      shift
      if [ $# -gt 0 ] && [ -n "$1" ] && [ "${1#--}" = "$1" ]; then
        SUMMARY_EVENT="$1"; shift
      else
        EVENT_ARG_REJECTED="${1:-<missing>}"
      fi
      ;;
    --stale-conv-days) STALE_CONV_DAYS_ARG="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done

# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"

# Restore claimed files on output failure — prevents message loss when jq crashes
_restore_claimed_files() {
  for F in $FILES_TO_DELETE; do
    [ -f "$F" ] || continue
    ORIG_NAME=$(basename "$F" | sed 's/^\.claimed_//')
    INBOX_DIR=$(dirname "$F")
    mv "$F" "$INBOX_DIR/$ORIG_NAME" 2>/dev/null || true
  done
}

# Archive a claimed file into <inbox>/.delivered/<msg-id>.json so it can be
# audited for 24h before cleanup prunes it. Falls back to rm -f if the move
# fails for any reason (full disk, permissions) — better to lose audit than
# leak claimed-but-undeleted files into the next listener's recovery sweep.
_archive_claimed() {
  local F="$1"
  [ -f "$F" ] || return 0
  local INBOX_DIR ORIG_NAME ARCHIVE_DIR
  INBOX_DIR=$(dirname "$F")
  ARCHIVE_DIR="$INBOX_DIR/.delivered"
  ORIG_NAME=$(basename "$F" | sed 's/^\.claimed_//')
  mkdir -p "$ARCHIVE_DIR" 2>/dev/null
  if ! mv "$F" "$ARCHIVE_DIR/$ORIG_NAME" 2>/dev/null; then
    rm -f "$F" 2>/dev/null || true
  fi
}

# Sweep any status:"read" files from the inbox into .delivered/ silently.
# Defensive fix for #29: a pre-v0.2.17 cached check-inbox.sh briefly in
# effect on the running plextura orchestrator (2026-07-17 through
# 2026-07-29 per the Local Plugin Cache Quirk) rewrote each incoming
# message with .status = "read" instead of archiving. Those files sit
# in inbox/ forever because current scan filters reject anything not
# status:"pending". This sweep silently moves them (no re-injection —
# the model already saw them when the old code injected them).
#
# NOTE: this function is intentionally duplicated verbatim in
# bridge-listen.sh (see that file for the rationale) — do not refactor
# into a shared lib; keep both copies in sync if the logic ever changes.
_sweep_stale_read() {
  local INBOX="$1"
  [ -d "$INBOX" ] || return 0
  local F STATUS SWEPT=0 ARCHIVE_DIR="$INBOX/.delivered"
  for F in "$INBOX"/*.json; do
    [ -f "$F" ] || continue
    STATUS=$(jq -r '.status // ""' "$F" 2>/dev/null || echo "")
    [ "$STATUS" = "read" ] || continue
    mkdir -p "$ARCHIVE_DIR" 2>/dev/null
    if mv "$F" "$ARCHIVE_DIR/$(basename "$F")" 2>/dev/null; then
      SWEPT=$((SWEPT + 1))
    fi
  done
  [ "$SWEPT" -gt 0 ] && _log "SWEEP stale-read count=$SWEPT inbox=$INBOX"
  return 0
}

# --- Logging (shared bridge-listen.log) ---
# Set after MY_INBOX is resolved; calls before that point are no-ops.
_LOG_FILE=""
_log() {
  [ -z "$_LOG_FILE" ] && return 0
  local TS
  TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  echo "[$TS] ($$ check-inbox) $*" >> "$_LOG_FILE" 2>/dev/null || true
}

# "Nothing to deliver" output. On a codex/devin --drain it is the only way a new
# session learns the script path (nothing else from SessionStart reaches the
# model). Writes nothing.
_emit_nothing_pending() {
  local OUT
  if [ "$DRAIN" = true ] && [ -n "$SCRIPT_PATH_LINE" ] \
    && OUT=$(emit_context SessionStart "${SCRIPT_PATH_LINE#"$NL"}"); then
    printf '%s\n' "$OUT"
  else
    echo '{"continue": true}'
  fi
}

# --- 2. Early exit for non-bridge sessions ---
# If neither BRIDGE_SESSION_ID env nor .claude/bridge-session file exists, this
# session has no bridge registration. Exit immediately with zero cost.
if [ -z "${BRIDGE_SESSION_ID:-}" ] && [ ! -f "${PROJECT_DIR:-.}/.claude/bridge-session" ]; then
  [ "$STOP_HOOK" = true ] && exit 0  # Stop hook: silent exit (no JSON)
  [ "$MARK_POST_COMPACT" = true ] && exit 0  # marker request: silent no-op
  _emit_nothing_pending
  exit 0
fi

# --- 3. Resolve this session's ID and inbox path ---
MY_SESSION_ID="${BRIDGE_SESSION_ID:-$(cat "${PROJECT_DIR:-.}/.claude/bridge-session" 2>/dev/null || echo "")}"
MY_INBOX=""
MY_PROJECT_ID=""
SESSIONS_DIR=""

# Check project-scoped sessions first
if [ -n "$MY_SESSION_ID" ]; then
  for PM in "$BRIDGE_DIR"/projects/*/sessions/"$MY_SESSION_ID"/manifest.json; do
    [ -f "$PM" ] || continue
    MY_PROJECT_ID=$(jq -r '.projectId' "$PM")
    MY_INBOX="$BRIDGE_DIR/projects/$MY_PROJECT_ID/sessions/$MY_SESSION_ID/inbox"
    SESSIONS_DIR="$BRIDGE_DIR/projects/$MY_PROJECT_ID/sessions"
    break
  done
fi

# Fall back to legacy flat sessions directory
if [ -z "$MY_INBOX" ] && [ -n "$MY_SESSION_ID" ]; then
  MY_INBOX="$BRIDGE_DIR/sessions/$MY_SESSION_ID/inbox"
  SESSIONS_DIR="$BRIDGE_DIR/sessions"
fi

# If we still can't resolve an inbox, exit cleanly
if [ -z "$MY_INBOX" ] || [ ! -d "$MY_INBOX" ]; then
  # For legacy mode without project: scan all sessions (backward compat)
  if [ -z "$MY_PROJECT_ID" ] && [ -d "$BRIDGE_DIR/sessions" ]; then
    SESSIONS_DIR="$BRIDGE_DIR/sessions"
  else
    [ "$STOP_HOOK" = true ] && exit 0  # Stop hook: silent exit
    [ "$MARK_POST_COMPACT" = true ] && exit 0  # marker request: silent no-op
    _emit_nothing_pending
    exit 0
  fi
fi

# Resolve log file location once we know which session/inbox we belong to
if [ -n "$MY_INBOX" ] && [ -d "$(dirname "$MY_INBOX")" ]; then
  _LOG_FILE="$(dirname "$MY_INBOX")/bridge-listen.log"
fi
[ -n "$EVENT_ARG_REJECTED" ] && _log "WARN --event value rejected ($EVENT_ARG_REJECTED); using $SUMMARY_EVENT"

# --- Post-compaction marker (Devin) ---
# Devin shows the model neither PreCompact stdout nor PostCompaction
# additionalContext, and fires no SessionStart after /compact. Its
# PostCompaction hook runs --mark-post-compact instead; the next Default or
# --rate-limited run (UserPromptSubmit / PostToolUse, whose additionalContext
# does reach the model) delivers the summary. Host-neutral: only Devin's hooks
# file calls --mark-post-compact. Stop and --drain ignore the marker.
POST_COMPACT_MARKER=""
[ -n "$MY_SESSION_ID" ] && POST_COMPACT_MARKER="$BRIDGE_DIR/.post_compact_pending_${MY_SESSION_ID}"
if [ "$MARK_POST_COMPACT" = true ]; then
  if [ -n "$POST_COMPACT_MARKER" ] && [ -d "$BRIDGE_DIR" ]; then
    MARK_TMP=""
    if MARK_TMP=$(mktemp "${POST_COMPACT_MARKER}.XXXXXX" 2>/dev/null) \
      && date -u +"%Y-%m-%dT%H:%M:%SZ" > "$MARK_TMP" \
      && mv "$MARK_TMP" "$POST_COMPACT_MARKER" 2>/dev/null; then
      _log "MARK post-compact session=$MY_SESSION_ID"
    else
      [ -n "$MARK_TMP" ] && rm -f "$MARK_TMP" 2>/dev/null
    fi
  fi
  exit 0
fi
# Default and --rate-limited claim the marker by rename, so concurrent hooks
# can't both emit the summary and a compaction that lands mid-emit leaves a
# fresh marker for the next call. The EXIT trap hands an unconsumed claim back.
POST_COMPACT=false
POST_COMPACT_CLAIMED=""
# Put a claimed marker back unless a newer marker appeared meanwhile.
_release_post_compact_claim() {
  local C="$1"
  [ -n "$C" ] && [ -f "$C" ] || return 0
  if [ -e "$POST_COMPACT_MARKER" ]; then
    rm -f "$C" 2>/dev/null || true
  else
    mv "$C" "$POST_COMPACT_MARKER" 2>/dev/null || true
  fi
  return 0
}
if [ "$SUMMARY_ONLY" = false ] && [ "$STOP_HOOK" = false ] && [ "$DRAIN" = false ] \
  && [ -n "$POST_COMPACT_MARKER" ]; then
  # Hand back claims left by hooks that died before their EXIT trap ran.
  for STALE_CLAIM in "$POST_COMPACT_MARKER".claimed.*; do
    [ -f "$STALE_CLAIM" ] || continue
    CLAIM_PID="${STALE_CLAIM##*.claimed.}"
    case "$CLAIM_PID" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$CLAIM_PID" 2>/dev/null && continue
    _release_post_compact_claim "$STALE_CLAIM"
  done
  if [ -f "$POST_COMPACT_MARKER" ] \
    && mv "$POST_COMPACT_MARKER" "$POST_COMPACT_MARKER.claimed.$$" 2>/dev/null; then
    POST_COMPACT=true
    POST_COMPACT_CLAIMED="$POST_COMPACT_MARKER.claimed.$$"
    trap '_release_post_compact_claim "$POST_COMPACT_CLAIMED"' EXIT
  fi
fi

# --- Reset stop counter on UserPromptSubmit (default mode, no flags) ---
# When the user sends input, reset the safety counter. This signals the user
# is engaged, so any Stop hook loop is not runaway.
if [ "$RATE_LIMITED" = false ] && [ "$SUMMARY_ONLY" = false ] && [ "$STOP_HOOK" = false ] && [ "$DRAIN" = false ] && [ -n "$MY_SESSION_ID" ]; then
  STOP_COUNTER_FILE="$BRIDGE_DIR/.stop_counter_${MY_SESSION_ID}"
  [ -f "$STOP_COUNTER_FILE" ] && echo "0" > "$STOP_COUNTER_FILE"
fi

# --- 4. Rate limiting (only with --rate-limited flag) ---
if [ "$RATE_LIMITED" = true ] && [ -n "$MY_SESSION_ID" ]; then
  # Per-session rate limit file (not global — prevents cross-session throttling)
  LAST_CHECK_FILE="$BRIDGE_DIR/.last_inbox_check_${MY_SESSION_ID}"
  NOW_EPOCH=$(date +%s)
  LAST=$(cat "$LAST_CHECK_FILE" 2>/dev/null || echo 0)
  # A pending post-compaction summary bypasses the throttle for this one call.
  if [ $((NOW_EPOCH - LAST)) -lt 5 ] && [ "$POST_COMPACT" = false ]; then
    # Check for critical urgency messages (fast grep, no jq)
    # Handle both compact ("urgency":"critical") and pretty-printed ("urgency": "critical") JSON
    if [ -d "$MY_INBOX" ]; then
      HAS_CRITICAL=$(find "$MY_INBOX" -name "*.json" -newer "$LAST_CHECK_FILE" \
        -exec grep -l '"urgency":[[:space:]]*"critical"' {} \; 2>/dev/null | head -1 || true)
    else
      HAS_CRITICAL=""
    fi
    if [ -z "$HAS_CRITICAL" ]; then
      echo '{"continue": true}'
      exit 0
    fi
  fi
  echo "$NOW_EPOCH" > "$LAST_CHECK_FILE"
fi

# --- 4a. Producer self-heal (Default, --rate-limited, --drain) ---
# Hooks run outside any sandbox. A join that the model ran inside one (Codex)
# loses its heartbeat-daemon and inbox-watcher when the command's PID namespace
# ends, so the hook relaunches them. Best-effort: output discarded, errors
# ignored, active/stale project sessions only. Not Stop or --summary-only.
# Heartbeat on every host; the watcher only on Codex, the one host whose joins
# lose it. Needs flock: without it concurrent hooks could spawn duplicates.
if [ "$STOP_HOOK" = false ] && [ "$SUMMARY_ONLY" = false ] \
  && [ -n "$MY_PROJECT_ID" ] && [ -n "$MY_SESSION_ID" ] \
  && command -v flock >/dev/null 2>&1; then
  _HEAL_DIR="$BRIDGE_DIR/projects/$MY_PROJECT_ID/sessions/$MY_SESSION_ID"
  case "$(jq -r '.status // ""' "$_HEAL_DIR/manifest.json" 2>/dev/null || true)" in
    active|stale)
      ( ensure_producer_alive "$_HEAL_DIR" --host-view || true
        if [ "$(bridge_host)" = codex ]; then
          ensure_watcher_alive "$_HEAL_DIR" "$MY_SESSION_ID" "$MY_PROJECT_ID" --host-view || true
        fi
      ) </dev/null >/dev/null 2>&1 || true
      ;;
  esac
fi

# --- 4b. Stop hook safety counter (prevents infinite block loops) ---
if [ "$STOP_HOOK" = true ] && [ -n "$MY_SESSION_ID" ]; then
  STOP_COUNTER_FILE="$BRIDGE_DIR/.stop_counter_${MY_SESSION_ID}"
  STOP_COUNTER=$(cat "$STOP_COUNTER_FILE" 2>/dev/null || echo 0)
  [[ "$STOP_COUNTER" =~ ^[0-9]+$ ]] || STOP_COUNTER=0  # Validate integer (empty/corrupt → 0)
  if [ "$STOP_COUNTER" -ge 10 ]; then
    # Safety cap reached — allow stop, reset counter. Messages stay pending
    # and will be picked up by PostToolUse or UserPromptSubmit hooks.
    echo "0" > "$STOP_COUNTER_FILE"
    exit 0
  fi
fi

NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# --- 5. Bridge-state summary ---
# Sets SUMMARY to the bridge-state text, or to "" when legacy mode finds no
# sessions. Used by --summary-only and by the post-compaction marker path.
_build_bridge_summary() {
  SUMMARY=""
  local SESSION_INFO="" NOW_EPOCH STALE_THRESHOLD=3600  # 1 hour
  local MANIFEST SID SNAME SROLE SSTATUS SESSION_PATH HB_STR HB_EPOCH
  local CONV_DAYS CONV_CUTOFF_EPOCH CONV_INFO CONV_DIR CONV_FILE CSTATUS LAST_ACTIVITY LAST_EPOCH CID CTOPIC
  NOW_EPOCH=$(date +%s)

  if [ -n "$MY_PROJECT_ID" ]; then
    # Project-scoped: include project context, conversations, peers
    for MANIFEST in "$SESSIONS_DIR"/*/manifest.json; do
      [ -f "$MANIFEST" ] || continue
      # Unparseable (e.g. half-written) files are skipped: the summary must
      # never abort the hook, or it would block message delivery.
      SID=$(jq -r '.sessionId' "$MANIFEST" 2>/dev/null) || continue
      SNAME=$(jq -r '.projectName' "$MANIFEST" 2>/dev/null) || continue
      SROLE=$(jq -r '.role // "unknown"' "$MANIFEST" 2>/dev/null) || continue
      # Check heartbeat freshness — skip sessions stale for over 1 hour
      # Prefer heartbeat file (written by heartbeat-daemon); fall back to manifest.lastHeartbeat for legacy.
      SESSION_PATH="$(dirname "$MANIFEST")"
      HB_STR=""
      if [ -f "$SESSION_PATH/heartbeat" ]; then
        HB_STR=$(head -1 "$SESSION_PATH/heartbeat" 2>/dev/null || echo "")
      fi
      if [ -z "$HB_STR" ]; then
        HB_STR=$(jq -r '.lastHeartbeat // ""' "$MANIFEST" 2>/dev/null) || continue
      fi
      if [ -n "$HB_STR" ] && [ "$HB_STR" != "null" ]; then
        HB_EPOCH=$(date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$HB_STR" +%s 2>/dev/null || date -u -d "$HB_STR" +%s 2>/dev/null || echo 0)
        # Reject invalid epochs (before 2020-01-01) — prevents malformed timestamps from hiding sessions
        if [ "$HB_EPOCH" -lt 1577836800 ]; then
          continue  # Invalid epoch — skip session
        fi
        if [ $((NOW_EPOCH - HB_EPOCH)) -gt "$STALE_THRESHOLD" ]; then
          continue  # Skip stale session
        fi
      fi
      SSTATUS=$(jq -r '.status // "unknown"' "$MANIFEST" 2>/dev/null) || continue
      SESSION_INFO="${SESSION_INFO}${NL}- ${SNAME} (${SID}) [${SROLE}, ${SSTATUS}]"
    done

    # --- Stale-conversation filter (v0.3.3 — PreCompact bloat, v0.3.2 ledger) ---
    # --summary-only enumerates every non-resolved conversation; on long-lived
    # projects (field-observed: 1,205 conversation files, 343 "waiting") this
    # dominates the injected PreCompact context. Skip conversations whose
    # activity timestamp is older than STALE_CONV_DAYS days. 0 disables the
    # filter entirely (full-history summaries / debug escape hatch).
    CONV_DAYS="${STALE_CONV_DAYS_ARG:-${STALE_CONV_DAYS:-30}}"
    CONV_CUTOFF_EPOCH=0
    if [ "$CONV_DAYS" -gt 0 ] 2>/dev/null; then
      CONV_CUTOFF_EPOCH=$(( $(date -u +%s) - CONV_DAYS * 86400 ))
    fi

    # Active conversations
    CONV_INFO=""
    CONV_DIR="$BRIDGE_DIR/projects/$MY_PROJECT_ID/conversations"
    if [ -d "$CONV_DIR" ]; then
      for CONV_FILE in "$CONV_DIR"/conv-*.json; do
        [ -f "$CONV_FILE" ] || continue
        CSTATUS=$(jq -r '.status' "$CONV_FILE" 2>/dev/null) || continue
        [ "$CSTATUS" = "resolved" ] && continue
        if [ "$CONV_CUTOFF_EPOCH" -gt 0 ]; then
          # .lastActivity doesn't exist in the schema yet — fall back to
          # .createdAt (always present), then epoch-0 as the safe default for
          # anything malformed (buckets it into "stale", per global constraints).
          LAST_ACTIVITY=$(jq -r '.lastActivity // .createdAt // "1970-01-01T00:00:00Z"' "$CONV_FILE" 2>/dev/null) || continue
          LAST_EPOCH=$(date -u -d "$LAST_ACTIVITY" +%s 2>/dev/null || date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$LAST_ACTIVITY" +%s 2>/dev/null || echo 0)
          [ "$LAST_EPOCH" -lt "$CONV_CUTOFF_EPOCH" ] && continue
        fi
        CID=$(jq -r '.conversationId' "$CONV_FILE" 2>/dev/null) || continue
        CTOPIC=$(jq -r '.topic' "$CONV_FILE" 2>/dev/null) || continue
        CONV_INFO="${CONV_INFO}${NL}- ${CID}: ${CTOPIC} [${CSTATUS}]"
      done
    fi

    SUMMARY="=== CLAUDE BRIDGE STATE ===${NL}Project: ${MY_PROJECT_ID}${NL}Session: ${MY_SESSION_ID}${NL}Active sessions:${SESSION_INFO}"
    if [ -n "$CONV_INFO" ]; then
      SUMMARY="${SUMMARY}${NL}${NL}Active conversations:${CONV_INFO}"
    fi
    SUMMARY="${SUMMARY}${NL}${NL}To send messages, use Bash: bash \"${SCRIPT_DIR}/send-message.sh\" <peer-id> <type> \"<content>\" [in-reply-to]${SCRIPT_PATH_LINE}${NL}=== END BRIDGE ==="
  else
    # Legacy: scan all sessions
    for MANIFEST in "$SESSIONS_DIR"/*/manifest.json; do
      [ -f "$MANIFEST" ] || continue
      SID=$(jq -r '.sessionId' "$MANIFEST" 2>/dev/null) || continue
      SNAME=$(jq -r '.projectName' "$MANIFEST" 2>/dev/null) || continue
      SESSION_INFO="${SESSION_INFO}${NL}- ${SNAME} (${SID})"
    done

    if [ -n "$SESSION_INFO" ]; then
      SUMMARY="=== CLAUDE BRIDGE STATE ===${NL}Active sessions:${SESSION_INFO}${NL}${NL}To send messages, use Bash: bash \"${SCRIPT_DIR}/send-message.sh\" <peer-id> <type> \"<content>\" [in-reply-to]${SCRIPT_PATH_LINE}${NL}=== END BRIDGE ==="
    fi
  fi
  return 0
}

# --- 5b. Summary-only mode ---
if [ "$SUMMARY_ONLY" = true ]; then
  _build_bridge_summary
  if [ -z "$SUMMARY" ]; then
    echo '{"continue": true}'
    exit 0
  fi

  # NOTE (updated 2026-08-05 for v0.3.4): PreCompact's hook executor uses
  # raw stdout as literal "compaction instructions" and never parses
  # hookSpecificOutput or reads .systemMessage (verified via decompiled
  # Claude Code v2.1.211 during v0.3.3 Task 1). The prior JSON envelope
  # emission reached the model AS instructions ({"continue":true,...})
  # instead of the summary reaching as context. emit_summary prints bare
  # text on claude-code and codex; on devin it wraps it for --event.
  if ! emit_summary "$SUMMARY_EVENT" "$SUMMARY"; then
    _log "FAIL mode=summary-only event=$SUMMARY_EVENT reason=emit-failed"
  fi
  exit 0
fi

# --- 5c. Post-compaction summary (marker set by --mark-post-compact) ---
# Built before any message is claimed, so a failure here can't strand claims.
# Called in an `if` so nothing in it can abort delivery under set -e; the
# summary is only an extra, never a precondition for the messages.
if [ "$POST_COMPACT" = true ]; then
  if ! _build_bridge_summary; then
    SUMMARY=""
  fi
  if [ -z "$SUMMARY" ]; then
    # Nothing to re-inject (legacy mode, no sessions): drop the claimed marker.
    _log "SKIP post-compact summary empty"
    rm -f "$POST_COMPACT_CLAIMED" 2>/dev/null || true
    POST_COMPACT=false
  fi
fi

# --- 6. Normal mode: scan for pending inbox messages ---
ALL_MESSAGES=""
TOTAL_COUNT=0
FILES_TO_DELETE=""  # Deferred deletion — delete AFTER output to prevent message loss on process death

if [ -n "$MY_PROJECT_ID" ]; then
  # Project-scoped: only scan this session's own inbox
  INBOX="$MY_INBOX"
  if [ -d "$INBOX" ]; then
    SESSION_NAME="unknown"
    MANIFEST="$SESSIONS_DIR/$MY_SESSION_ID/manifest.json"
    if [ -f "$MANIFEST" ]; then
      SESSION_NAME=$(jq -r '.projectName // "unknown"' "$MANIFEST")
    fi

    # Sweep status:"read" fossils out FIRST (#29) — before orphan recovery,
    # so downstream logic (and the pending-guard in bridge-listen.sh) only
    # ever sees genuine state.
    _sweep_stale_read "$INBOX"

    # Recover orphaned .claimed_ files from killed processes
    # Only recover files older than 30 seconds to avoid racing with active processors
    CLAIM_NOW=$(date +%s)
    for CLAIMED in "$INBOX"/.claimed_*.json; do
      [ -f "$CLAIMED" ] || continue
      CLAIM_MTIME=$(stat -c %Y "$CLAIMED" 2>/dev/null || stat -f %m "$CLAIMED" 2>/dev/null || echo "$CLAIM_NOW")
      [ $((CLAIM_NOW - CLAIM_MTIME)) -lt 30 ] && continue  # Skip recent — probably still being processed
      ORIG_NAME=$(basename "$CLAIMED" | sed 's/^\.claimed_//')
      mv "$CLAIMED" "$INBOX/$ORIG_NAME" 2>/dev/null || true
    done

    for MSG_FILE in "$INBOX"/*.json; do
      [ -f "$MSG_FILE" ] || continue
      STATUS=$(jq -r '.status' "$MSG_FILE" 2>/dev/null) || continue
      [ "$STATUS" = "pending" ] || continue

      # Claim the message atomically — rename prevents double delivery from concurrent hooks
      MSG_BASENAME=$(basename "$MSG_FILE")
      CLAIMED_FILE="$INBOX/.claimed_${MSG_BASENAME}"
      mv "$MSG_FILE" "$CLAIMED_FILE" 2>/dev/null || continue  # Another process got it
      _log "CLAIM id=$(jq -r .id "$CLAIMED_FILE" 2>/dev/null) type=$(jq -r .type "$CLAIMED_FILE" 2>/dev/null) from=$(jq -r .from "$CLAIMED_FILE" 2>/dev/null)"

      MSG_ID=$(jq -r '.id' "$CLAIMED_FILE")
      FROM_ID=$(jq -r '.from' "$CLAIMED_FILE")
      TO_ID=$(jq -r '.to' "$CLAIMED_FILE")
      MSG_TYPE=$(jq -r '.type' "$CLAIMED_FILE")
      CONTENT=$(jq -r '.content' "$CLAIMED_FILE")
      FROM_PROJECT=$(jq -r '.metadata.fromProject // "unknown"' "$CLAIMED_FILE")
      IN_REPLY_TO=$(jq -r '.inReplyTo // ""' "$CLAIMED_FILE")
      CONV_ID=$(jq -r '.conversationId // ""' "$CLAIMED_FILE")
      MSG_URGENCY=$(jq -r '.metadata.urgency // "normal"' "$CLAIMED_FILE")

      TO_NAME="$SESSION_NAME"

      ALL_MESSAGES="${ALL_MESSAGES}${NL}--- Message for '${TO_NAME}' (${TO_ID}) from '${FROM_PROJECT}' (${FROM_ID}) [${MSG_TYPE}] ---"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}Message ID: ${MSG_ID}"
      if [ -n "$CONV_ID" ] && [ "$CONV_ID" != "null" ]; then
        ALL_MESSAGES="${ALL_MESSAGES}${NL}Conversation: ${CONV_ID}"
      fi
      if [ -n "$IN_REPLY_TO" ] && [ "$IN_REPLY_TO" != "null" ]; then
        ALL_MESSAGES="${ALL_MESSAGES}${NL}In reply to: ${IN_REPLY_TO}"
      fi
      if [ "$MSG_URGENCY" != "normal" ]; then
        ALL_MESSAGES="${ALL_MESSAGES}${NL}Urgency: ${MSG_URGENCY}"
      fi
      ALL_MESSAGES="${ALL_MESSAGES}${NL}Content: ${CONTENT}"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}"
      # ping, routing-query, session-ended and recipient-stale carry no
      # conversation: a bare trailing --conversation would make the command fail.
      RESPOND_CONV=""
      if [ -n "$CONV_ID" ] && [ "$CONV_ID" != "null" ]; then
        RESPOND_CONV=" --conversation ${CONV_ID}"
      fi
      ALL_MESSAGES="${ALL_MESSAGES}${NL}To respond: BRIDGE_SESSION_ID=${TO_ID} bash \"${SCRIPT_DIR}/send-message.sh\" ${FROM_ID} response \"Your answer\" --reply-to ${MSG_ID}${RESPOND_CONV}"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}"

      # Defer deletion — will delete AFTER output is written to stdout
      FILES_TO_DELETE="${FILES_TO_DELETE} ${CLAIMED_FILE}"

      TOTAL_COUNT=$((TOTAL_COUNT + 1))
    done
  fi
else
  # Legacy mode: scan ALL sessions for pending inbox messages
  for SESSION_DIR in "$SESSIONS_DIR"/*/; do
    [ -d "$SESSION_DIR" ] || continue
    INBOX="$SESSION_DIR/inbox"
    [ -d "$INBOX" ] || continue

    SESSION_ID=$(basename "$SESSION_DIR")

    # Only scan our own inbox in legacy mode
    if [ -n "$MY_SESSION_ID" ] && [ "$SESSION_ID" != "$MY_SESSION_ID" ]; then
      continue
    fi

    SESSION_NAME="unknown"
    MANIFEST="$SESSION_DIR/manifest.json"
    if [ -f "$MANIFEST" ]; then
      SESSION_NAME=$(jq -r '.projectName // "unknown"' "$MANIFEST")
    fi

    # Sweep status:"read" fossils out FIRST (#29) — see rationale above.
    _sweep_stale_read "$INBOX"

    # Recover orphaned .claimed_ files older than 30 seconds
    CLAIM_NOW=$(date +%s)
    for CLAIMED in "$INBOX"/.claimed_*.json; do
      [ -f "$CLAIMED" ] || continue
      CLAIM_MTIME=$(stat -c %Y "$CLAIMED" 2>/dev/null || stat -f %m "$CLAIMED" 2>/dev/null || echo "$CLAIM_NOW")
      [ $((CLAIM_NOW - CLAIM_MTIME)) -lt 30 ] && continue
      ORIG_NAME=$(basename "$CLAIMED" | sed 's/^\.claimed_//')
      mv "$CLAIMED" "$INBOX/$ORIG_NAME" 2>/dev/null || true
    done

    for MSG_FILE in "$INBOX"/*.json; do
      [ -f "$MSG_FILE" ] || continue
      STATUS=$(jq -r '.status' "$MSG_FILE" 2>/dev/null) || continue
      [ "$STATUS" = "pending" ] || continue

      MSG_ID=$(jq -r '.id' "$MSG_FILE")
      FROM_ID=$(jq -r '.from' "$MSG_FILE")
      TO_ID=$(jq -r '.to' "$MSG_FILE")

      # Skip messages not addressed to this session
      if [ "$TO_ID" != "$SESSION_ID" ]; then
        continue
      fi

      # Claim atomically
      MSG_BASENAME=$(basename "$MSG_FILE")
      CLAIMED_FILE="$INBOX/.claimed_${MSG_BASENAME}"
      mv "$MSG_FILE" "$CLAIMED_FILE" 2>/dev/null || continue
      _log "CLAIM id=$(jq -r .id "$CLAIMED_FILE" 2>/dev/null) type=$(jq -r .type "$CLAIMED_FILE" 2>/dev/null) from=$(jq -r .from "$CLAIMED_FILE" 2>/dev/null)"

      MSG_TYPE=$(jq -r '.type' "$CLAIMED_FILE")
      CONTENT=$(jq -r '.content' "$CLAIMED_FILE")
      FROM_PROJECT=$(jq -r '.metadata.fromProject // "unknown"' "$CLAIMED_FILE")
      IN_REPLY_TO=$(jq -r '.inReplyTo // ""' "$CLAIMED_FILE")

      TO_NAME="$SESSION_NAME"

      ALL_MESSAGES="${ALL_MESSAGES}${NL}--- Message for '${TO_NAME}' (${TO_ID}) from '${FROM_PROJECT}' (${FROM_ID}) [${MSG_TYPE}] ---"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}Message ID: ${MSG_ID}"
      if [ -n "$IN_REPLY_TO" ] && [ "$IN_REPLY_TO" != "null" ]; then
        ALL_MESSAGES="${ALL_MESSAGES}${NL}In reply to: ${IN_REPLY_TO}"
      fi
      ALL_MESSAGES="${ALL_MESSAGES}${NL}Content: ${CONTENT}"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}To respond: BRIDGE_SESSION_ID=${TO_ID} bash \"${SCRIPT_DIR}/send-message.sh\" ${FROM_ID} response \"Your answer\" ${MSG_ID}"
      ALL_MESSAGES="${ALL_MESSAGES}${NL}"

      # Defer deletion — will delete AFTER output is written
      FILES_TO_DELETE="${FILES_TO_DELETE} ${CLAIMED_FILE}"

      TOTAL_COUNT=$((TOTAL_COUNT + 1))
    done
  done
fi

if [ "$TOTAL_COUNT" -eq 0 ]; then
  if [ "$STOP_HOOK" = true ]; then
    # No messages — allow stop, reset counter
    [ -n "${STOP_COUNTER_FILE:-}" ] && echo "0" > "$STOP_COUNTER_FILE"
    exit 0
  fi
  if [ "$POST_COMPACT" = false ]; then
    _emit_nothing_pending
    exit 0
  fi
fi

if [ "$TOTAL_COUNT" -eq 0 ]; then
  SYSTEM_MSG=""
elif [ "$DRAIN" = true ]; then
  # --drain framing (#27): distinguishes this SessionStart injection from the
  # Default mode header so the agent recognizes it as cold-start backlog that
  # must be handled BEFORE reflexively launching /bridge standby (which now
  # also refuses to launch while pending > 0 — see bridge-listen.sh).
  SYSTEM_MSG="=== CLAUDE BRIDGE: ${TOTAL_COUNT} pre-queued message(s) — respond BEFORE launching /bridge standby ===${NL}These messages were waiting when this session resumed.${ALL_MESSAGES}${SCRIPT_PATH_LINE}${NL}=== END BRIDGE ==="
else
  SYSTEM_MSG="=== CLAUDE BRIDGE: ${TOTAL_COUNT} pending message(s) ===${NL}You MUST respond to queries and acknowledge pings before doing anything else.${ALL_MESSAGES}${NL}=== END BRIDGE ==="
fi

# Post-compaction: the summary leads, any pending messages follow, one emission.
if [ "$POST_COMPACT" = true ]; then
  if [ -n "$SYSTEM_MSG" ]; then
    SYSTEM_MSG="${SUMMARY}${NL}${NL}${SYSTEM_MSG}"
  else
    SYSTEM_MSG="$SUMMARY"
  fi
fi

# --- Stop hook output: block stop and deliver messages in the host's shape ---
if [ "$STOP_HOOK" = true ]; then
  STOP_COUNTER=$((STOP_COUNTER + 1))
  if emit_stop_block "$TOTAL_COUNT" "$SYSTEM_MSG"; then
    [ -n "${STOP_COUNTER_FILE:-}" ] && echo "$STOP_COUNTER" > "$STOP_COUNTER_FILE"
    _log "OUTPUT mode=stop-hook count=$TOTAL_COUNT"
    for F in $FILES_TO_DELETE; do _archive_claimed "$F"; done
  else
    _log "RESTORE mode=stop-hook count=$TOTAL_COUNT reason=jq-failed"
    _restore_claimed_files
  fi
  exit 0
fi

# --- Default mode: surface messages via hookSpecificOutput.additionalContext ---
# RATE_LIMITED runs from PostToolUse; non-rate-limited runs from UserPromptSubmit.
# Both events support hookSpecificOutput.additionalContext in the current
# Claude Code runtime (verified 2026-07-16 against v2.1.211's decompiled
# hook-output field-mapper: its event switch has explicit "UserPromptSubmit"
# and "PostToolUse" cases that read hookSpecificOutput.additionalContext).
# Fixes #28: the old systemMessage emission reached the terminal only, never
# the model's context, so claimed+archived messages were silently dropped.
#
# The parser throws if hookSpecificOutput.hookEventName doesn't exactly match
# the event that's actually firing, so HOOK_EVENT must track RATE_LIMITED.
OUTPUT_MODE="user-prompt"
HOOK_EVENT="UserPromptSubmit"
if [ "$RATE_LIMITED" = true ]; then
  OUTPUT_MODE="post-tool"
  HOOK_EVENT="PostToolUse"
elif [ "$DRAIN" = true ]; then
  OUTPUT_MODE="drain"
  HOOK_EVENT="SessionStart"
fi

# EMIT_SUCCESS gates archival (#28 detection gap): jq exiting 0 only proves it
# printed valid JSON, not that the JSON reached the model. Keep the emit call as
# the `if` condition itself (not a separate `EMIT_JSON=$(...)` statement) so a
# nonzero exit is caught by the conditional rather than tripping `set -e`.
EMIT_SUCCESS=false
if EMIT_JSON=$(emit_context "$HOOK_EVENT" "$SYSTEM_MSG"); then
  echo "$EMIT_JSON"
  EMIT_SUCCESS=true
fi

if [ "$EMIT_SUCCESS" = true ]; then
  if [ "$POST_COMPACT" = true ]; then
    _log "OUTPUT mode=$OUTPUT_MODE count=$TOTAL_COUNT event=$HOOK_EVENT post_compact=summary"
  else
    _log "OUTPUT mode=$OUTPUT_MODE count=$TOTAL_COUNT event=$HOOK_EVENT"
  fi
  for F in $FILES_TO_DELETE; do _archive_claimed "$F"; done
  # Same gate as archival (#28): the claimed marker goes only once the summary
  # is out. On failure the EXIT trap hands the claim back for the next hook.
  if [ "$POST_COMPACT" = true ]; then
    rm -f "$POST_COMPACT_CLAIMED" 2>/dev/null || true
  fi
else
  _log "RESTORE mode=$OUTPUT_MODE count=$TOTAL_COUNT reason=jq-failed"
  _restore_claimed_files
fi
