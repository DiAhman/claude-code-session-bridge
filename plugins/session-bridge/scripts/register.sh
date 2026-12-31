#!/usr/bin/env bash
# scripts/register.sh — Register this session as a bridge peer.
# Env: BRIDGE_DIR (default: ~/.claude/session-bridge), PROJECT_DIR (default: pwd)
# Outputs: session ID to stdout
# If a bridge session already exists for this project, reuses it.
set -euo pipefail

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required. Install with: brew install jq (macOS) or apt install jq (Linux)" >&2; exit 1; }

# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"
PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
PROJECT_NAME=$(basename "$PROJECT_DIR")
BRIDGE_SESSION_FILE="$PROJECT_DIR/.claude/bridge-session"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/host.sh
source "$SCRIPT_DIR/lib/host.sh"

# Reuse existing session if the bridge-session file exists and points to a valid session
if [ -f "$BRIDGE_SESSION_FILE" ]; then
  EXISTING_ID=$(cat "$BRIDGE_SESSION_FILE")
  EXISTING_DIR="$BRIDGE_DIR/sessions/$EXISTING_ID"

  if [ -d "$EXISTING_DIR" ] && [ -f "$EXISTING_DIR/manifest.json" ]; then
    # Update heartbeat and reuse
    NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    TMP=$(mktemp "$EXISTING_DIR/manifest.XXXXXX")
    jq --arg hb "$NOW" '.lastHeartbeat = $hb' "$EXISTING_DIR/manifest.json" > "$TMP" \
      && mv "$TMP" "$EXISTING_DIR/manifest.json" \
      || { rm -f "$TMP"; exit 1; }
    echo -n "$EXISTING_ID"
    exit 0
  fi
fi

# Create new session
SESSION_ID=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | cut -c1-6)

SESSION_DIR="$BRIDGE_DIR/sessions/$SESSION_ID"
mkdir -p "$SESSION_DIR/inbox" "$SESSION_DIR/outbox"

NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
MANIFEST_TMP=$(mktemp "$SESSION_DIR/manifest.XXXXXX")
jq -n \
  --arg sid "$SESSION_ID" \
  --arg pname "$PROJECT_NAME" \
  --arg ppath "$PROJECT_DIR" \
  --arg now "$NOW" \
  --arg host "$(bridge_host_recorded)" \
  '{
    sessionId: $sid,
    projectName: $pname,
    projectPath: $ppath,
    startedAt: $now,
    lastHeartbeat: $now,
    status: "active",
    host: $host,
    capabilities: ["query", "context-dump", "conversation"]
  }' > "$MANIFEST_TMP" || { rm -f "$MANIFEST_TMP"; exit 1; }
mv "$MANIFEST_TMP" "$SESSION_DIR/manifest.json" || { rm -f "$MANIFEST_TMP"; exit 1; }

mkdir -p "$PROJECT_DIR/.claude"
BS_TMP=$(mktemp "$PROJECT_DIR/.claude/bridge-session.XXXXXX")
echo -n "$SESSION_ID" > "$BS_TMP"
mv "$BS_TMP" "$BRIDGE_SESSION_FILE"

if [ -n "${CLAUDE_ENV_FILE:-}" ]; then
  echo "BRIDGE_SESSION_ID=$SESSION_ID" >> "$CLAUDE_ENV_FILE"
fi

echo -n "$SESSION_ID"
