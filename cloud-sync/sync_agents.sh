#!/usr/bin/env bash
# ==============================================================================
# MacBook <-> 24/7 Cloud Runtime Partitioner & Agent Sync Wrapper
#
# Examples:
#   ./cloud-sync/sync_agents.sh audit
#   ./cloud-sync/sync_agents.sh sync --cloud-host agy@<SERVER_HOST> --dry-run
#   ./cloud-sync/sync_agents.sh sync --cloud-host agy@<SERVER_HOST>
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Hard-block any accidental SSH forwarding of Agent Chrome CDP port :9222 (Law #9)
for arg in "$@"; do
  if [[ "${arg}" == *"9222:127.0.0.1:9222"* ]] || [[ "${arg}" == *":9222"* && "${arg}" == *"-"* ]]; then
    echo "[POLICY_VIOLATION] Forwarding Agent Chrome CDP port :9222 across hosts is forbidden." >&2
    exit 2
  fi
done

exec python3 "${SCRIPT_DIR}/mac_cloud_sync.py" "$@"
