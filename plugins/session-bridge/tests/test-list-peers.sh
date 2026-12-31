#!/usr/bin/env bash
# tests/test-list-peers.sh — Tests for scripts/list-peers.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTER="$PLUGIN_DIR/scripts/register.sh"
LIST_PEERS="$PLUGIN_DIR/scripts/list-peers.sh"

# Set up isolated temp dirs for testing
TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

echo "=== test-list-peers.sh ==="

# --- Test 1: No sessions ---
echo ""
echo "Test 1: No sessions directory outputs 'No active bridge sessions'"
BRIDGE_DIR="$TEST_TMPDIR/empty-bridge"
OUTPUT=$(BRIDGE_DIR="$BRIDGE_DIR" bash "$LIST_PEERS")
assert_contains "shows no sessions message" "No active bridge sessions" "$OUTPUT"

# --- Test 2: One active session ---
echo ""
echo "Test 2: One active session is listed with project name and active status"
BRIDGE_DIR="$TEST_TMPDIR/bridge"
PROJECT_A="$TEST_TMPDIR/project-alpha"
mkdir -p "$PROJECT_A"

SESSION_ID=$(BRIDGE_DIR="$BRIDGE_DIR" PROJECT_DIR="$PROJECT_A" bash "$REGISTER")
OUTPUT=$(BRIDGE_DIR="$BRIDGE_DIR" bash "$LIST_PEERS")

assert_contains "output contains session ID" "$SESSION_ID" "$OUTPUT"
assert_contains "output contains project name" "project-alpha" "$OUTPUT"
assert_contains "output contains active status" "active" "$OUTPUT"

# --- Test 3: Stale session shows stale status ---
echo ""
echo "Test 3: Stale session (heartbeat 2020-01-01) shows stale status"
STALE_ID="old123"
STALE_DIR="$BRIDGE_DIR/sessions/$STALE_ID"
mkdir -p "$STALE_DIR/inbox" "$STALE_DIR/outbox"
cat > "$STALE_DIR/manifest.json" <<EOF
{
  "sessionId": "$STALE_ID",
  "projectName": "old-project",
  "projectPath": "/tmp/old",
  "startedAt": "2020-01-01T00:00:00Z",
  "lastHeartbeat": "2020-01-01T00:00:00Z",
  "status": "active",
  "capabilities": ["query"]
}
EOF

OUTPUT=$(BRIDGE_DIR="$BRIDGE_DIR" bash "$LIST_PEERS")
assert_contains "output contains stale session ID" "$STALE_ID" "$OUTPUT"
assert_contains "output contains stale status" "stale" "$OUTPUT"
assert_contains "output contains stale project name" "old-project" "$OUTPUT"

echo ""
echo "--- project-scoped list-peers tests ---"

# Helper to kill all watcher processes in a bridge dir
kill_watchers() {
  local bridge="$1"
  for pidfile in "$bridge"/projects/*/sessions/*/watcher.pid; do
    [ -f "$pidfile" ] || continue
    kill "$(cat "$pidfile")" 2>/dev/null || true
    rm -f "$pidfile"
  done
}

V2_TMPDIR=$(mktemp -d)
V2_BRIDGE="$V2_TMPDIR/bridge"
V2_PROJ_A="$V2_TMPDIR/app-a"
V2_PROJ_B="$V2_TMPDIR/app-b"
mkdir -p "$V2_PROJ_A" "$V2_PROJ_B"

BRIDGE_DIR="$V2_BRIDGE" bash "$PLUGIN_DIR/scripts/project-create.sh" "peers-proj" > /dev/null
V2_SID_A=$(BRIDGE_DIR="$V2_BRIDGE" PROJECT_DIR="$V2_PROJ_A" bash "$PLUGIN_DIR/scripts/project-join.sh" "peers-proj" --role orchestrator --specialty "coordination")
V2_SID_B=$(BRIDGE_DIR="$V2_BRIDGE" PROJECT_DIR="$V2_PROJ_B" bash "$PLUGIN_DIR/scripts/project-join.sh" "peers-proj" --role specialist --specialty "auth, JWT")

# --- Test 4: Project sessions listed with role and specialty ---
echo ""
echo "Test 4: Project sessions listed with role and specialty columns"
OUTPUT=$(BRIDGE_DIR="$V2_BRIDGE" bash "$LIST_PEERS")
assert_contains "output shows project name" "peers-proj" "$OUTPUT"
assert_contains "output contains session A" "$V2_SID_A" "$OUTPUT"
assert_contains "output contains session B" "$V2_SID_B" "$OUTPUT"
assert_contains "output shows orchestrator role" "orchestrator" "$OUTPUT"
assert_contains "output shows specialist role" "specialist" "$OUTPUT"
assert_contains "output shows specialty" "auth, JWT" "$OUTPUT"

