#!/usr/bin/env bash
# tests/test-host-session-binding.sh — v0.4.1: a Codex/Devin bridge session is
# bound to the host thread that owns it (manifest.hostSessionId, from the hook
# stdin's session_id). Another thread's SessionEnd in the same cwd must not
# close it; a SessionStart only rebinds when the session has no live owner.
# Claude Code ignores hook stdin and behaves exactly as before.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CREATE_PROJECT="$PLUGIN_DIR/scripts/project-create.sh"
JOIN="$PLUGIN_DIR/scripts/project-join.sh"
CLOSE="$PLUGIN_DIR/scripts/close-session.sh"
AUTO_JOIN="$PLUGIN_DIR/scripts/auto-join.sh"

TEST_TMPDIR=$(mktemp -d)
BRIDGE_DIR="$TEST_TMPDIR/bridge"
PROJECT_NAME="bind-test"
PROJECT_A="$TEST_TMPDIR/proj-a"
mkdir -p "$PROJECT_A/.claude"

cleanup() {
  # Stop this test's daemons: a host-less close kills them by their anchored argv.
  BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$CLOSE" </dev/null >/dev/null 2>&1 || true
  rm -rf "$TEST_TMPDIR"
}
trap cleanup EXIT

BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$CREATE_PROJECT" "$PROJECT_NAME" >/dev/null
SID=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$JOIN" "$PROJECT_NAME" --role specialist --name bind </dev/null)
SESSION_DIR="$BRIDGE_DIR/projects/$PROJECT_NAME/sessions/$SID"
MANIFEST="$SESSION_DIR/manifest.json"
LOG="$SESSION_DIR/bridge-listen.log"

echo "=== test-host-session-binding.sh ==="

# payload <session-id> [source] — a SessionStart/SessionEnd hook stdin.
payload() {
  if [ -n "${2:-}" ]; then
    jq -cn --arg s "$1" --arg src "$2" '{session_id: $s, hook_event_name: "SessionStart", source: $src, cwd: "/x"}'
  else
    jq -cn --arg s "$1" '{session_id: $s, hook_event_name: "SessionEnd", cwd: "/x"}'
  fi
}
# start <host|-> <stdin-text|NONE> — run the SessionStart auto-join hook.
start() {
  local H="$1" IN="$2"
  if [ "$IN" = NONE ]; then
    env -u BRIDGE_SESSION_ID -u BRIDGE_HOST ${H:+BRIDGE_HOST="$H"} BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" \
      bash "$AUTO_JOIN" </dev/null
  else
    printf '%s' "$IN" | env -u BRIDGE_SESSION_ID -u BRIDGE_HOST ${H:+BRIDGE_HOST="$H"} BRIDGE_DIR="$BRIDGE_DIR" \
      PROJECT_DIR="$PROJECT_A" bash "$AUTO_JOIN"
  fi
}
# end <host|-> <stdin-text|NONE> — run the SessionEnd close hook.
end() {
  local H="$1" IN="$2"
  if [ "$IN" = NONE ]; then
    env -u BRIDGE_SESSION_ID -u BRIDGE_HOST ${H:+BRIDGE_HOST="$H"} BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" \
      bash "$CLOSE" </dev/null
  else
    printf '%s' "$IN" | env -u BRIDGE_SESSION_ID -u BRIDGE_HOST ${H:+BRIDGE_HOST="$H"} BRIDGE_DIR="$BRIDGE_DIR" \
      PROJECT_DIR="$PROJECT_A" bash "$CLOSE"
  fi
}
owner() { jq -r '.hostSessionId // "none"' "$MANIFEST"; }
status() { jq -r '.status' "$MANIFEST"; }
set_field() {
  local tmp; tmp=$(mktemp "$MANIFEST.XXXXXX")
  jq "$1" "$MANIFEST" > "$tmp" && mv "$tmp" "$MANIFEST"
}
hb_alive() {
  local p; p=$(cat "$SESSION_DIR/heartbeat-daemon.pid" 2>/dev/null || echo "")
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo yes || echo no
}

