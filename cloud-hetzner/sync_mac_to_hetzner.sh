#!/usr/bin/env bash
# ==============================================================================
# 1-Command MacBook -> 24/7 Ubuntu 24.04 Cloud Migration & Sync Script
# Provider-agnostic: Netcup RS 4000/8000, Contabo Cloud VPS/VDS, or Hetzner.
#
# Migrates:
# 1. Atomic online WAL-safe SQLite backups (`.backup`) for Lifelog, DayCopilot & Antigravity history
# 2. Non-macOS MCP repositories (`social-media` / Google Flow, `telegram-tdlib-manager` + `tdlib_data`,
#    `travel-booking-mcp`, `hcmc-gear-sale`, `stores-monetization-mcp`, `eng-live-mcp`, `customs_declarant`)
#    and `~/.gemini/antigravity/scratch/{cognee-memory,gmail-triage,growth-analytics-mcp,whatsapp-mcp}`
# 3. `mcp_sidecar_migrator.py` rewriting `~/.gemini/config/{mcp_config.json,hooks.json,projects,sidecars}`
#    + registering global `platform-ban-guard` `PreToolUse` hook + patching Cognee Linux shell scripts
# 4. Native Linux `.venv` (`uv venv` / `pip`) & `npm install` rebuilds on the remote server
# 5. Zero Cross-OS Cookie Replay (`platform-ban-guard` Laws #7 & #9): NEVER copies macOS Chrome profiles
#    or `.*_session_state.json` cookies into Linux X11 Chrome; use SSH-tunneled VNC (`127.0.0.1:5901`) once.
#
# Usage:
#   ./sync_mac_to_hetzner.sh <server-ip-or-host> [options]
#
# Options:
#   --user <name>           Remote service user (default: agy)
#   --ssh-key <path>        SSH private key path
#   --domain <fqdn>         Custom HTTPS domain (defaults to <ip>.sslip.io on bootstrap)
#   --chrome-proxy <url>    Static residential ISP proxy (`http://user:pass@ip:port` or `socks5://...`)
#   --repos <csv>           Override default comma-separated repos under ~/Projects
#   --include-all-repos     Sync all git repositories under ~/Projects
#   --bootstrap             Run bootstrap_hetzner_ubuntu.sh via root@<host> first
#   --skip-venv-rebuild     Skip rebuilding Linux Python .venvs / Node dependencies
#   --skip-google-creds     Do not sync ~/.google_workspace_mcp/credentials
#   --dry-run               Preview all planned steps (redacting tokens) with zero remote changes
# ==============================================================================

set -euo pipefail

if [[ $# -lt 1 ]] || [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
  sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
fi

RAW_TARGET="$1"
shift

CLOUD_USER="agy"
SSH_KEY=""
AGY_DOMAIN=""
CHROME_PROXY=""
DEFAULT_REPOS="antigravity-remote,lifelog,day-copilot,personal-cfo,relocation,social-media,telegram-tdlib-manager,travel-booking-mcp,hcmc-gear-sale,stores-monetization-mcp,eng-live-mcp,platform"
REPOS_CSV="${DEFAULT_REPOS}"
INCLUDE_ALL_REPOS=0
RUN_BOOTSTRAP=0
SKIP_VENV_REBUILD=0
SKIP_GOOGLE_CREDS=0
DRY_RUN=0
LOCAL_PROJECTS_DIR="${PROJECTS_ROOT:-$HOME/Projects}"
SCRATCH_MODULES=("cognee-memory" "gmail-triage" "growth-analytics-mcp" "whatsapp-mcp")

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
    --chrome-proxy)
      CHROME_PROXY="${2:-}"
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
    --skip-venv-rebuild)
      SKIP_VENV_REBUILD=1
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
LOCAL_MAC_HOME="${HOME%/}"
REMOTE_HOME="/home/${CLOUD_USER}"

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
if [[ -n "${SSH_KEY}" ]]; then
  SSH_OPTS+=(-i "${SSH_KEY}")
fi
RSYNC_RSH="ssh ${SSH_OPTS[*]}"

BRIDGE_TOKEN=""
RENDEZVOUS_GIST=""
LIFELOG_TOKEN=""

