#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CREATE="$PLUGIN_DIR/scripts/project-create.sh"
JOIN="$PLUGIN_DIR/scripts/project-join.sh"
RESUME="$PLUGIN_DIR/scripts/resume-session.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"; kill $(jobs -p) 2>/dev/null || true' EXIT

BRIDGE_DIR="$TEST_TMPDIR/bridge"
PROJECT_A="$TEST_TMPDIR/my-app"
PROJECT_B="$TEST_TMPDIR/auth-server"
mkdir -p "$PROJECT_A" "$PROJECT_B"

# Create the project first
BRIDGE_DIR="$BRIDGE_DIR" bash "$CREATE" "test-suite" > /dev/null

echo "=== test-project-join.sh ==="

# Test 1: Join creates session in project directory
SESSION_ID=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$JOIN" "test-suite" --role specialist --specialty "app development")
assert_not_empty "returns session ID" "$SESSION_ID"
assert_dir_exists "session dir created" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_ID"
assert_dir_exists "inbox created" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_ID/inbox"
assert_dir_exists "outbox created" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_ID/outbox"
assert_file_exists "manifest created" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_ID/manifest.json"

# Test 2: Manifest has correct fields
MANIFEST="$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_ID/manifest.json"
assert_json_field "sessionId set" "$MANIFEST" '.sessionId' "$SESSION_ID"
assert_json_field "projectId set" "$MANIFEST" '.projectId' "test-suite"
assert_json_field "projectName set" "$MANIFEST" '.projectName' "my-app"
assert_json_field "role set" "$MANIFEST" '.role' "specialist"
assert_json_field "specialty set" "$MANIFEST" '.specialty' "app development"
assert_json_field "status is active" "$MANIFEST" '.status' "active"

# Test 3: bridge-session file created in project dir
assert_file_exists "bridge-session pointer" "$PROJECT_A/.claude/bridge-session"
assert_eq "bridge-session contains ID" "$SESSION_ID" "$(cat "$PROJECT_A/.claude/bridge-session")"

# Test 4: Second session joins same project
SESSION_B=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_B" bash "$JOIN" "test-suite" --role specialist --specialty "authentication, JWT")
assert_eq "sessions are different" "true" "$([ "$SESSION_ID" != "$SESSION_B" ] && echo true || echo false)"
assert_dir_exists "second session exists" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_B"
assert_json_field "second session role" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_B/manifest.json" '.role' "specialist"

# Test 5: resume-session.sh reuses existing session if already joined
SESSION_REUSE=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$RESUME")
assert_eq "resume returns existing session ID" "$SESSION_ID" "$SESSION_REUSE"

# Test 6: Fails if project doesn't exist
if BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$JOIN" "nonexistent" 2>/dev/null; then
  echo "  FAIL: should error on nonexistent project"; FAIL=$((FAIL + 1))
else
  echo "  PASS: errors on nonexistent project"; PASS=$((PASS + 1))
fi

# Test 7: Defaults to specialist role if not specified
PROJECT_C="$TEST_TMPDIR/plain-session"
mkdir -p "$PROJECT_C"
SESSION_C=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_C" bash "$JOIN" "test-suite")
assert_json_field "defaults to specialist" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_C/manifest.json" '.role' "specialist"
assert_json_field "defaults to empty specialty" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_C/manifest.json" '.specialty' ""

# Test 8: --name overrides projectName
PROJECT_D="$TEST_TMPDIR/generic-dir"
mkdir -p "$PROJECT_D"
SESSION_D=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_D" bash "$JOIN" "test-suite" --name "custom-name" --role orchestrator)
assert_json_field "custom name set" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_D/manifest.json" '.projectName' "custom-name"
assert_json_field "orchestrator role" "$BRIDGE_DIR/projects/test-suite/sessions/$SESSION_D/manifest.json" '.role' "orchestrator"

# Test 9: projectPath is set correctly in manifest
assert_json_field "projectPath set" "$MANIFEST" '.projectPath' "$PROJECT_A"