for HOST in codex devin; do
  echo ""
  echo "Test: $HOST binds on SessionStart and ignores another thread's SessionEnd"
  set_field 'del(.hostSessionId) | .status = "offline"'
  start "$HOST" "$(payload "$HOST-T1" startup)" >/dev/null
  assert_eq "$HOST: unbound session binds the starting thread" "$HOST-T1" "$(owner)"
  assert_eq "$HOST: active after start" "active" "$(status)"

  OUT=$(end "$HOST" "$(payload "$HOST-T2")")
  assert_eq "$HOST: mismatched SessionEnd: no stdout" "" "$OUT"
  if [ "$HOST" = codex ]; then
    assert_eq "$HOST: mismatched SessionEnd: stays active" "active" "$(status)"
    assert_eq "$HOST: mismatched SessionEnd: owner kept" "$HOST-T1" "$(owner)"
    sleep 1
    assert_eq "$HOST: mismatched SessionEnd: heartbeat-daemon alive" "yes" "$(hb_alive)"
    assert_contains "$HOST: mismatched SessionEnd: logged" "SKIP close: host session $HOST-T2 is not the owner $HOST-T1" "$(cat "$LOG")"
  else
    # Devin's SessionEnd payload is unprobed: the skip is codex-only (fix round,
    # Minor 5); Devin still records the owner but closes as before.
    assert_eq "$HOST: mismatched SessionEnd closes (skip is codex-only)" "offline" "$(status)"
    assert_eq "$HOST: no SKIP logged" "0" "$(grep -c "SKIP close: host session $HOST-T2" "$LOG" || true)"
    start "$HOST" "$(payload "$HOST-T1" resume)" >/dev/null   # owner back, active
  fi

  echo "Test: $HOST rebind policy — a second thread does not steal a live owner"
  OUT=$(start "$HOST" "$(payload "$HOST-T2" startup)")
  assert_eq "$HOST: live owner kept on another thread's SessionStart" "$HOST-T1" "$(owner)"
  assert_contains "$HOST: keep logged" "KEEP host session owner=$HOST-T1 incoming=$HOST-T2" "$(cat "$LOG")"
  if [ "$HOST" = codex ]; then
    assert_contains "$HOST: KEEP notice: side threads do nothing, takeover needs operator confirmation" \
      "Bridge session $SID belongs to another host thread ($HOST-T1). If you are a /new or side thread and that thread may still be open, do nothing. Take over only when the operator confirms $HOST-T1 has exited or crashed: run bash \"$PLUGIN_DIR/scripts/resume-session.sh\"." \
      "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT")"
  else
    # No Devin takeover exists, so Devin gets no takeover notice.
    assert_eq "$HOST: no KEEP/takeover notice off Codex" "0" "$(grep -ci 'take over\|another host thread' <<<"$OUT" || true)"
  fi
  OUT=$(start "$HOST" "$(payload "$HOST-T1" resume)")
  assert_eq "$HOST: no owner notice for the owner itself" "0" "$(grep -c 'belongs to another host thread' <<<"$OUT" || true)"
  start "$HOST" "$(payload "$HOST-T1" resume)" >/dev/null
  assert_eq "$HOST: resume of the owner keeps it" "$HOST-T1" "$(owner)"

  echo "Test: $HOST owner's SessionEnd closes"
  end "$HOST" "$(payload "$HOST-T1")" >/dev/null
  assert_eq "$HOST: matching SessionEnd closes" "offline" "$(status)"
  sleep 1
  assert_eq "$HOST: matching SessionEnd: heartbeat-daemon stopped" "no" "$(hb_alive)"

  echo "Test: $HOST rebind policy — offline session rebinds"
  start "$HOST" "$(payload "$HOST-T3" startup)" >/dev/null
  assert_eq "$HOST: offline → new thread owns" "$HOST-T3" "$(owner)"
  assert_eq "$HOST: offline → active" "active" "$(status)"

  echo "Test: $HOST rebind policy — stale session rebinds"
  set_field '.status = "stale"'
  start "$HOST" "$(payload "$HOST-T4" resume)" >/dev/null
  assert_eq "$HOST: stale → new thread owns" "$HOST-T4" "$(owner)"

  echo "Test: $HOST rebind policy — active but heartbeat dead (computed stale) rebinds"
  BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$CLOSE" </dev/null >/dev/null  # stop producers
  set_field '.status = "active"'
  printf '2020-01-01T00:00:00Z' > "$SESSION_DIR/heartbeat"
  start "$HOST" "$(payload "$HOST-T5" startup)" >/dev/null
  assert_eq "$HOST: dead producer → new thread owns" "$HOST-T5" "$(owner)"

  echo "Test: $HOST rebind policy — a legacy manifest (no hostSessionId) binds"
  set_field 'del(.hostSessionId)'
  start "$HOST" "$(payload "$HOST-T6" startup)" >/dev/null
  assert_eq "$HOST: unbound active session binds" "$HOST-T6" "$(owner)"

  echo "Test: $HOST fallbacks keep the old behaviour"
  start "$HOST" NONE >/dev/null
  assert_eq "$HOST: SessionStart without stdin leaves the owner" "$HOST-T6" "$(owner)"
  start "$HOST" '{"hook_event_name":"SessionStart","source":"startup"}' >/dev/null
  assert_eq "$HOST: SessionStart without session_id leaves the owner" "$HOST-T6" "$(owner)"
  end "$HOST" NONE >/dev/null
  assert_eq "$HOST: SessionEnd without stdin closes" "offline" "$(status)"
  start "$HOST" "$(payload "$HOST-T6" resume)" >/dev/null
  end "$HOST" '{"hook_event_name":"SessionEnd"}' >/dev/null
  assert_eq "$HOST: SessionEnd without session_id closes" "offline" "$(status)"
  start "$HOST" "$(payload "$HOST-T6" resume)" >/dev/null
  end "$HOST" 'not json' >/dev/null
  assert_eq "$HOST: SessionEnd with unparseable stdin closes" "offline" "$(status)"
  start "$HOST" "$(payload "$HOST-T6" resume)" >/dev/null
  set_field 'del(.hostSessionId)'
  end "$HOST" "$(payload "$HOST-T9")" >/dev/null
  assert_eq "$HOST: SessionEnd on an unbound manifest closes" "offline" "$(status)"
