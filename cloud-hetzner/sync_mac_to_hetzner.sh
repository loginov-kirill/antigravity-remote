#!/usr/bin/env bash
# ==============================================================================
# 1-Command MacBook -> Hetzner Germany 24/7 Migration & Sync Script
#
# Performs atomic online WAL-safe SQLite backups (`.backup`), syncs Git repos,
# Antigravity global rules/skills/projects (with macOS -> Linux path remapping),
# Lifelog & Day Copilot state, and Mac's `bridge_identity.json` pairing token
# so iPhone (`AntigravityRemote`) & Apple Watch cut over with ZERO QR re-scan!
#
# Usage:
#   ./sync_mac_to_hetzner.sh <hetzner-ip-or-host> [options]
#
# Options:
#   --user <name>           Remote service user (default: agy)
#   --ssh-key <path>        SSH private key path
#   --domain <fqdn>         Custom HTTPS domain (defaults to <ip>.sslip.io on bootstrap)
#   --repos <csv>           Comma-separated repos under ~/Projects (default: antigravity-remote,lifelog,day-copilot)
#   --include-all-repos     Sync all git repositories under ~/Projects
#   --bootstrap             Run bootstrap_hetzner_ubuntu.sh via root@<host> first
#   --skip-google-creds     Do not sync ~/.google_workspace_mcp/credentials
#   --dry-run               Print every planned step without modifying remote server
# ==============================================================================

set -euo pipefail

if [[ $# -lt 1 ]] || [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
  sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
fi

RAW_TARGET="$1"
shift

CLOUD_USER="agy"
SSH_KEY=""
AGY_DOMAIN=""
REPOS_CSV="antigravity-remote,lifelog,day-copilot"
INCLUDE_ALL_REPOS=0
RUN_BOOTSTRAP=0
SKIP_GOOGLE_CREDS=0
DRY_RUN=0
LOCAL_PROJECTS_DIR="${PROJECTS_ROOT:-$HOME/Projects}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      CLOUD_USER="${2:-agy}"
      shift 2
      ;;
    --ssh-key)
      SSH_KEY="${2:-}"
      shift 2
      ;;
    --domain)
      AGY_DOMAIN="${2:-}"
      shift 2
      ;;
    --repos)
      REPOS_CSV="${2:-}"
      shift 2
      ;;
    --include-all-repos)
      INCLUDE_ALL_REPOS=1
      shift
      ;;
    --bootstrap)
      RUN_BOOTSTRAP=1
      shift
      ;;
    --skip-google-creds)
      SKIP_GOOGLE_CREDS=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    *)
      echo "[ERROR] Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "${RAW_TARGET}" == *"@"* ]]; then
  SSH_LOGIN_USER="${RAW_TARGET%@*}"
  REMOTE_HOST="${RAW_TARGET#*@}"
else
  SSH_LOGIN_USER="${CLOUD_USER}"
  REMOTE_HOST="${RAW_TARGET}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLE_REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
if [[ -n "${SSH_KEY}" ]]; then
  SSH_OPTS+=(-i "${SSH_KEY}")
fi
RSYNC_RSH="ssh ${SSH_OPTS[*]}"

redact_secrets() {
  local s="$*"
  [[ -n "${BRIDGE_TOKEN:-}" ]] && s="${s//${BRIDGE_TOKEN}/<REDACTED_BRIDGE_TOKEN>}"
  [[ -n "${LIFELOG_TOKEN:-}" ]] && s="${s//${LIFELOG_TOKEN}/<REDACTED_LIFELOG_TOKEN>}"
  [[ -n "${RENDEZVOUS_GIST:-}" ]] && s="${s//${RENDEZVOUS_GIST}/<REDACTED_GIST_ID>}"
  printf '%s\n' "${s}"
}