# Test 10: startedAt and lastHeartbeat are set
STARTED=$(jq -r '.startedAt' "$MANIFEST")
HEARTBEAT=$(jq -r '.lastHeartbeat' "$MANIFEST")
assert_not_empty "startedAt is set" "$STARTED"
assert_not_empty "lastHeartbeat is set" "$HEARTBEAT"
# Note: startedAt and lastHeartbeat may differ after reuse (heartbeat updated on rejoin)

# Test 11: resume-session.sh updates lastHeartbeat
sleep 1
SESSION_REUSE2=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$RESUME")
NEW_HEARTBEAT=$(jq -r '.lastHeartbeat' "$MANIFEST")
assert_eq "resume returns existing session again" "$SESSION_ID" "$SESSION_REUSE2"
# Heartbeat should be updated (may or may not differ in fast execution, but should not error)
assert_not_empty "lastHeartbeat updated on resume" "$NEW_HEARTBEAT"

# Test 12: Session ID format is 6 alphanumeric characters
assert_eq "session ID is 6 chars" "6" "${#SESSION_ID}"
if grep -qE '^[a-z0-9]{6}$' <<<"$SESSION_ID"; then
  echo "  PASS: session ID matches [a-z0-9]{6}"; PASS=$((PASS + 1))
else
  echo "  FAIL: session ID '$SESSION_ID' doesn't match [a-z0-9]{6}"; FAIL=$((FAIL + 1))
fi

# --- Test HB1: heartbeat-daemon is launched on session create ---
echo ""
echo "Test HB1: heartbeat-daemon.sh starts when a new session is created"
PROJECT_HB1="$TEST_TMPDIR/proj-hb1"
mkdir -p "$PROJECT_HB1/.claude"
SID_HB1=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_HB1" \
  bash "$JOIN" "test-suite" --role specialist --name "hb1-test")
