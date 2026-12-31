#!/usr/bin/env bash
# scripts/lib/stale-check.sh — Shared helpers for session staleness detection.
# Sourced by send-message.sh and list-peers.sh.
# Functions:
#   get_heartbeat_age <heartbeat-file>     → echoes age in seconds (or 99999999 if missing)
#   heartbeat_is_fresh <session-dir>        → exit 0 if the daemon's own tick is younger
#                                              than 2 * HEARTBEAT_INTERVAL + 5 seconds
#   is_producer_alive <pid> [regex] [anchor...]
#                                            → exit 0 if alive AND its exact argv runs that
#                                              program (default: heartbeat-daemon.sh) with,
#                                              if given, exactly the anchors as its arguments
#                                              (script) or among them (listener child)
#   is_stale <session-dir> <threshold-sec>  → exit 0 if session is stale
#   set_status <manifest-file> <new-status> → atomic manifest update
#   write_heartbeat <session-dir>           → atomic mktemp+mv timestamp write
#   set_lifecycle <manifest-file> <value>   → atomic manifest .lifecycle update
#   ensure_producer_alive <session-dir> [--host-view]
#                                            → relaunch heartbeat-daemon if its tick is
#                                              not fresh AND PID dead/missing
#                                              (spawn-at-most-one via flock on a dedicated
#                                              .lock file — safe under concurrent callers).
#                                              --host-view: the caller sees every PID (a
#                                              hook, outside any sandbox), so a fresh tick
#                                              is not trusted; liveness is an anchored
#                                              process check instead.
#   ensure_watcher_alive <session-dir> <session-id> <project-id> [--host-view]
#                                            → relaunch inbox-watcher.sh if none runs for
#                                              this session (same lock and detach rules)
#   producer_pids <regex> <anchor...>       → PIDs whose exact argv runs that program
#                                              with the anchor(s) (is_producer_alive rules)
#   Both ensure_* helpers wait at most 3s for their lock and skip the spawn on
#   timeout (_bridge_lock); without flock they spawn unlocked.

# shellcheck source=bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/bridge-dir.sh"

