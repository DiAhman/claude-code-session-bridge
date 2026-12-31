#!/usr/bin/env bash
# scripts/lib/bridge-dir.sh — the one place BRIDGE_DIR is defaulted. Sourced
# by every script and lib that reads it.
#
# Trailing slashes are stripped so every path built from BRIDGE_DIR is spelled
# one way: a heartbeat-daemon is matched on its exact session-dir argument, and
# `BRIDGE_DIR=<dir>/` would otherwise build `<dir>//projects/…`, miss the
# running daemon, and leave one that close-session under `<dir>` cannot find.
# The default (~/.claude/session-bridge) is unchanged byte for byte.
BRIDGE_DIR="${BRIDGE_DIR:-$HOME/.claude/session-bridge}"
while [ "${#BRIDGE_DIR}" -gt 1 ] && [ "${BRIDGE_DIR%/}" != "$BRIDGE_DIR" ]; do
  BRIDGE_DIR="${BRIDGE_DIR%/}"
done