redact_secrets() {
  local s="$*"
  [[ -n "${BRIDGE_TOKEN}" ]] && s="${s//${BRIDGE_TOKEN}/<REDACTED_BRIDGE_TOKEN>}"
  [[ -n "${LIFELOG_TOKEN}" ]] && s="${s//${LIFELOG_TOKEN}/<REDACTED_LIFELOG_TOKEN>}"
  [[ -n "${RENDEZVOUS_GIST}" ]] && s="${s//${RENDEZVOUS_GIST}/<REDACTED_GIST_ID>}"
  [[ -n "${CHROME_PROXY}" ]] && s="${s//${CHROME_PROXY}/<REDACTED_CHROME_PROXY>}"
  printf '%s\n' "${s}"
}

run_cmd() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[DRY-RUN] $(redact_secrets "$*")"
  else
    "$@"
  fi
}

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agy_cloud_sync.XXXXXX")"
chmod 700 "${STAGE_DIR}"
cleanup() {
  rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

echo "==> [1/7] Creating WAL-safe SQLite backups & staging sanitized Linux configs..."
mkdir -p "${STAGE_DIR}/sqlite" "${STAGE_DIR}/gemini_config" "${STAGE_DIR}/cli_dir"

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

MAC_LIFELOG_DIR="${LOCAL_MAC_HOME}/Library/Application Support/Lifelog"
MAC_COPILOT_DIR="${LOCAL_MAC_HOME}/Library/Application Support/DayCopilot"
MAC_HUD_IDENTITY="${LOCAL_MAC_HOME}/Library/Application Support/AntigravityHUD/bridge_identity.json"
MAC_AGY_DB="${LOCAL_MAC_HOME}/.gemini/antigravity/conversation_summaries.db"

backup_sqlite_safe "${MAC_LIFELOG_DIR}/lifelog.sqlite" "${STAGE_DIR}/sqlite/lifelog.sqlite"
backup_sqlite_safe "${MAC_COPILOT_DIR}/day_copilot.sqlite" "${STAGE_DIR}/sqlite/day_copilot.sqlite"
backup_sqlite_safe "${MAC_AGY_DB}" "${STAGE_DIR}/sqlite/conversation_summaries.db"

if [[ -f "${MAC_HUD_IDENTITY}" ]]; then
  BRIDGE_TOKEN="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("authToken",""))' "${MAC_HUD_IDENTITY}" 2>/dev/null || true)"
  RENDEZVOUS_GIST="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("gistId",""))' "${MAC_HUD_IDENTITY}" 2>/dev/null || true)"
fi
if [[ -f "${MAC_LIFELOG_DIR}/auth_token.txt" ]]; then
  LIFELOG_TOKEN="$(tr -d '[:space:]' < "${MAC_LIFELOG_DIR}/auth_token.txt" || true)"
fi

# Optionally bootstrap fresh Ubuntu 24.04 VPS via root@<REMOTE_HOST>
if [[ "${RUN_BOOTSTRAP}" -eq 1 ]]; then
  echo "==> [2/7] Uploading cloud-hetzner bundle & running bootstrap_hetzner_ubuntu.sh on root@${REMOTE_HOST}..."
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "mkdir -p /root/cloud-hetzner"
  run_cmd rsync -az -e "${RSYNC_RSH}" "${SCRIPT_DIR}/" "root@${REMOTE_HOST}:/root/cloud-hetzner/"
  BOOTSTRAP_ARGS=(--user "${CLOUD_USER}")
  [[ -n "${AGY_DOMAIN}" ]] && BOOTSTRAP_ARGS+=(--domain "${AGY_DOMAIN}")
  [[ -n "${BRIDGE_TOKEN}" ]] && BOOTSTRAP_ARGS+=(--token "${BRIDGE_TOKEN}")
  [[ -n "${CHROME_PROXY}" ]] && BOOTSTRAP_ARGS+=(--chrome-proxy "${CHROME_PROXY}")
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "bash /root/cloud-hetzner/bootstrap_hetzner_ubuntu.sh ${BOOTSTRAP_ARGS[*]}"
fi

REMOTE_DEST="${CLOUD_USER}@${REMOTE_HOST}"

# STRICT platform-ban-guard Laws #7 & #9 exclusions:
# Never sync macOS Mach-O `.venv` binaries, macOS Chrome profiles (`google-flow-chrome`, `agent-chrome`),
# or cross-OS social session cookie dumps (`.*_session_state.json`, `.*_session_backup.json`).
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
  --exclude '.*_session_state.json'
  --exclude '.*_session_backup.json'
  --exclude '*session_state*.json'
  --exclude '*session_backup*.json'
  --exclude 'google-flow-chrome'
  --exclude 'agent-chrome'
  --exclude 'Singleton*'
  --exclude '00_Agent_Browser_Recordings'
  --exclude 'browser_recordings'
  --exclude 'projects'
  --exclude 'workbench_data'
  --exclude 'output'
  --exclude 'browser-profile'
  --exclude '*.mp4'
  --exclude '*.mov'
  --exclude '*.lock'
  --exclude '*.shadow'
  --exclude '*.wal.checkpoint'
)

