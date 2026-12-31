#!/usr/bin/env bash
# scripts/connect-peer.sh — Connect to a peer by sending a ping.
set -euo pipefail

TARGET_ID="$1"
# shellcheck source=lib/bridge-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bridge-dir.sh"
SENDER_ID="${BRIDGE_SESSION_ID:?BRIDGE_SESSION_ID must be set}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Resolve target manifest: project-scoped first, then legacy
TARGET_MANIFEST=""
for PM in "$BRIDGE_DIR"/projects/*/sessions/"$TARGET_ID"/manifest.json; do
  [ -f "$PM" ] || continue
  TARGET_MANIFEST="$PM"
  break
done
[ -z "$TARGET_MANIFEST" ] && TARGET_MANIFEST="$BRIDGE_DIR/sessions/$TARGET_ID/manifest.json"

if [ ! -f "$TARGET_MANIFEST" ]; then
  echo "Error: Session $TARGET_ID not found." >&2
  exit 1
fi

PEER_NAME=$(jq -r '.projectName' "$TARGET_MANIFEST")
PEER_PATH=$(jq -r '.projectPath' "$TARGET_MANIFEST")

# Check for staleness (>5 min since last heartbeat)
# Prefer heartbeat file (written by heartbeat-daemon); fall back to manifest.lastHeartbeat for legacy.
TARGET_DIR="$(dirname "$TARGET_MANIFEST")"
PEER_HB=""
if [ -f "$TARGET_DIR/heartbeat" ]; then
  PEER_HB=$(head -1 "$TARGET_DIR/heartbeat" 2>/dev/null || echo "")
fi
if [ -z "$PEER_HB" ]; then
  PEER_HB=$(jq -r '.lastHeartbeat' "$TARGET_MANIFEST")
fi
NOW_EPOCH=$(date -u +%s)
HB_EPOCH=$(date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$PEER_HB" +%s 2>/dev/null || date -u -d "$PEER_HB" +%s 2>/dev/null || echo "0")
AGE=$((NOW_EPOCH - HB_EPOCH))
if [ "$AGE" -gt 300 ]; then
  echo "Warning: Session $TARGET_ID appears stale (last active ${AGE}s ago). Connecting anyway." >&2
fi

# Send ping via send-message.sh
BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="$SENDER_ID" \
  bash "$SCRIPT_DIR/send-message.sh" "$TARGET_ID" ping "connected" > /dev/null

echo "Connected to '$PEER_NAME' ($TARGET_ID) at $PEER_PATH"