get_heartbeat_age() {
  local HB_FILE="$1"
  if [ ! -f "$HB_FILE" ]; then
    echo "99999999"
    return 0
  fi
  local HB_STR HB_EPOCH NOW_EPOCH
  HB_STR=$(cat "$HB_FILE" 2>/dev/null | head -1)
  if [ -z "$HB_STR" ]; then
    echo "99999999"
    return 0
  fi
  # BSD date first (macOS), GNU date fallback (Linux)
  HB_EPOCH=$(date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$HB_STR" +%s 2>/dev/null \
    || date -u -d "$HB_STR" +%s 2>/dev/null \
    || echo "0")
  if [ "$HB_EPOCH" -eq 0 ]; then
    echo "99999999"
    return 0
  fi
  NOW_EPOCH=$(date -u +%s)
  echo $((NOW_EPOCH - HB_EPOCH))
}

# Reads heartbeat-daemon.tick, which only the daemon writes. Not `heartbeat`:
# send-message.sh and bridge-listen.sh bump that too, so it would hide a dead daemon.
heartbeat_is_fresh() {
  local AGE
  AGE=$(get_heartbeat_age "$1/heartbeat-daemon.tick")
  [ "$AGE" -lt $((2 * ${HEARTBEAT_INTERVAL:-60} + 5)) ]
}

# is_producer_alive <pid> [regex] [anchor...] — see the header. On Linux the
# match is on the exact argv from /proc/<pid>/cmdline (NUL-separated, so spaces
# inside a path stay inside one argument):
#   - a script regex (ends in \.sh): argv0 is bash or sh, argv1 ends in
#     /<script>, and, when anchors are given, argv2.. is exactly the anchors, in
#     order and nothing more. `bash <…>/heartbeat-daemon.sh <session-dir>` and
#     `bash <…>/inbox-watcher.sh <sid> <project>` are the only launch shapes.
#   - any other regex (the listener child): argv0 is that program, or
#     `timeout` with that program later in argv; each anchor is one whole
#     argument.
# So `grep -r heartbeat-daemon.sh <dir>`, `pgrep -fa "…"` or `sh -c "… # …"`
# never match. Without /proc (macOS), `ps` gives one joined string and the
# looser word match is the fallback.
is_producer_alive() {
  local PID="$1"
  local SCRIPT_RE="${2:-heartbeat-daemon\.sh}"
  local ANCHORS=("${@:3}")
  local CMD A I FOUND
  # Positive integers only: `kill -0 0` succeeds, and `kill 0` signals our whole group.
  [[ "$PID" =~ ^[0-9]+$ ]] && [ "$PID" -gt 0 ] || return 1
  kill -0 "$PID" 2>/dev/null || return 1
  # Defensive: verify the PID is actually running our program (guards against PID reuse)
  if [ -r "/proc/$PID/cmdline" ]; then
    local ARGV=()
    mapfile -d '' -t ARGV < "/proc/$PID/cmdline" 2>/dev/null || return 1
    [ "${#ARGV[@]}" -ge 1 ] || return 1
    if [[ "$SCRIPT_RE" == *'\.sh' ]]; then
      case "${ARGV[0]##*/}" in bash|sh) ;; *) return 1 ;; esac
      [ "${#ARGV[@]}" -ge 2 ] && [[ "${ARGV[1]}" =~ /${SCRIPT_RE}$ ]] || return 1
      [ "${#ANCHORS[@]}" -eq 0 ] && return 0
      [ "${#ARGV[@]}" -eq $((2 + ${#ANCHORS[@]})) ] || return 1
      for I in "${!ANCHORS[@]}"; do
        [ "${ARGV[$((I + 2))]}" = "${ANCHORS[$I]}" ] || return 1
      done
      return 0
    fi
    if ! [[ "${ARGV[0]##*/}" =~ ^${SCRIPT_RE}$ ]]; then
      [ "${ARGV[0]##*/}" = timeout ] || return 1
      FOUND=no
      for A in "${ARGV[@]:1}"; do
        [[ "${A##*/}" =~ ^${SCRIPT_RE}$ ]] && { FOUND=yes; break; }
      done
      [ "$FOUND" = yes ] || return 1
    fi
    for A in ${ANCHORS[@]+"${ANCHORS[@]}"}; do
      FOUND=no
      for I in "${ARGV[@]:1}"; do [ "$I" = "$A" ] && { FOUND=yes; break; }; done
      [ "$FOUND" = yes ] || return 1
    done
    return 0
  fi
  # macOS: use ps
  CMD=$(ps -p "$PID" -o command= 2>/dev/null) || return 1
  for A in ${ANCHORS[@]+"${ANCHORS[@]}"}; do
    [[ " $CMD " == *" $A "* ]] || return 1
  done
  printf '%s\n' "$CMD" | grep -qE "(^|/| )${SCRIPT_RE}( |$)"
}

is_stale() {
  local SESSION_DIR="$1"
  local THRESHOLD="${2:-300}"
  local MANIFEST="$SESSION_DIR/manifest.json"
  local HB_FILE="$SESSION_DIR/heartbeat"
  local PID_FILE="$SESSION_DIR/heartbeat-daemon.pid"

  [ -f "$MANIFEST" ] || return 1
  local STATUS
  STATUS=$(jq -r '.status // "active"' "$MANIFEST" 2>/dev/null)
  # Only "active" sessions can become stale; offline/stale/removed don't transition here
  [ "$STATUS" = "active" ] || return 1

  local AGE
  AGE=$(get_heartbeat_age "$HB_FILE")
  [ "$AGE" -lt "$THRESHOLD" ] && return 1

  # Heartbeat looks stale. But check if producer PID is still alive —
  # protects against false positives after system suspend/resume.
  local PID=""
  [ -f "$PID_FILE" ] && PID=$(cat "$PID_FILE" 2>/dev/null)
  if is_producer_alive "$PID"; then
    return 1
  fi

  return 0
}

set_status() {
  local MANIFEST="$1"
  local NEW_STATUS="$2"
  [ -f "$MANIFEST" ] || return 1
  local TMP
  TMP=$(mktemp "$(dirname "$MANIFEST")/manifest.XXXXXX")
  jq --arg s "$NEW_STATUS" '.status = $s' "$MANIFEST" > "$TMP" 2>/dev/null \
    && mv "$TMP" "$MANIFEST" \
    || { rm -f "$TMP"; return 1; }
}

write_heartbeat() {
  local SESSION_DIR="$1"
  [ -d "$SESSION_DIR" ] || return 1
  local NOW TMP
  NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  TMP=$(mktemp "$SESSION_DIR/heartbeat.XXXXXX") || return 1
  printf '%s' "$NOW" > "$TMP" || { rm -f "$TMP"; return 1; }
  mv "$TMP" "$SESSION_DIR/heartbeat" || { rm -f "$TMP"; return 1; }
}

set_lifecycle() {
  local MANIFEST="$1"
  local NEW_LIFECYCLE="$2"
  [ -f "$MANIFEST" ] || return 1
  local TMP
  TMP=$(mktemp "$(dirname "$MANIFEST")/manifest.XXXXXX") || return 1
  jq --arg l "$NEW_LIFECYCLE" '.lifecycle = $l' "$MANIFEST" > "$TMP" 2>/dev/null \
    && mv "$TMP" "$MANIFEST" \
    || { rm -f "$TMP"; return 1; }
}

# _producer_running <regex> <anchor...> — exit 0 if some process's exact argv
# runs that program with the anchor(s). For --host-view callers,
# who see sandboxed processes too, so a pid file is not needed to find them.
_producer_running() {
  [ -n "$(producer_pids "$@")" ]
}

# producer_pids <regex> <anchor...> — print the PIDs whose exact argv runs that
# program with the anchor(s) (is_producer_alive rules), one per line. No anchor,
# or an empty one, matches nothing, so a caller with an unset session dir
# cannot list every daemon.
producer_pids() {
  local RE="$1" A P
  shift
  [ "$#" -ge 1 ] || return 0
  for A in "$@"; do [ -n "$A" ] || return 0; done
  command -v pgrep >/dev/null 2>&1 || return 0
  for P in $(pgrep -f "$RE" 2>/dev/null || true); do
    is_producer_alive "$P" "$RE" "$@" && echo "$P"
  done
  return 0
}

# _bridge_lock <fd> — take an exclusive lock on <fd>, waiting at most 3s.
# Returns 1 on timeout: the caller skips the spawn rather than racing the
# holder. Without flock (stock macOS) it returns 0 unlocked, the behaviour
# these helpers had before the lock existed; check-inbox.sh's self-heal does
# not call them at all without flock, since it runs on every hook.
_bridge_lock() {
  command -v flock >/dev/null 2>&1 || return 0
  flock -w 3 -x "$1"
}

ensure_producer_alive() {
  local SESSION_DIR="$1"
  local HOST_VIEW="${2:-}"
  local PID_FILE="$SESSION_DIR/heartbeat-daemon.pid"
  local LOCK_FILE="$SESSION_DIR/heartbeat-daemon.lock"
  local PID=""

  if [ "$HOST_VIEW" = --host-view ]; then
    # A hook sees every PID, so an anchored process check is ground truth. The
    # tick is not: a daemon killed with its sandbox's PID namespace leaves a
    # fresh one behind.
    [ -f "$PID_FILE" ] && PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$PID" ] && is_producer_alive "$PID" 'heartbeat-daemon\.sh' "$SESSION_DIR"; then
      return 0
    fi
    _producer_running 'heartbeat-daemon\.sh' "$SESSION_DIR" && return 0
  else
    # A fresh daemon tick means a producer is running, even if its PID is invisible
    # from here (sandboxed PID namespace). Spawning would add a duplicate and
    # overwrite the PID file with a namespace-local PID.
    heartbeat_is_fresh "$SESSION_DIR" && return 0

    # Fast path: daemon already alive — cheap check, no lock needed.
    [ -f "$PID_FILE" ] && PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$PID" ] && is_producer_alive "$PID"; then
      return 0
    fi
  fi

  # Slow path: producer looks dead/missing. Serialize spawn attempts via
  # flock on a DEDICATED lock file — not the PID file itself, since that file
  # is rm'd and recreated during spawn, which would fight with an fd bound to
  # it. This guarantees spawn-at-most-one under concurrent callers (task-5
  # brief assumes this mutex as Task 2's contract): whichever caller loses
  # the race blocks on flock, then re-checks under the lock and finds the
  # winner's daemon already alive, so it never spawns a duplicate.
  (
    _bridge_lock 200 || exit 1

    # Re-check under the lock — another caller may have already spawned
    # while we were waiting on the lock.
    local RECHECK_PID=""
    [ -f "$PID_FILE" ] && RECHECK_PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$RECHECK_PID" ] && is_producer_alive "$RECHECK_PID"; then
      exit 0
    fi
    if [ "$HOST_VIEW" = --host-view ] && _producer_running 'heartbeat-daemon\.sh' "$SESSION_DIR"; then
      exit 0
    fi

    # Producer dead/missing — relaunch detached.
    # SCRIPT_DIR resolves to scripts/ (parent of lib/) regardless of caller's cwd.
    local LIB_DIR SCRIPT_DIR DAEMON NEW_PID
    LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SCRIPT_DIR="$(cd "$LIB_DIR/.." && pwd)"
    DAEMON="$SCRIPT_DIR/heartbeat-daemon.sh"
    [ -f "$DAEMON" ] || exit 1
    # Drop any stale PID file so the poll below unambiguously detects the NEW
    # daemon's write rather than an old (dead) PID that happened to linger.
    rm -f "$PID_FILE" 2>/dev/null || true
    # Exact detachment incantation from spec C3: setsid + nohup + redirected fds + disown.
    # setsid drops the controlling tty; nohup ignores SIGHUP; </dev/null disconnects
    # stdin; >/dev/null 2>&1 disconnects stdout/stderr — the daemon inherits none of
    # the caller's file descriptors. disown removes the job from this shell's table
    # so the caller's own exit/wait semantics are never entangled with the daemon.
    # 200>&- additionally closes the flock fd in the child: without it, the
    # long-running daemon inherits fd 200 and holds the lock open for its
    # entire lifetime (the daemon never exits), starving every other caller
    # blocked on `flock -x 200` forever — a real deadlock caught by Test 18.
    setsid nohup bash "$DAEMON" "$SESSION_DIR" </dev/null >/dev/null 2>&1 200>&- &
    NEW_PID=$!
    disown "$NEW_PID" 2>/dev/null || true
    # Bounded poll for the PID file rather than a blind sleep-then-hope: this
    # guarantees that whenever ensure_producer_alive returns 0, the daemon has
    # ALREADY written its PID file, so callers never observe a return-then-file
    # race. Cap at ~2s so a spawn that dies immediately still fails fast.
    local WAITED_MS=0
    while [ ! -f "$PID_FILE" ]; do
      kill -0 "$NEW_PID" 2>/dev/null || exit 1
      if [ "$WAITED_MS" -ge 2000 ]; then
        exit 1
      fi
      sleep 0.05
      WAITED_MS=$((WAITED_MS + 50))
    done
    exit 0
  ) 200>"$LOCK_FILE"
}

ensure_watcher_alive() {
  local SESSION_DIR="$1" SID="$2" PROJ="$3" HOST_VIEW="${4:-}"
  local PID_FILE="$SESSION_DIR/watcher.pid"
  local LOCK_FILE="$SESSION_DIR/watcher.lock"
  local PID=""
  [ -n "$SID" ] && [ -n "$PROJ" ] && [ -d "$SESSION_DIR" ] || return 1

  [ -f "$PID_FILE" ] && PID=$(cat "$PID_FILE" 2>/dev/null)
  if [ -n "$PID" ] && is_producer_alive "$PID" 'inbox-watcher\.sh' "$SID" "$PROJ"; then
    return 0
  fi
  if [ "$HOST_VIEW" = --host-view ] && _producer_running 'inbox-watcher\.sh' "$SID" "$PROJ"; then
    return 0
  fi

  # Same spawn-at-most-one rule as ensure_producer_alive: flock, re-check, spawn.
  (
    _bridge_lock 201 || exit 1

    local RECHECK_PID=""
    [ -f "$PID_FILE" ] && RECHECK_PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$RECHECK_PID" ] && is_producer_alive "$RECHECK_PID" 'inbox-watcher\.sh' "$SID" "$PROJ"; then
      exit 0
    fi
    if [ "$HOST_VIEW" = --host-view ] && _producer_running 'inbox-watcher\.sh' "$SID" "$PROJ"; then
      exit 0
    fi

    local LIB_DIR SCRIPT_DIR WATCHER NEW_PID
    LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SCRIPT_DIR="$(cd "$LIB_DIR/.." && pwd)"
    WATCHER="$SCRIPT_DIR/inbox-watcher.sh"
    [ -f "$WATCHER" ] || exit 1
    # Own session (setsid) so a host that kills the caller's session or group
    # does not take the watcher along; nohup alone where setsid is missing.
    local DETACH=(nohup)
    command -v setsid >/dev/null 2>&1 && DETACH=(setsid nohup)
    BRIDGE_DIR="$BRIDGE_DIR" "${DETACH[@]}" \
      bash "$WATCHER" "$SID" "$PROJ" </dev/null >/dev/null 2>&1 201>&- &
    NEW_PID=$!
    disown "$NEW_PID" 2>/dev/null || true
    sleep 0.1
    kill -0 "$NEW_PID" 2>/dev/null || exit 1
    echo "$NEW_PID" > "$PID_FILE"
    exit 0
  ) 201>"$LOCK_FILE"
}