echo "==> [3/7] Syncing Antigravity Remote + MCP repositories to ${REMOTE_DEST}:${REMOTE_HOME}/Projects..."
run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" \
  "mkdir -p '${REMOTE_HOME}/Projects/antigravity-remote' '${REMOTE_HOME}/.gemini/antigravity/scratch' '${REMOTE_HOME}/.gemini/antigravity-cli' '${REMOTE_HOME}/.gemini/config'"

run_cmd rsync -az --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
  "${BUNDLE_REPO_ROOT}/" "${REMOTE_DEST}:${REMOTE_HOME}/Projects/antigravity-remote/"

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
  if [[ "${repo}" == "platform" ]] && [[ -d "${LOCAL_PROJECTS_DIR}/platform/tools/customs_declarant" ]]; then
    echo "    -> Syncing 'platform/tools/customs_declarant'..."
    run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "mkdir -p '${REMOTE_HOME}/Projects/platform/tools/customs_declarant'"
    run_cmd rsync -az --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
      "${LOCAL_PROJECTS_DIR}/platform/tools/customs_declarant/" "${REMOTE_DEST}:${REMOTE_HOME}/Projects/platform/tools/customs_declarant/"
    continue
  fi
  src_repo="${LOCAL_PROJECTS_DIR}/${repo}"
  if [[ -d "${src_repo}" ]]; then
    echo "    -> Syncing '${repo}'..."
    run_cmd rsync -az --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
      "${src_repo}/" "${REMOTE_DEST}:${REMOTE_HOME}/Projects/${repo}/"
  else
    echo "    [INFO] Optional local repository not present, skipping: ${src_repo}"
  fi
done

# Sync scratch MCP & RAG workspaces (`cognee-memory`, `gmail-triage`, `growth-analytics-mcp`, `whatsapp-mcp`)
echo "==> [4/7] Syncing scratch MCP & Cognee RAG workspaces..."
for smod in "${SCRATCH_MODULES[@]}"; do
  src_scratch="${LOCAL_MAC_HOME}/.gemini/antigravity/scratch/${smod}"
  if [[ -d "${src_scratch}" ]]; then
    echo "    -> Syncing scratch/${smod}..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      run_cmd rsync -az --inplace --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
        "${src_scratch}/" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/antigravity/scratch/${smod}/"
    else
      rc=0
      rsync -az --inplace --delete "${RSYNC_EXCLUDES[@]}" -e "${RSYNC_RSH}" \
        "${src_scratch}/" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/antigravity/scratch/${smod}/" || rc=$?
      if [[ "${rc}" -ne 0 && "${rc}" -ne 23 && "${rc}" -ne 24 ]]; then
        exit "${rc}"
      fi
    fi
  fi
done

echo "==> [5/7] Rewriting ~/.gemini/config (MCPs, platform-ban-guard hooks, projects & sidecars) via mcp_sidecar_migrator.py..."
if [[ -d "${LOCAL_MAC_HOME}/.gemini/config" ]]; then
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[DRY-RUN] python3 '${SCRIPT_DIR}/mcp_sidecar_migrator.py' --src-config '${LOCAL_MAC_HOME}/.gemini/config' --dst-config '${STAGE_DIR}/gemini_config' --dst-cli-dir '${STAGE_DIR}/cli_dir' --mac-home '${LOCAL_MAC_HOME}' --linux-home '${REMOTE_HOME}'"
  else
    python3 "${SCRIPT_DIR}/mcp_sidecar_migrator.py" \
      --src-config "${LOCAL_MAC_HOME}/.gemini/config" \
      --dst-config "${STAGE_DIR}/gemini_config" \
      --dst-cli-dir "${STAGE_DIR}/cli_dir" \
      --mac-home "${LOCAL_MAC_HOME}" \
      --linux-home "${REMOTE_HOME}"
  fi
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/gemini_config/" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/config/"
  if [[ -f "${STAGE_DIR}/cli_dir/mcp_config.json" ]] || [[ "${DRY_RUN}" -eq 1 ]]; then
    [[ "${DRY_RUN}" -eq 0 ]] && chmod -R go-rwx "${STAGE_DIR}/cli_dir"
    run_cmd rsync -az -e "${RSYNC_RSH}" \
      "${STAGE_DIR}/cli_dir/" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/antigravity-cli/"
  fi
