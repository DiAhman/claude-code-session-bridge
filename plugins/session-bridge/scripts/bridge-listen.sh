#!/usr/bin/env bash
# scripts/bridge-listen.sh — Block until a pending message arrives in THIS session's inbox.
# Usage: bridge-listen.sh <session-id> [timeout-seconds]
# If no session-id given, uses get-session-id.sh to find it.
# Uses inotifywait (Linux) or fswatch (macOS) for efficient waiting, falls back to polling.
# Outputs the message details when found.
# Exits 0 with message content on success, exits 1 on timeout.
set -euo pipefail

# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/stale-check.sh
source "$SCRIPT_DIR/lib/stale-check.sh"

# --- Logging ---
_log() {
  local LOG_FILE="${SESSION_DIR:-/tmp}/bridge-listen.log"
  local TS
  TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  echo "[$TS] ($$) $*" >> "$LOG_FILE" 2>/dev/null || true
}
# Truncate log if over 200 lines (keep tail) — called once at startup after SESSION_DIR is set
_log_rotate() {
  local LOG_FILE="$SESSION_DIR/bridge-listen.log"
  if [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE")" -gt 200 ]; then
    tail -100 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null || true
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
# NOTE: this function is intentionally duplicated verbatim from
# check-inbox.sh rather than sourced from a shared lib — bridge-listen.sh
# is a hot listener path, and sourcing a 500+ line script just to reuse
# this one 16-LOC helper is wasteful. Keep both copies in sync if the
# logic ever changes.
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

# Get session ID: from argument, or from get-session-id.sh
if [ -n "${1:-}" ] && [ "${1:-}" != "0" ] && [ ${#1} -eq 6 ]; then
  # First arg is 6 chars — treat as session ID (session IDs are always 6 chars)
  SESSION_ID="$1"
  TIMEOUT="${2:-0}"
else
  # No session ID given, try to find it
  SESSION_ID=$(bash "$SCRIPT_DIR/get-session-id.sh" 2>/dev/null) || {
    echo "Error: No bridge session found. Run /bridge start first." >&2
    exit 1
  }
  TIMEOUT="${1:-0}"
fi

# --- Double-fork suicide-launch guard (issue #18) ---
# If Claude Code invokes this script with run_in_background:true AND a trailing
# `&` in the same `bash -c` command, the outer bash exits immediately after
# forking us, reparenting this process to init (PID 1). We then lose our
# supervising shell, the standby loop accumulates as a leak, and the agent
# cannot tell the listener is dead. Detect that exact pattern and refuse.
#
# Conditions (ALL must hold to refuse):
#   (a) $PPID is dead or in zombie state
#   (b) /proc/$PPID/cmdline (NUL-joined with spaces) matches '^bash -c .* &$'
#   (c) BRIDGE_INTENTIONAL_DOUBLE_FORK is not set (escape hatch for power users)
#
# Test-only env vars (NEVER set in production):
#   BRIDGE_FAKE_PPID, BRIDGE_FAKE_PPID_CMDLINE, BRIDGE_FAKE_PPID_DEAD
# Tests use these to stub PPID + /proc lookups deterministically without
# spawning a real zombie (which is timing-dependent across hosts).
if [ -n "${BRIDGE_FAKE_PPID:-}" ]; then
  _PARENT_PID="$BRIDGE_FAKE_PPID"
  _PARENT_CMDLINE="${BRIDGE_FAKE_PPID_CMDLINE:-}"
  if [ "${BRIDGE_FAKE_PPID_DEAD:-0}" = "1" ]; then
    _PARENT_DEAD=true
  else
    _PARENT_DEAD=false
  fi
else
  _PARENT_PID="$PPID"
  _PARENT_DEAD=false
  if ! kill -0 "$_PARENT_PID" 2>/dev/null; then
    _PARENT_DEAD=true
  elif [ -r "/proc/$_PARENT_PID/stat" ]; then
    _PARENT_STATE=$(awk '{print $3}' "/proc/$_PARENT_PID/stat" 2>/dev/null || echo "")
    [ "$_PARENT_STATE" = "Z" ] && _PARENT_DEAD=true
  fi
  _PARENT_CMDLINE=""
  if [ -r "/proc/$_PARENT_PID/cmdline" ]; then
    _PARENT_CMDLINE=$(tr '\0' ' ' < "/proc/$_PARENT_PID/cmdline" 2>/dev/null | sed 's/ $//')
  fi
fi

if [ "$_PARENT_DEAD" = "true" ] \
   && echo "$_PARENT_CMDLINE" | grep -qE '^bash -c .* &$' \
   && [ -z "${BRIDGE_INTENTIONAL_DOUBLE_FORK:-}" ]; then
  echo "BRIDGE_STATUS=double_fork_refused"
  echo "bridge-listen refused: detected backgrounded-via-shell-& pattern. Use run_in_background:true alone OR set BRIDGE_INTENTIONAL_DOUBLE_FORK=1" >&2
  exit 1
fi

# Resolve inbox and session dir: project-scoped first, legacy fallback
INBOX=""
SESSION_DIR=""
for PROJ_MANIFEST in "$BRIDGE_DIR"/projects/*/sessions/"$SESSION_ID"/manifest.json; do
  [ -f "$PROJ_MANIFEST" ] || continue
  PROJ_ID=$(jq -r '.projectId' "$PROJ_MANIFEST")
  INBOX="$BRIDGE_DIR/projects/$PROJ_ID/sessions/$SESSION_ID/inbox"
  SESSION_DIR="$BRIDGE_DIR/projects/$PROJ_ID/sessions/$SESSION_ID"
  break
done
if [ -z "$INBOX" ]; then
  INBOX="$BRIDGE_DIR/sessions/$SESSION_ID/inbox"
  SESSION_DIR="$BRIDGE_DIR/sessions/$SESSION_ID"
fi

if [ ! -d "$INBOX" ]; then
  echo "Error: Session $SESSION_ID inbox not found." >&2
  exit 1
fi

# Sweep status:"read" fossils out FIRST (#29) — before the pending-guard, so
# PENDING_COUNT below reflects only genuinely-pending messages, not
# accumulated fossils from the pre-v0.2.17 cached-script window.
_sweep_stale_read "$INBOX"

# --- Pending-message guard (#27 architectural fix) ---
# Refuse standby launch when the caller has pre-queued inbox messages that
# haven't been acted on. Standby is a listener for FUTURE messages; the
# pre-queued backlog must be drained first (SessionStart --drain does this
# on cold-start, but a specialist entering standby mid-session can still
# have accumulated pending items).
#
# Escape hatch: BRIDGE_STANDBY_IGNORE_PENDING=1 (documented for the rare
# case where the operator knows the inbox is a distraction, e.g. rebuilding
# standby state after a manual queue prune).
if [ -z "${BRIDGE_STANDBY_IGNORE_PENDING:-}" ]; then
  PENDING_COUNT=0
  for MSG_FILE in "$INBOX"/*.json; do
    [ -f "$MSG_FILE" ] || continue
    PENDING_COUNT=$((PENDING_COUNT + 1))
  done
  if [ "$PENDING_COUNT" -gt 0 ]; then
    echo "BRIDGE_STATUS=pending_messages"
    echo "bridge-listen refused: $PENDING_COUNT pre-queued message(s) in inbox. Run 'bash \"${SCRIPT_DIR}/check-inbox.sh\"' to drain, OR set BRIDGE_STANDBY_IGNORE_PENDING=1 to bypass." >&2
    exit 1
  fi
fi

# --- Exclusive lock: only one bridge-listen.sh per session ---
# Uses flock to prevent race conditions where multiple listeners spawn
# before the PID file cleanup can catch them. This is the definitive fix
# for the process leak that affected sessions with high message volume.
LOCK_FILE="$SESSION_DIR/bridge-listen.lock"
WATCHER_CHILD_FILE="$SESSION_DIR/bridge-listen-child.pid"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  _log "BLOCKED — another listener holds lock, exiting"
  echo "BRIDGE_STATUS=already_running"
  exit 0
fi
# Lock acquired — we are the only listener for this session
_log_rotate
_log "START session=$SESSION_ID timeout=$TIMEOUT watcher=$( command -v inotifywait >/dev/null 2>&1 && echo inotifywait || (command -v fswatch >/dev/null 2>&1 && echo fswatch || echo poll) )"

# Kill any orphaned inotifywait/fswatch watching THIS inbox
# (catches reparented-to-init orphans from previous sessions). Exact argv: the
# program is inotifywait (or fswatch under timeout) and the inbox is one whole
# argument, so a grep or pgrep naming the inbox is never signalled.
for ORPHAN_PID in $(producer_pids '(inotifywait|fswatch)' "$INBOX"); do
  [ "$ORPHAN_PID" = "$$" ] && continue
  kill "$ORPHAN_PID" 2>/dev/null || true
done

# Clean up on exit.
# IMPORTANT: Do NOT delete the lock file. flock releases the advisory lock
# automatically when the file descriptor closes (process exit). The lock file
# must persist on disk so the NEXT listener flocks the SAME inode. Deleting it
# causes the next listener to create a new file (new inode), bypassing the lock.
# Kill inotifywait/fswatch child on exit to prevent orphans
_cleanup_child() {
  if [ -n "${INOTIFY_PID:-}" ] && kill -0 "$INOTIFY_PID" 2>/dev/null; then
    kill "$INOTIFY_PID" 2>/dev/null || true
  fi
  if [ -n "${FSWATCH_PID:-}" ] && kill -0 "$FSWATCH_PID" 2>/dev/null; then
    kill "$FSWATCH_PID" 2>/dev/null || true
  fi
  rm -f "$WATCHER_CHILD_FILE" 2>/dev/null
}
trap '_log "EXIT signal=$?"; _cleanup_child; exit' EXIT INT TERM

# Detect filesystem watcher
if command -v inotifywait >/dev/null 2>&1; then
  WATCHER="inotifywait"
elif command -v fswatch >/dev/null 2>&1; then
  WATCHER="fswatch"
else
  WATCHER="poll"
fi

INOTIFY_PID=""
FSWATCH_PID=""
ELAPSED=0
INTERVAL=3

while true; do
  # Timeout check (0 = infinite)
  if [ "$TIMEOUT" -gt 0 ] && [ "$ELAPSED" -ge "$TIMEOUT" ]; then
    _log "TIMEOUT elapsed=${ELAPSED}s"
    echo "BRIDGE_STATUS=timeout"
    exit 1
  fi

  # Recover orphaned .claimed_ files older than 30 seconds (from killed processes)
  CLAIM_NOW=$(date +%s)
  for CLAIMED in "$INBOX"/.claimed_*.json; do
    [ -f "$CLAIMED" ] || continue
    CLAIM_MTIME=$(stat -c %Y "$CLAIMED" 2>/dev/null || stat -f %m "$CLAIMED" 2>/dev/null || echo "$CLAIM_NOW")
    [ $((CLAIM_NOW - CLAIM_MTIME)) -lt 30 ] && continue
    ORIG_NAME=$(basename "$CLAIMED" | sed 's/^\.claimed_//')
    mv "$CLAIMED" "$INBOX/$ORIG_NAME" 2>/dev/null || true
  done

  # ARM the watcher BEFORE scanning so events that fire during the scan
  # are queued and surface as the next event. Closes the scan-then-watch
  # startup race that previously could leave a fresh inbox file invisible
  # until a *subsequent* unrelated event woke the listener.
  INOTIFY_PID=""
  FSWATCH_PID=""
  WAIT_START=0
  WAIT_REMAINING=0
  case "$WATCHER" in
    inotifywait)
      if [ "$TIMEOUT" -gt 0 ]; then
        WAIT_REMAINING=$((TIMEOUT - ELAPSED))
      else
        WAIT_REMAINING=300
      fi
      _log "WAIT inotifywait -t $WAIT_REMAINING pid=$$"
      inotifywait -t "$WAIT_REMAINING" -e create "$INBOX" >/dev/null 2>&1 9>&- &
      INOTIFY_PID=$!
      echo "$INOTIFY_PID" > "$WATCHER_CHILD_FILE"
      ;;
    fswatch)
      if [ "$TIMEOUT" -gt 0 ]; then
        WAIT_REMAINING=$((TIMEOUT - ELAPSED))
      else
        WAIT_REMAINING=300
      fi
      WAIT_START=$(date +%s)
      timeout "$WAIT_REMAINING" fswatch --one-event "$INBOX" >/dev/null 2>&1 9>&- &
      FSWATCH_PID=$!
      echo "$FSWATCH_PID" > "$WATCHER_CHILD_FILE"
      ;;
    poll)
      : # No watcher to arm; scan + sleep below.
      ;;
  esac

  # Scan inbox AFTER arming the watcher so any concurrent write either
  # (a) is found by this scan or (b) wakes the armed watcher next loop.
  for MSG_FILE in "$INBOX"/*.json; do
    [ -f "$MSG_FILE" ] || continue
    STATUS=$(jq -r '.status' "$MSG_FILE" 2>/dev/null) || continue
    [ "$STATUS" = "pending" ] || continue

    MSG_BASENAME=$(basename "$MSG_FILE")
    CLAIMED_FILE="$INBOX/.claimed_${MSG_BASENAME}"
    mv "$MSG_FILE" "$CLAIMED_FILE" 2>/dev/null || continue

    MSG_ID=$(jq -r '.id' "$CLAIMED_FILE")
    FROM_ID=$(jq -r '.from' "$CLAIMED_FILE")
    TO_ID=$(jq -r '.to' "$CLAIMED_FILE")
    MSG_TYPE=$(jq -r '.type' "$CLAIMED_FILE")
    CONTENT=$(jq -r '.content' "$CLAIMED_FILE")
    FROM_PROJECT=$(jq -r '.metadata.fromProject // "unknown"' "$CLAIMED_FILE")
    IN_REPLY_TO=$(jq -r '.inReplyTo // ""' "$CLAIMED_FILE")
    CONV_ID=$(jq -r '.conversationId // ""' "$CLAIMED_FILE")

    # Skip messages FROM ourselves (echo prevention) — restore file if skipping
    if [ "$FROM_ID" = "$SESSION_ID" ]; then
      mv "$CLAIMED_FILE" "$MSG_FILE" 2>/dev/null || true
      continue
    fi

    _log "MESSAGE id=$MSG_ID type=$MSG_TYPE from=$FROM_ID ($FROM_PROJECT)"

    # Tear down the armed watcher before exiting so we don't leak a child.
    if [ -n "$INOTIFY_PID" ] && kill -0 "$INOTIFY_PID" 2>/dev/null; then
      kill "$INOTIFY_PID" 2>/dev/null || true
      wait "$INOTIFY_PID" 2>/dev/null || true
    fi
    if [ -n "$FSWATCH_PID" ] && kill -0 "$FSWATCH_PID" 2>/dev/null; then
      kill "$FSWATCH_PID" 2>/dev/null || true
      wait "$FSWATCH_PID" 2>/dev/null || true
    fi
    rm -f "$WATCHER_CHILD_FILE" 2>/dev/null

    echo "BRIDGE_STATUS=delivered"
    echo "MESSAGE_ID=$MSG_ID"
    echo "FROM_ID=$FROM_ID"
    echo "TO_ID=$TO_ID"
    echo "FROM_PROJECT=$FROM_PROJECT"
    echo "TYPE=$MSG_TYPE"
    echo "IN_REPLY_TO=$IN_REPLY_TO"
    echo "CONV_ID=$CONV_ID"
    echo "---"
    echo "$CONTENT"

    # Archive AFTER output so process death pre-output leaves the file
    # recoverable by the orphan sweep (it stays as .claimed_*).
    _ARCHIVE_DIR="$INBOX/.delivered"
    _ORIG_NAME=$(basename "$CLAIMED_FILE" | sed 's/^\.claimed_//')
    mkdir -p "$_ARCHIVE_DIR" 2>/dev/null
    if ! mv "$CLAIMED_FILE" "$_ARCHIVE_DIR/$_ORIG_NAME" 2>/dev/null; then
      rm -f "$CLAIMED_FILE" 2>/dev/null || true
    fi

    # Bump receiver heartbeat: successful delivery is liveness proof. (#19)
    # Best-effort — must NEVER fail the delivery exit path.
    write_heartbeat "$SESSION_DIR" || true

    exit 0
  done

  # No message delivered this iteration — wait on the armed watcher (or sleep for poll).
  case "$WATCHER" in
    inotifywait)
      WATCH_RC=0
      wait "$INOTIFY_PID" 2>/dev/null || WATCH_RC=$?
      rm -f "$WATCHER_CHILD_FILE" 2>/dev/null
      case "$WATCH_RC" in
        0)
          _log "EVENT file created in inbox"
          ELAPSED=$((ELAPSED + 1))
          ;;
        2)
          _log "POLL timeout after ${WAIT_REMAINING}s, re-checking"
          ELAPSED=$((ELAPSED + WAIT_REMAINING))
          ;;
        *)
          _log "ERROR inotifywait rc=$WATCH_RC"
          if [ ! -d "$INBOX" ]; then
            _log "FATAL inbox directory gone"
            echo "Error: Inbox directory $INBOX no longer exists." >&2
            exit 1
          fi
          sleep "$INTERVAL"
          ELAPSED=$((ELAPSED + INTERVAL))
          ;;
      esac
      ;;
    fswatch)
      WATCH_RC=0
      wait "$FSWATCH_PID" 2>/dev/null || WATCH_RC=$?
      rm -f "$WATCHER_CHILD_FILE" 2>/dev/null
      WAIT_END=$(date +%s)
      WAIT_DURATION=$((WAIT_END - WAIT_START))
      if [ "$WATCH_RC" -ne 0 ] && [ "$WAIT_DURATION" -lt 2 ]; then
        _log "ERROR fswatch rc=$WATCH_RC duration=${WAIT_DURATION}s"
        if [ ! -d "$INBOX" ]; then
          _log "FATAL inbox directory gone"
          echo "Error: Inbox directory $INBOX no longer exists." >&2
          exit 1
        fi
        sleep "$INTERVAL"
        ELAPSED=$((ELAPSED + INTERVAL))
      else
        ELAPSED=$((ELAPSED + WAIT_DURATION))
      fi
      ;;
    poll)
      sleep "$INTERVAL"
      ELAPSED=$((ELAPSED + INTERVAL))
      ;;
  esac
done
