#!/usr/bin/env bash
# ==============================================================================
# Fail-Closed Chrome Executable Guard (`FLOW_CHROME_EXECUTABLE`)
#
# Prevents third-party or workspace MCP helpers (`browser_stealth.js`, `google_flow`)
# from ever spawning an unproxied standalone Chrome process outside
# `agent-chrome-xvfb.service` if CDP `:9222` is briefly restarting.
# ==============================================================================

set -euo pipefail

CDP_PORT="${FLOW_CDP_PORT:-9222}"
if curl -fsSL --max-time 2 "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
  exit 0
fi

echo "[platform-ban-guard] Refusing to spawn standalone Chrome outside agent-chrome-xvfb.service (CDP 127.0.0.1:${CDP_PORT} offline)." >&2
exit 1