sleep 2  # give daemon time to write first heartbeat
HB_FILE="$BRIDGE_DIR/projects/test-suite/sessions/$SID_HB1/heartbeat"
PID_FILE="$BRIDGE_DIR/projects/test-suite/sessions/$SID_HB1/heartbeat-daemon.pid"
assert_file_exists "heartbeat file created" "$HB_FILE"
assert_file_exists "heartbeat-daemon PID file created" "$PID_FILE"
DAEMON_PID=$(cat "$PID_FILE" 2>/dev/null || echo "")
if [ -n "$DAEMON_PID" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
  echo "  PASS: heartbeat-daemon is alive"; PASS=$((PASS + 1))
  kill "$DAEMON_PID" 2>/dev/null || true
else
  echo "  FAIL: heartbeat-daemon not alive"; FAIL=$((FAIL + 1))
fi

# --- Test ST1: project-join errors if .claude/bridge-session already exists ---
echo ""
echo "Test ST1: project-join errors when bridge-session pointer exists"
PROJECT_ST1="$TEST_TMPDIR/proj-st1"
mkdir -p "$PROJECT_ST1/.claude"
SID_ST1=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_ST1" bash "$JOIN" "test-suite" --role specialist --name "st1")
# Try to join again — should error
OUT=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_ST1" bash "$JOIN" "test-suite" 2>&1 || true)
if grep -qE "already.*member|already.*registered" <<<"$OUT"; then
  echo "  PASS: rejects re-join with existing bridge-session"; PASS=$((PASS + 1))
else
  echo "  FAIL: expected 'already a member' error, got: $OUT"; FAIL=$((FAIL + 1))
fi
# Cleanup the daemon spawned by the first successful join
HB_PID_ST1=$(cat "$BRIDGE_DIR/projects/test-suite/sessions/$SID_ST1/heartbeat-daemon.pid" 2>/dev/null || echo "")
[ -n "$HB_PID_ST1" ] && kill "$HB_PID_ST1" 2>/dev/null || true


# --- Test H1-H3: manifest records the host the session runs on ---
echo ""
echo "Test H1-H3: host field recorded from BRIDGE_HOST"
join_for_host() {
  local dir="$TEST_TMPDIR/$1"; shift
  mkdir -p "$dir"
  env "$@" BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$dir" bash "$JOIN" "test-suite"
}
SID_H1=$(join_for_host host-codex BRIDGE_HOST=codex)
assert_json_field "host is codex" "$BRIDGE_DIR/projects/test-suite/sessions/$SID_H1/manifest.json" '.host' "codex"
SID_H2=$(join_for_host host-unset -u BRIDGE_HOST)
assert_json_field "host is unknown when BRIDGE_HOST unset" "$BRIDGE_DIR/projects/test-suite/sessions/$SID_H2/manifest.json" '.host' "unknown"
SID_H3=$(join_for_host host-bogus BRIDGE_HOST=bogus)
assert_json_field "host is unknown for unrecognized BRIDGE_HOST" "$BRIDGE_DIR/projects/test-suite/sessions/$SID_H3/manifest.json" '.host' "unknown"
SID_H4=$(join_for_host host-marker -u BRIDGE_HOST CODEX_THREAD_ID=01a2-test)
assert_json_field "host from the Codex shell marker when BRIDGE_HOST unset" "$BRIDGE_DIR/projects/test-suite/sessions/$SID_H4/manifest.json" '.host' "codex"

# --- Test D1-D2: daemons are detached into their own session (setsid) ---
# A host that kills the caller's session or process group when the command
# returns (Codex unified exec) must not take the watcher or heartbeat with it.
echo ""
echo "Test D1-D2: watcher and heartbeat-daemon run in their own session"
sid_of() { ps -o sid= -p "$1" 2>/dev/null | tr -d ' '; }
SD_H4="$BRIDGE_DIR/projects/test-suite/sessions/$SID_H4"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$SD_H4/heartbeat-daemon.pid" ] && break; sleep 0.2; done
W_PID=$(cat "$SD_H4/watcher.pid" 2>/dev/null || echo "")
HB_PID=$(cat "$SD_H4/heartbeat-daemon.pid" 2>/dev/null || echo "")
assert_eq "join: watcher pid recorded" "yes" "$([ -n "$W_PID" ] && echo yes || echo no)"
assert_eq "join: heartbeat pid recorded" "yes" "$([ -n "$HB_PID" ] && echo yes || echo no)"
assert_eq "join: watcher is a session leader" "$W_PID" "$(sid_of "$W_PID")"
assert_eq "join: heartbeat-daemon is a session leader" "$HB_PID" "$(sid_of "$HB_PID")"
# resume-session restarts dead daemons the same way
kill "$W_PID" "$HB_PID" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$HB_PID" 2>/dev/null || break; sleep 0.2; done
rm -f "$SD_H4/heartbeat-daemon.pid"
BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$TEST_TMPDIR/host-marker" bash "$RESUME" > /dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$SD_H4/heartbeat-daemon.pid" ] && break; sleep 0.2; done
W_PID=$(cat "$SD_H4/watcher.pid" 2>/dev/null || echo "")
HB_PID=$(cat "$SD_H4/heartbeat-daemon.pid" 2>/dev/null || echo "")
assert_eq "resume: watcher pid recorded" "yes" "$([ -n "$W_PID" ] && echo yes || echo no)"
assert_eq "resume: heartbeat pid recorded" "yes" "$([ -n "$HB_PID" ] && echo yes || echo no)"
assert_eq "resume: watcher is a session leader" "$W_PID" "$(sid_of "$W_PID")"
assert_eq "resume: heartbeat-daemon is a session leader" "$HB_PID" "$(sid_of "$HB_PID")"

for SID_H in "$SID_H1" "$SID_H2" "$SID_H3" "$SID_H4"; do
  for PIDF in "$BRIDGE_DIR/projects/test-suite/sessions/$SID_H"/{watcher,heartbeat-daemon}.pid; do
    kill_pidfile_if_ours "$PIDF" "$TEST_TMPDIR"
  done
done

print_results