run_cmd() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[DRY-RUN] $(redact_secrets "$*")"
  else
    "$@"
  fi
}

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agy_hetzner_sync.XXXXXX")"
chmod 700 "${STAGE_DIR}"
cleanup() {
  rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

echo "==> Preparing WAL-safe SQLite backups & sanitized configs in ${STAGE_DIR}..."
mkdir -p "${STAGE_DIR}/sqlite" "${STAGE_DIR}/gemini_config"

backup_sqlite_safe() {
  local src_db="$1"
  local dst_db="$2"
  if [[ -f "${src_db}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "[DRY-RUN] sqlite3 '${src_db}' \".backup '${dst_db}'\""
      : > "${dst_db}"
    else
      sqlite3 "${src_db}" ".timeout 3000" ".backup '${dst_db}'"
      chmod 600 "${dst_db}"
    fi
  fi
}

MAC_LIFELOG_DIR="$HOME/Library/Application Support/Lifelog"
MAC_COPILOT_DIR="$HOME/Library/Application Support/DayCopilot"
MAC_HUD_IDENTITY="$HOME/Library/Application Support/AntigravityHUD/bridge_identity.json"
MAC_AGY_DB="$HOME/.gemini/antigravity/conversation_summaries.db"

backup_sqlite_safe "${MAC_LIFELOG_DIR}/lifelog.sqlite" "${STAGE_DIR}/sqlite/lifelog.sqlite"
backup_sqlite_safe "${MAC_COPILOT_DIR}/day_copilot.sqlite" "${STAGE_DIR}/sqlite/day_copilot.sqlite"
backup_sqlite_safe "${MAC_AGY_DB}" "${STAGE_DIR}/sqlite/conversation_summaries.db"

BRIDGE_TOKEN=""
RENDEZVOUS_GIST=""
if [[ -f "${MAC_HUD_IDENTITY}" ]]; then
  BRIDGE_TOKEN="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("authToken",""))' "${MAC_HUD_IDENTITY}" 2>/dev/null || true)"
  RENDEZVOUS_GIST="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("gistId",""))' "${MAC_HUD_IDENTITY}" 2>/dev/null || true)"
fi

LIFELOG_TOKEN=""
if [[ -f "${MAC_LIFELOG_DIR}/auth_token.txt" ]]; then
  LIFELOG_TOKEN="$(tr -d '[:space:]' < "${MAC_LIFELOG_DIR}/auth_token.txt" || true)"
fi

# Optionally bootstrap fresh Hetzner Ubuntu 24.04 VPS via root@<REMOTE_HOST>
if [[ "${RUN_BOOTSTRAP}" -eq 1 ]]; then
  echo "==> Uploading cloud-hetzner bundle & running bootstrap_hetzner_ubuntu.sh on root@${REMOTE_HOST}..."
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "mkdir -p /root/cloud-hetzner"
  run_cmd rsync -az -e "${RSYNC_RSH}" "${SCRIPT_DIR}/" "root@${REMOTE_HOST}:/root/cloud-hetzner/"
  BOOTSTRAP_ARGS=(--user "${CLOUD_USER}")
  [[ -n "${AGY_DOMAIN}" ]] && BOOTSTRAP_ARGS+=(--domain "${AGY_DOMAIN}")
  [[ -n "${BRIDGE_TOKEN}" ]] && BOOTSTRAP_ARGS+=(--token "${BRIDGE_TOKEN}")
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "bash /root/cloud-hetzner/bootstrap_hetzner_ubuntu.sh ${BOOTSTRAP_ARGS[*]}"
fi

REMOTE_DEST="${CLOUD_USER}@${REMOTE_HOST}"
REMOTE_HOME="/home/${CLOUD_USER}"

echo "==> Syncing Antigravity Remote + cloud-hetzner bundle to ${REMOTE_DEST}:${REMOTE_HOME}/Projects/antigravity-remote..."
RSYNC_EXCLUDES=(
  --exclude '.venv'
  --exclude 'venv'
  --exclude 'node_modules'
  --exclude '__pycache__'
  --exclude '*.pyc'
  --exclude '.DS_Store'
  --exclude 'build'
  --exclude 'DerivedData'
  --exclude '.build'
)

run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "mkdir -p '${REMOTE_HOME}/Projects/antigravity-remote' '${REMOTE_HOME}/.gemini/antigravity' '${REMOTE_HOME}/.gemini/config'"
run_cmd rsync -az --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
  "${BUNDLE_REPO_ROOT}/" "${REMOTE_DEST}:${REMOTE_HOME}/Projects/antigravity-remote/"

# Build list of additional repositories to sync
declare -a REPO_LIST=()
if [[ "${INCLUDE_ALL_REPOS}" -eq 1 ]] && [[ -d "${LOCAL_PROJECTS_DIR}" ]]; then
  while IFS= read -r dir; do
    rname="$(basename "${dir}")"
    [[ "${rname}" == "antigravity-remote"* ]] && continue
    [[ -e "${dir}/.git" ]] && REPO_LIST+=("${rname}")
  done < <(find "${LOCAL_PROJECTS_DIR}" -mindepth 1 -maxdepth 1 -type d | sort)
else
  IFS=',' read -r -a RAW_REPOS <<< "${REPOS_CSV}"
  for r in "${RAW_REPOS[@]}"; do
    r_trim="$(echo "${r}" | xargs)"
    [[ -z "${r_trim}" || "${r_trim}" == "antigravity-remote" ]] && continue
    REPO_LIST+=("${r_trim}")
  done
fi

for repo in "${REPO_LIST[@]}"; do
  src_repo="${LOCAL_PROJECTS_DIR}/${repo}"
  if [[ -d "${src_repo}" ]]; then
    echo "==> Syncing repository '${repo}'..."
    run_cmd rsync -az --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
      "${src_repo}/" "${REMOTE_DEST}:${REMOTE_HOME}/Projects/${repo}/"
  else
    echo "[WARN] Skipping missing local repository: ${src_repo}"
  fi
done

# Sync ~/.gemini/config (global GEMINI.md, skills, and path-remapped projects/*.json)
if [[ -d "$HOME/.gemini/config" ]]; then
  echo "==> Staging & remapping ~/.gemini/config workspace URIs for Linux..."
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    rsync -a --exclude 'browser_recordings' --exclude '*.lock' "$HOME/.gemini/config/" "${STAGE_DIR}/gemini_config/"
    python3 - "${STAGE_DIR}/gemini_config/projects" "$HOME/Projects" "${REMOTE_HOME}/Projects" <<'PY'
import pathlib, sys
proj_dir = pathlib.Path(sys.argv[1])
mac_prefix = sys.argv[2]
linux_prefix = sys.argv[3]
if proj_dir.is_dir():
    for jf in proj_dir.glob("*.json"):
        txt = jf.read_text(encoding="utf-8", errors="replace")
        updated = txt.replace(mac_prefix, linux_prefix)
        if updated != txt:
            jf.write_text(updated, encoding="utf-8")
PY
  fi
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/gemini_config/" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/config/"
fi

# Sync WAL-safe SQLite databases & Lifelog transcripts
if [[ -f "${STAGE_DIR}/sqlite/lifelog.sqlite" ]]; then
  echo "==> Uploading WAL-safe Lifelog SQLite database & transcripts..."
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/lifelog.sqlite" "${REMOTE_DEST}:/var/lib/antigravity-cloud/lifelog/lifelog.sqlite"
fi
if [[ -d "${MAC_LIFELOG_DIR}/transcripts" ]]; then
  run_cmd rsync -az -e "${RSYNC_RSH}" "${MAC_LIFELOG_DIR}/transcripts/" "${REMOTE_DEST}:/var/lib/antigravity-cloud/lifelog/transcripts/"
fi
if [[ -f "${STAGE_DIR}/sqlite/day_copilot.sqlite" ]]; then
  echo "==> Uploading WAL-safe Day Copilot SQLite database..."
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/day_copilot.sqlite" "${REMOTE_DEST}:/var/lib/antigravity-cloud/day-copilot/day_copilot.sqlite"
fi
if [[ -f "${MAC_COPILOT_DIR}/config.json" ]]; then
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    sed "s|$HOME/Projects|${REMOTE_HOME}/Projects|g; s|$HOME|${REMOTE_HOME}|g" \
      "${MAC_COPILOT_DIR}/config.json" > "${STAGE_DIR}/day_copilot_config.json"
    chmod 600 "${STAGE_DIR}/day_copilot_config.json"
  fi
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/day_copilot_config.json" "${REMOTE_DEST}:/var/lib/antigravity-cloud/day-copilot/config.json"
fi
if [[ -f "${STAGE_DIR}/sqlite/conversation_summaries.db" ]]; then
  echo "==> Uploading historical Antigravity conversation_summaries.db archive..."
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/conversation_summaries.db" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/antigravity/conversation_summaries.db"
fi

# Optional Google Workspace OAuth credentials for Lifelog GDrive mirror & Day Copilot Calendar
if [[ "${SKIP_GOOGLE_CREDS}" -eq 0 ]] && [[ -d "$HOME/.google_workspace_mcp/credentials" ]]; then
  echo "==> Syncing Google Workspace OAuth credentials (0600)..."
  run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "mkdir -p -m 700 '${REMOTE_HOME}/.google_workspace_mcp/credentials'"
  run_cmd rsync -az --chmod=F600,D700 -e "${RSYNC_RSH}" \
    "$HOME/.google_workspace_mcp/credentials/" "${REMOTE_DEST}:${REMOTE_HOME}/.google_workspace_mcp/credentials/"
fi

# Sync Mac pairing identity (`bridge_identity.json` + `/etc/antigravity-cloud/cloud.env`) & restart services
echo "==> Syncing Zero-QR pairing identity & restarting 24/7 systemd services..."
if [[ -n "${BRIDGE_TOKEN}" ]]; then
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    cat > "${STAGE_DIR}/bridge_identity.json" <<EOF
{
  "authToken": "${BRIDGE_TOKEN}",
  "gistId": "${RENDEZVOUS_GIST}"
}
EOF
    chmod 600 "${STAGE_DIR}/bridge_identity.json"
  fi
  run_cmd rsync -az --chmod=F600 -e "${RSYNC_RSH}" \
    "${STAGE_DIR}/bridge_identity.json" "${REMOTE_DEST}:/var/lib/antigravity-cloud/bridge/bridge_identity.json"
fi

if [[ "${SSH_LOGIN_USER}" == "root" ]] || [[ "${RUN_BOOTSTRAP}" -eq 1 ]]; then
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "
    set -e
    if [ -f /etc/antigravity-cloud/cloud.env ]; then
      [ -n '${BRIDGE_TOKEN}' ] && sed -i 's|^BRIDGE_AUTH_TOKEN=.*|BRIDGE_AUTH_TOKEN=${BRIDGE_TOKEN}|' /etc/antigravity-cloud/cloud.env
      [ -n '${RENDEZVOUS_GIST}' ] && sed -i 's|^RENDEZVOUS_GIST_ID=.*|RENDEZVOUS_GIST_ID=${RENDEZVOUS_GIST}|' /etc/antigravity-cloud/cloud.env
      [ -n '${LIFELOG_TOKEN}' ] && sed -i 's|^LIFELOG_AUTH_TOKEN=.*|LIFELOG_AUTH_TOKEN=${LIFELOG_TOKEN}|' /etc/antigravity-cloud/cloud.env
      [ -n '${AGY_DOMAIN}' ] && sed -i 's|^AGY_DOMAIN=.*|AGY_DOMAIN=${AGY_DOMAIN}|; s|^PUBLIC_BRIDGE_URL=.*|PUBLIC_BRIDGE_URL=https://${AGY_DOMAIN}|' /etc/antigravity-cloud/cloud.env
    fi
    [ -n '${LIFELOG_TOKEN}' ] && printf '%s\n' '${LIFELOG_TOKEN}' > /var/lib/antigravity-cloud/lifelog/auth_token.txt && chown '${CLOUD_USER}:${CLOUD_USER}' /var/lib/antigravity-cloud/lifelog/auth_token.txt && chmod 600 /var/lib/antigravity-cloud/lifelog/auth_token.txt
    systemctl daemon-reload
    systemctl restart agy-keyring-unlock.service agy-linux-bridge.service lifelog-cloud-daemon.service day-copilot-cloud.service caddy.service
    sleep 2
    systemctl --no-pager --full status agy-linux-bridge.service lifelog-cloud-daemon.service day-copilot-cloud.service | grep -E 'Loaded:|Active:'
  "
fi

echo "==> Verifying remote Antigravity CLI login & bridge health..."
run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "
  export PATH=\"\$HOME/.local/bin:\$PATH\"
  echo -n 'agy CLI version: ' && agy --version || true
  echo -n 'agy auth status: ' && (agy login --status || echo 'Run: agy login --no-browser')
  curl -fsSL http://127.0.0.1:17389/api/ping && echo ''
"

echo "==> Migration & sync to ${REMOTE_HOST} finished!"