# --- Test 5: --project filter ---
echo ""
echo "Test 5: --project flag filters to specific project"
BRIDGE_DIR="$V2_BRIDGE" bash "$PLUGIN_DIR/scripts/project-create.sh" "other-proj" > /dev/null
OTHER_DIR="$V2_TMPDIR/other-app"
mkdir -p "$OTHER_DIR"
V2_SID_C=$(BRIDGE_DIR="$V2_BRIDGE" PROJECT_DIR="$OTHER_DIR" bash "$PLUGIN_DIR/scripts/project-join.sh" "other-proj" --role specialist)

OUTPUT=$(BRIDGE_DIR="$V2_BRIDGE" bash "$LIST_PEERS" --project "peers-proj")
assert_contains "filtered output shows peers-proj" "peers-proj" "$OUTPUT"
assert_contains "filtered output shows session A" "$V2_SID_A" "$OUTPUT"
# Session C is in other-proj, should not appear
if echo "$OUTPUT" | grep -q "$V2_SID_C"; then
  echo "  FAIL: other project session leaked through filter"; FAIL=$((FAIL + 1))
else
  echo "  PASS: other project session correctly filtered out"; PASS=$((PASS + 1))
fi

# --- Test LP-S1: list-peers displays offline status from manifest ---
echo ""
echo "Test LP-S1: offline status shown in /bridge peers output"
# Manually set a session's status to offline
TARGET_MANIFEST="$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/manifest.json"
TMP=$(mktemp "$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/manifest.XXXXXX")
jq '.status = "offline"' "$TARGET_MANIFEST" > "$TMP" && mv "$TMP" "$TARGET_MANIFEST"
OUTPUT=$(BRIDGE_DIR="$V2_BRIDGE" bash "$LIST_PEERS" --project "peers-proj")
assert_contains "displays offline" "offline" "$OUTPUT"

# --- Test LP-S2: stale status detected via lib (no heartbeat file + status=active) ---
echo ""
echo "Test LP-S2: stale status detected when status=active but no heartbeat file"
# Stop B's daemon first (status is still offline, so its EXIT trap leaves it
# alone); a live one can rewrite the heartbeat before list-peers reads it.
HB_PID_B=$(cat "$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/heartbeat-daemon.pid" 2>/dev/null || echo "")
if [ -n "$HB_PID_B" ]; then
  kill "$HB_PID_B" 2>/dev/null || true
  while kill -0 "$HB_PID_B" 2>/dev/null; do sleep 0.05; done
fi
# Flip back to active, but no heartbeat file
TMP=$(mktemp "$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/manifest.XXXXXX")
jq '.status = "active"' "$TARGET_MANIFEST" > "$TMP" && mv "$TMP" "$TARGET_MANIFEST"
rm -f "$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/heartbeat"
rm -f "$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_B/heartbeat-daemon.pid"
OUTPUT=$(BRIDGE_DIR="$V2_BRIDGE" bash "$LIST_PEERS" --project "peers-proj")
assert_contains "displays stale" "stale" "$OUTPUT"

# --- Test LP-H1: HOST column in the project-scoped table ---
echo ""
echo "Test LP-H1: HOST column shows the recorded host, or unknown"
TMP=$(mktemp "$TARGET_MANIFEST.XXXXXX")
jq '.host = "codex"' "$TARGET_MANIFEST" > "$TMP" && mv "$TMP" "$TARGET_MANIFEST"
MANIFEST_A="$V2_BRIDGE/projects/peers-proj/sessions/$V2_SID_A/manifest.json"
TMP=$(mktemp "$MANIFEST_A.XXXXXX")
jq 'del(.host)' "$MANIFEST_A" > "$TMP" && mv "$TMP" "$MANIFEST_A"
OUTPUT=$(BRIDGE_DIR="$V2_BRIDGE" bash "$LIST_PEERS" --project "peers-proj")
assert_contains "header has HOST after ROLE" "ROLE  *HOST  *STATUS" "$OUTPUT"
assert_contains "row shows codex" "specialist  *codex " "$(echo "$OUTPUT" | grep -- "$V2_SID_B")"
assert_contains "row without host shows unknown" "orchestrator  *unknown " "$(echo "$OUTPUT" | grep -- "$V2_SID_A")"

kill_watchers "$V2_BRIDGE"
rm -rf "$V2_TMPDIR"

print_results