done

echo ""
echo "Test: model-run resume-session.sh on Codex takes over (CODEX_THREAD_ID)"
RESUME="$PLUGIN_DIR/scripts/resume-session.sh"
start codex "$(payload owner-A startup)" >/dev/null 2>&1 || true
set_field '.hostSessionId = "owner-A" | .status = "active"'
# model shell: no BRIDGE_HOST, no hook session id, CODEX_THREAD_ID set
(cd "$PROJECT_A" && env -u BRIDGE_HOST -u BRIDGE_HOOK_SESSION_ID -u BRIDGE_HOOK_INVOKED -u CLAUDECODE CODEX_THREAD_ID=thr-new \
  BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$RESUME" </dev/null >/dev/null)
assert_eq "takeover: owner is the model's thread" "thr-new" "$(owner)"
assert_eq "takeover: active" "active" "$(status)"
assert_contains "takeover: logged" "TAKEOVER old=owner-A new=thr-new" "$(cat "$LOG")"
end codex "$(payload owner-A)" >/dev/null
assert_eq "takeover: the old owner's SessionEnd is skipped" "active" "$(status)"
end codex "$(payload thr-new)" >/dev/null
assert_eq "takeover: the new owner's SessionEnd closes" "offline" "$(status)"
start codex "$(payload thr-new resume)" >/dev/null   # back to active, owner thr-new
# a hook-run resume (via auto-join, no stdin) must not take over even if the
# hook environment carries CODEX_THREAD_ID
printf '' | env -u BRIDGE_SESSION_ID BRIDGE_HOST=codex CODEX_THREAD_ID=thr-hook BRIDGE_DIR="$BRIDGE_DIR" \
  PROJECT_DIR="$PROJECT_A" bash "$AUTO_JOIN" >/dev/null
assert_eq "hook-run resume without stdin: no takeover" "thr-new" "$(owner)"
# Claude Code / unknown model shells: no thread id → no change
(cd "$PROJECT_A" && env -u BRIDGE_HOST -u CODEX_THREAD_ID CLAUDECODE=1 \
  BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$RESUME" </dev/null >/dev/null)
assert_eq "claude-code model shell: owner unchanged" "thr-new" "$(owner)"

echo ""
echo "Test: stdin read never blocks (an open pipe that never sends EOF)"
start codex "$(payload codex-T7 startup)" >/dev/null
T0=$(date +%s)
# (process substitution: the shell does not wait for sleep, a pipeline would)
env -u BRIDGE_SESSION_ID BRIDGE_HOST=codex BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$CLOSE" < <(sleep 4)
T1=$(date +%s)
assert_eq "open pipe: close returns within 2s" "yes" "$([ $((T1 - T0)) -le 2 ] && echo yes || echo no)"
assert_eq "open pipe: no payload → old behaviour (closes)" "offline" "$(status)"

echo ""
echo "Test: claude-code ignores hook stdin (unset and claude-code)"
for H in "" claude-code; do
  L="${H:-unset}"
  start codex "$(payload owner-X startup)" >/dev/null   # bound, active
  OUT_NONE=$(start "$H" NONE)
  OUT_PAY=$(start "$H" "$(payload other-Y startup)")
  assert_eq "$L: auto-join stdout identical with and without stdin" "$OUT_NONE" "$OUT_PAY"
  assert_eq "$L: SessionStart does not rebind" "owner-X" "$(owner)"
  OUT=$(end "$H" "$(payload other-Y)")
  assert_eq "$L: mismatched SessionEnd still closes" "offline" "$(status)"
  assert_eq "$L: close stdout empty" "" "$OUT"
done

echo ""
echo "Test: a model-run join on Codex binds the joining thread (CODEX_THREAD_ID)"
# join_in <dir> <env...> — project-join.sh from a model shell; prints the manifest's hostSessionId.
join_in() {
  local D="$TEST_TMPDIR/$1"; shift
  mkdir -p "$D"
  local S
  S=$(env -u BRIDGE_HOST -u CODEX_THREAD_ID -u DEVIN_TRACEPARENT -u CHISEL_SESSION_DB -u CLAUDECODE "$@" \
    BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$D" bash "$JOIN" "$PROJECT_NAME" --role specialist --name "$(basename "$D")" </dev/null)
  jq -r '.hostSessionId // "none"' "$BRIDGE_DIR/projects/$PROJECT_NAME/sessions/$S/manifest.json"
  BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$D" bash "$CLOSE" </dev/null >/dev/null 2>&1 || true
}
assert_eq "codex model shell: owner is CODEX_THREAD_ID" "thr-1" "$(join_in j1 CODEX_THREAD_ID=thr-1)"
assert_eq "no host marker: no owner" "none" "$(join_in j2)"
assert_eq "claude-code hook (BRIDGE_HOST set): no owner" "none" "$(join_in j3 BRIDGE_HOST=claude-code CODEX_THREAD_ID=thr-3)"
assert_eq "devin model shell: no owner (no thread id marker)" "none" "$(join_in j4 DEVIN_TRACEPARENT=x)"

print_results