fi

# Patch Cognee shell scripts (`DYLD_*` and BSD `stat -f%z`) on remote Linux copy
run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" \
  "python3 -c 'import sys; sys.path.insert(0, \"${REMOTE_HOME}/Projects/antigravity-remote/cloud-hetzner\"); from pathlib import Path; from mcp_sidecar_migrator import patch_cognee_directory; print(\"Patched Cognee scripts:\", patch_cognee_directory(Path(\"${REMOTE_HOME}/.gemini/antigravity/scratch/cognee-memory\"), \"${LOCAL_MAC_HOME}\", \"${REMOTE_HOME}\"))'"

# Upload WAL-safe SQLite snapshots, Lifelog transcripts & Google OAuth credentials
echo "==> [6/7] Uploading WAL-safe SQLite databases & rebuilding native Linux .venvs / Node modules..."
[[ -f "${STAGE_DIR}/sqlite/lifelog.sqlite" ]] && \
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/lifelog.sqlite" "${REMOTE_DEST}:/var/lib/antigravity-cloud/lifelog/lifelog.sqlite"
[[ -d "${MAC_LIFELOG_DIR}/transcripts" ]] && \
  run_cmd rsync -az -e "${RSYNC_RSH}" "${MAC_LIFELOG_DIR}/transcripts/" "${REMOTE_DEST}:/var/lib/antigravity-cloud/lifelog/transcripts/"
[[ -f "${STAGE_DIR}/sqlite/day_copilot.sqlite" ]] && \
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/day_copilot.sqlite" "${REMOTE_DEST}:/var/lib/antigravity-cloud/day-copilot/day_copilot.sqlite"
if [[ -f "${MAC_COPILOT_DIR}/config.json" ]]; then
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    sed "s|${LOCAL_MAC_HOME}/Projects|${REMOTE_HOME}/Projects|g; s|${LOCAL_MAC_HOME}|${REMOTE_HOME}|g" \
      "${MAC_COPILOT_DIR}/config.json" > "${STAGE_DIR}/day_copilot_config.json"
    chmod 600 "${STAGE_DIR}/day_copilot_config.json"
  else
    : > "${STAGE_DIR}/day_copilot_config.json"
  fi
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/day_copilot_config.json" "${REMOTE_DEST}:/var/lib/antigravity-cloud/day-copilot/config.json"
fi
[[ -f "${STAGE_DIR}/sqlite/conversation_summaries.db" ]] && \
  run_cmd rsync -az -e "${RSYNC_RSH}" "${STAGE_DIR}/sqlite/conversation_summaries.db" "${REMOTE_DEST}:${REMOTE_HOME}/.gemini/antigravity/conversation_summaries.db"

if [[ "${SKIP_GOOGLE_CREDS}" -eq 0 ]] && [[ -d "${LOCAL_MAC_HOME}/.google_workspace_mcp/credentials" ]]; then
  run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "mkdir -p -m 700 '${REMOTE_HOME}/.google_workspace_mcp/credentials'"
  run_cmd rsync -az -e "${RSYNC_RSH}" \
    "${LOCAL_MAC_HOME}/.google_workspace_mcp/credentials/" "${REMOTE_DEST}:${REMOTE_HOME}/.google_workspace_mcp/credentials/"
  run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "chmod 700 '${REMOTE_HOME}/.google_workspace_mcp/credentials' && chmod 600 '${REMOTE_HOME}/.google_workspace_mcp/credentials'/* 2>/dev/null || true"
fi

