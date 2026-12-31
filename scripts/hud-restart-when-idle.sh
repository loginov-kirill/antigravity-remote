#!/bin/bash
# Restart AntigravityHUD as soon as no Claude Code turn is in flight.
#
# A HUD restart severs the stdio pipes of every Claude Code session started from
# the phone, so this waits for `runningCount` to reach 0 before killing it. Logs
# to /tmp/hud-restart-when-idle.log and never prints the bridge auth token.

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IDENTITY="$HOME/Library/Application Support/AntigravityHUD/bridge_identity.json"
LOG=/tmp/hud-restart-when-idle.log
PORT="${HUD_BRIDGE_PORT:-17389}"
POLL_SECONDS="${POLL_SECONDS:-20}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-7200}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

running_count() {
  local token
  token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("authToken",""))' "$IDENTITY" 2>/dev/null)"
  [ -z "$token" ] && { echo "-1"; return; }
  curl -s -m 5 -H "Authorization: Bearer $token" "http://127.0.0.1:${PORT}/api/status?lite=1" 2>/dev/null \
    | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("runningCount", -1))
except Exception:
    print(-1)' 2>/dev/null
}

log "watching for an idle moment (poll ${POLL_SECONDS}s, give up after ${MAX_WAIT_SECONDS}s)"
waited=0
while [ "$waited" -lt "$MAX_WAIT_SECONDS" ]; do
  count="$(running_count)"
  if [ "$count" = "0" ]; then
    log "no turns in flight, restarting the notch app"
    make -C "$REPO_DIR/antigravity-hud" restart FORCE=1 >> "$LOG" 2>&1
    log "restart finished with status $?"
    exit 0
  fi
  log "still busy (runningCount=$count), waiting"
  sleep "$POLL_SECONDS"
  waited=$((waited + POLL_SECONDS))
done

log "gave up after ${MAX_WAIT_SECONDS}s, the notch app was never idle and was left running"
exit 1