if [[ "${SKIP_VENV_REBUILD}" -eq 0 ]]; then
  run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "
    set -e
    export PATH=\"\$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin\"
    rebuild_py_env() {
      local dir=\"\$1\"
      [ -d \"\$dir\" ] || return 0
      if [ -f \"\$dir/pyproject.toml\" ] || [ -f \"\$dir/requirements.txt\" ]; then
        echo \"    [venv] Building Linux Python env in \$dir...\"
        if command -v uv >/dev/null 2>&1; then
          uv venv --allow-existing \"\$dir/.venv\"
          if [ -f \"\$dir/pyproject.toml\" ]; then
            (cd \"\$dir\" && uv pip install --python \"\$dir/.venv/bin/python\" -e .) || true
          elif [ -f \"\$dir/requirements.txt\" ]; then
            uv pip install --python \"\$dir/.venv/bin/python\" -r \"\$dir/requirements.txt\" || true
          fi
        else
          python3 -m venv \"\$dir/.venv\"
          if [ -f \"\$dir/pyproject.toml\" ]; then
            \"\$dir/.venv/bin/pip\" install -q -e \"\$dir\" || true
          elif [ -f \"\$dir/requirements.txt\" ]; then
            \"\$dir/.venv/bin/pip\" install -q -r \"\$dir/requirements.txt\" || true
          fi
        fi
      fi
    }
    rebuild_node_env() {
      local dir=\"\$1\"
      if [ -f \"\$dir/package.json\" ] && command -v npm >/dev/null 2>&1; then
        echo \"    [npm] Installing Linux Node modules in \$dir...\"
        (cd \"\$dir\" && npm install --omit=dev --no-audit --no-fund) || true
      fi
    }
    for d in \
      \"\$HOME/Projects/social-media\" \
      \"\$HOME/Projects/telegram-tdlib-manager\" \
      \"\$HOME/Projects/travel-booking-mcp\" \
      \"\$HOME/Projects/stores-monetization-mcp\" \
      \"\$HOME/Projects/eng-live-mcp\" \
      \"\$HOME/Projects/platform/tools/customs_declarant\" \
      \"\$HOME/.gemini/antigravity/scratch/cognee-memory\" \
      \"\$HOME/.gemini/antigravity/scratch/growth-analytics-mcp\"; do
      rebuild_py_env \"\$d\"
    done
    for nd in \
      \"\$HOME/Projects/social-media\" \
      \"\$HOME/Projects/hcmc-gear-sale\" \
      \"\$HOME/.gemini/antigravity/scratch/whatsapp-mcp\" \
      \"\$HOME/.gemini/antigravity/scratch/gmail-triage\"; do
      rebuild_node_env \"\$nd\"
    done
    [ -d \"\$HOME/Projects/telegram-tdlib-manager/tdlib_data\" ] && chmod 700 \"\$HOME/Projects/telegram-tdlib-manager/tdlib_data\" || true
  "
fi

echo "==> [7/7] Syncing pairing identity, compatibility symlinks & restarting 24/7 systemd services..."
if [[ -n "${BRIDGE_TOKEN}" ]]; then
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    cat > "${STAGE_DIR}/bridge_identity.json" <<EOF
{
  "authToken": "${BRIDGE_TOKEN}",
  "gistId": "${RENDEZVOUS_GIST}"
}
EOF
    chmod 600 "${STAGE_DIR}/bridge_identity.json"
  else
    : > "${STAGE_DIR}/bridge_identity.json"
  fi
  run_cmd rsync -az -e "${RSYNC_RSH}" \
    "${STAGE_DIR}/bridge_identity.json" "${REMOTE_DEST}:/var/lib/antigravity-cloud/bridge/bridge_identity.json"
fi

if [[ "${SSH_LOGIN_USER}" == "root" ]] || [[ "${RUN_BOOTSTRAP}" -eq 1 ]] || ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "true" >/dev/null 2>&1; then
  run_cmd ssh "${SSH_OPTS[@]}" "root@${REMOTE_HOST}" "
    set -e
    # Create clean legacy macOS home compatibility symlinks for .agent_locks & project-local hooks
    mkdir -p '${LOCAL_MAC_HOME}/.config' '${LOCAL_MAC_HOME}/.local/bin'
    ln -sfn '${REMOTE_HOME}/.config/google-flow-chrome' '${LOCAL_MAC_HOME}/.config/google-flow-chrome'
    ln -sfn /usr/bin/node '${LOCAL_MAC_HOME}/.local/bin/node'

    if [ -f /etc/antigravity-cloud/cloud.env ]; then
      [ -n '${BRIDGE_TOKEN}' ] && sed -i 's|^BRIDGE_AUTH_TOKEN=.*|BRIDGE_AUTH_TOKEN=${BRIDGE_TOKEN}|' /etc/antigravity-cloud/cloud.env
      [ -n '${RENDEZVOUS_GIST}' ] && sed -i 's|^RENDEZVOUS_GIST_ID=.*|RENDEZVOUS_GIST_ID=${RENDEZVOUS_GIST}|' /etc/antigravity-cloud/cloud.env
      [ -n '${LIFELOG_TOKEN}' ] && sed -i 's|^LIFELOG_AUTH_TOKEN=.*|LIFELOG_AUTH_TOKEN=${LIFELOG_TOKEN}|' /etc/antigravity-cloud/cloud.env
      [ -n '${AGY_DOMAIN}' ] && sed -i 's|^AGY_DOMAIN=.*|AGY_DOMAIN=${AGY_DOMAIN}|; s|^PUBLIC_BRIDGE_URL=.*|PUBLIC_BRIDGE_URL=https://${AGY_DOMAIN}|' /etc/antigravity-cloud/cloud.env
      [ -n '${CHROME_PROXY}' ] && sed -i 's|^CHROME_PROXY_SERVER=.*|CHROME_PROXY_SERVER=${CHROME_PROXY}|' /etc/antigravity-cloud/cloud.env
    fi
    [ -n '${LIFELOG_TOKEN}' ] && printf '%s\n' '${LIFELOG_TOKEN}' > /var/lib/antigravity-cloud/lifelog/auth_token.txt && chown '${CLOUD_USER}:${CLOUD_USER}' /var/lib/antigravity-cloud/lifelog/auth_token.txt && chmod 600 /var/lib/antigravity-cloud/lifelog/auth_token.txt

    systemctl daemon-reload
    systemctl restart agy-keyring-unlock.service agent-chrome-xvfb.service agy-linux-bridge.service agy-sidecar-scheduler.service caddy.service
    [ -f '${REMOTE_HOME}/Projects/lifelog/mac-daemon/lifelog_daemon.py' ] && systemctl enable --now lifelog-cloud-daemon.service && systemctl restart lifelog-cloud-daemon.service || true
    [ -f '${REMOTE_HOME}/Projects/day-copilot/day_copilot/daemon.py' ] && systemctl enable --now day-copilot-cloud.service && systemctl restart day-copilot-cloud.service || true
    [ -f '${REMOTE_HOME}/Projects/telegram-tdlib-manager/rpc_daemon.py' ] && systemctl enable --now tdlib-rpc-daemon.service && systemctl restart tdlib-rpc-daemon.service || true
    [ -f '${REMOTE_HOME}/.gemini/antigravity/scratch/cognee-memory/nightly_sync.sh' ] && systemctl enable --now cognee-nightly-sync.timer || true
    sleep 2
    systemctl --no-pager --full status agent-chrome-xvfb.service agy-linux-bridge.service agy-sidecar-scheduler.service | grep -E 'Loaded:|Active:'
  "
fi

echo "==> Verifying remote Antigravity CLI, Headed Chrome CDP (:9222), Proxy Firewall (:19223) & Bridge (:17389)..."
run_cmd ssh "${SSH_OPTS[@]}" "${REMOTE_DEST}" "
  export PATH=\"\$HOME/.local/bin:\$PATH\"
  echo -n 'agy CLI version : ' && agy --version || true
  echo -n 'agy auth status : ' && (agy login --status || echo 'Run: agy login --no-browser')
  echo -n 'Proxy firewall  : ' && (curl -fsSL http://127.0.0.1:19223/__proxy_health__ || echo 'pending') && echo ''
  echo -n 'Headed CDP 9222 : ' && (curl -fsSL http://127.0.0.1:9222/json/version | head -c 160 || echo 'pending') && echo ''
  echo -n 'Bridge API 17389: ' && curl -fsSL http://127.0.0.1:17389/api/ping && echo ''
"

echo "==> Migration & sync to ${REMOTE_HOST} finished!"
