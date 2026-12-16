#!/usr/bin/env bash
# ==============================================================================
# Turnkey Hetzner Germany Ubuntu 24.04 LTS Bootstrap Script (24/7 Cloud Stack)
# Supports both x86_64 (CPX31 / CCX13) and Arm64 (CAX31) in Falkenstein/Nuremberg.
#
# Usage on fresh Hetzner Ubuntu 24.04 server (as root or with sudo):
#   sudo bash bootstrap_hetzner_ubuntu.sh [--domain agy.example.com] [--user agy]
# ==============================================================================

set -euo pipefail

CLOUD_USER="agy"
AGY_DOMAIN=""
BRIDGE_TOKEN_OVERRIDE=""
HOST_DISPLAY_NAME="Hetzner Germany 24/7"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)
      AGY_DOMAIN="${2:-}"
      shift 2
      ;;
    --user)
      CLOUD_USER="${2:-agy}"
      shift 2
      ;;
    --token)
      BRIDGE_TOKEN_OVERRIDE="${2:-}"
      shift 2
      ;;
    --host-name)
      HOST_DISPLAY_NAME="${2:-Hetzner Germany 24/7}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: sudo bash bootstrap_hetzner_ubuntu.sh [--domain agy.example.com] [--user agy] [--token <hex>]"
      exit 0
      ;;
    *)
      echo "[ERROR] Unknown flag: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$(id -u)" -ne 0 ]]; then
  echo "[ERROR] Run bootstrap_hetzner_ubuntu.sh as root (or via sudo)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> [1/8] Configuring 4 GB swapfile & kernel limits..."
if ! swapon --show | grep -q '/swapfile'; then
  if [[ ! -f /swapfile ]]; then
    fallocate -l 4G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=4096
    chmod 600 /swapfile
    mkswap /swapfile
  fi
  swapon /swapfile || true
  if ! grep -q '^/swapfile ' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
fi

echo "==> [2/8] Installing Ubuntu 24.04 packages, security tools & Caddy repository..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends \
  apt-transport-https \
  ca-certificates \
  curl \
  dbus-user-session \
  debian-archive-keyring \
  debian-keyring \
  fail2ban \
  ffmpeg \
  git \
  gnome-keyring \
  gnupg \
  iproute2 \
  jq \
  libsecret-1-0 \
  libsecret-tools \
  lsb-release \
  python3 \
  python3-cryptography \
  python3-pip \
  python3-venv \
  rsync \
  sqlite3 \
  ufw \
  unattended-upgrades

if ! command -v caddy >/dev/null 2>&1; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
  apt-get update -y
  apt-get install -y caddy
fi

if ! command -v gh >/dev/null 2>&1; then
  mkdir -p -m 755 /etc/apt/keyrings
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -y && apt-get install -y gh || true
fi

echo "==> [3/8] Enforcing strict UFW firewall (ONLY 22/tcp, 80/tcp, 443/tcp+udp; zero exposed DB/daemon ports)..."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'SSH'
ufw allow 80/tcp comment 'Caddy ACME HTTP-01'
ufw allow 443/tcp comment 'Caddy HTTPS'
ufw allow 443/udp comment 'Caddy HTTP3 QUIC'
ufw --force enable
systemctl enable --now fail2ban

echo "==> [4/8] Provisioning service user '${CLOUD_USER}' with lingering systemd D-Bus session..."
if ! id -u "${CLOUD_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "${CLOUD_USER}"
fi
CLOUD_UID="$(id -u "${CLOUD_USER}")"
CLOUD_HOME="$(eval echo "~${CLOUD_USER}")"

mkdir -p "${CLOUD_HOME}/.ssh" "${CLOUD_HOME}/Projects" "${CLOUD_HOME}/.local/share/keyrings" "${CLOUD_HOME}/.gemini/antigravity-cli" "${CLOUD_HOME}/.gemini/config/projects"
if [[ -f /root/.ssh/authorized_keys ]] && [[ ! -s "${CLOUD_HOME}/.ssh/authorized_keys" ]]; then
  cp /root/.ssh/authorized_keys "${CLOUD_HOME}/.ssh/authorized_keys"
fi
chmod 700 "${CLOUD_HOME}/.ssh" "${CLOUD_HOME}/.local/share/keyrings"
[[ -f "${CLOUD_HOME}/.ssh/authorized_keys" ]] && chmod 600 "${CLOUD_HOME}/.ssh/authorized_keys"
chown -R "${CLOUD_USER}:${CLOUD_USER}" "${CLOUD_HOME}/.ssh" "${CLOUD_HOME}/Projects" "${CLOUD_HOME}/.local" "${CLOUD_HOME}/.gemini"

loginctl enable-linger "${CLOUD_USER}" || true

echo "==> [5/8] Installing official Antigravity CLI (agy) for '${CLOUD_USER}'..."
su - "${CLOUD_USER}" -c 'curl -fsSL https://antigravity.google/cli/install.sh | bash'

SETTINGS_FILE="${CLOUD_HOME}/.gemini/antigravity-cli/settings.json"
if [[ ! -f "${SETTINGS_FILE}" ]]; then
  cat > "${SETTINGS_FILE}" <<'JSON'
{
  "agentMode": "auto",
  "notifications": false
}
JSON
  chmod 600 "${SETTINGS_FILE}"
  chown "${CLOUD_USER}:${CLOUD_USER}" "${SETTINGS_FILE}"
fi

echo "==> [6/8] Creating /var/lib/antigravity-cloud & /etc/antigravity-cloud/cloud.env..."
mkdir -p /var/lib/antigravity-cloud/bridge /var/lib/antigravity-cloud/lifelog /var/lib/antigravity-cloud/day-copilot /etc/antigravity-cloud
chown -R "${CLOUD_USER}:${CLOUD_USER}" /var/lib/antigravity-cloud
chmod 700 /var/lib/antigravity-cloud /etc/antigravity-cloud

PUBLIC_IP="$(curl -4 -fsSL --max-time 5 https://ifconfig.me || hostname -I | awk '{print $1}')"
if [[ -z "${AGY_DOMAIN}" ]]; then
  AGY_DOMAIN="${PUBLIC_IP}.sslip.io"
fi

ENV_FILE="/etc/antigravity-cloud/cloud.env"
if [[ -f "${ENV_FILE}" ]]; then
  # Preserve existing secrets across idempotent re-runs
  EXISTING_BRIDGE_TOKEN="$(grep -E '^BRIDGE_AUTH_TOKEN=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_LIFELOG_TOKEN="$(grep -E '^LIFELOG_AUTH_TOKEN=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_GIST_ID="$(grep -E '^RENDEZVOUS_GIST_ID=' "${ENV_FILE}" | cut -d= -f2- || true)"
else
  EXISTING_BRIDGE_TOKEN=""
  EXISTING_LIFELOG_TOKEN=""
  EXISTING_GIST_ID=""
fi

BRIDGE_TOKEN="${BRIDGE_TOKEN_OVERRIDE:-${EXISTING_BRIDGE_TOKEN:-$(openssl rand -hex 24)}}"
LIFELOG_TOKEN="${EXISTING_LIFELOG_TOKEN:-$(openssl rand -hex 24)}"

cat > "${ENV_FILE}" <<EOF
AGY_DOMAIN=${AGY_DOMAIN}
BRIDGE_HOST_NAME=${HOST_DISPLAY_NAME}
PUBLIC_BRIDGE_URL=https://${AGY_DOMAIN}
BRIDGE_AUTH_TOKEN=${BRIDGE_TOKEN}
RENDEZVOUS_GIST_ID=${EXISTING_GIST_ID}
PUBLISH_RENDEZVOUS_BEACON=auto
BRIDGE_BIND=127.0.0.1
BRIDGE_PORT=17389
TRUST_LOOPBACK_WITHOUT_TOKEN=1
AGY_BIN=${CLOUD_HOME}/.local/bin/agy
AGY_DEFAULT_MODEL=gemini-4-carbon-high
AGY_SKIP_PERMISSIONS=1
AGY_CLI_DISABLE_AUTO_UPDATE=true
AGY_IDLE_PROCESS_TTL_SEC=1200
PROJECTS_ROOT=${CLOUD_HOME}/Projects
BRIDGE_DATA_DIR=/var/lib/antigravity-cloud/bridge
AGY_CLI_DIR=${CLOUD_HOME}/.gemini/antigravity-cli
AGY_DESKTOP_DIR=${CLOUD_HOME}/.gemini/antigravity
GEMINI_CONFIG_DIR=${CLOUD_HOME}/.gemini/config
LIFELOG_BIND=127.0.0.1
LIFELOG_PORT=17420
LIFELOG_APP_SUPPORT_DIR=/var/lib/antigravity-cloud/lifelog
LIFELOG_AUTH_TOKEN=${LIFELOG_TOKEN}
DAY_COPILOT_DATA_DIR=/var/lib/antigravity-cloud/day-copilot
DAY_COPILOT_CALLBACK_PORT=17435
LIFELOG_DB_PATH=/var/lib/antigravity-cloud/lifelog/lifelog.sqlite
LIFELOG_AUTH_TOKEN_PATH=/var/lib/antigravity-cloud/lifelog/auth_token.txt
ANTIGRAVITY_BRIDGE_URL=http://127.0.0.1:17389
LIFELOG_API_URL=http://127.0.0.1:17420
EOF
chmod 600 "${ENV_FILE}"

printf "%s\n" "${LIFELOG_TOKEN}" > /var/lib/antigravity-cloud/lifelog/auth_token.txt
chmod 600 /var/lib/antigravity-cloud/lifelog/auth_token.txt
if [[ ! -f /var/lib/antigravity-cloud/lifelog/daemon_state.json ]]; then
  printf '{"paused":false,"mac_capture":{"enabled":false}}\n' > /var/lib/antigravity-cloud/lifelog/daemon_state.json
fi
chown -R "${CLOUD_USER}:${CLOUD_USER}" /var/lib/antigravity-cloud/lifelog

echo "==> [7/8] Installing bridge bundle, systemd units & Caddy TLS reverse proxy..."
DEST_BRIDGE_DIR="${CLOUD_HOME}/Projects/antigravity-remote/cloud-hetzner"
mkdir -p "${DEST_BRIDGE_DIR}"
if [[ "${SCRIPT_DIR}" != "${DEST_BRIDGE_DIR}" ]]; then
  cp -a "${SCRIPT_DIR}/." "${DEST_BRIDGE_DIR}/"
fi
chown -R "${CLOUD_USER}:${CLOUD_USER}" "${CLOUD_HOME}/Projects/antigravity-remote"

for unit_path in "${DEST_BRIDGE_DIR}"/systemd/*.service; do
  unit_name="$(basename "${unit_path}")"
  sed \
    -e "s|User=agy|User=${CLOUD_USER}|g" \
    -e "s|Group=agy|Group=${CLOUD_USER}|g" \
    -e "s|/home/agy|${CLOUD_HOME}|g" \
    -e "s|/run/user/1000|/run/user/${CLOUD_UID}|g" \
    "${unit_path}" > "/etc/systemd/system/${unit_name}"
done

install -m 644 "${DEST_BRIDGE_DIR}/Caddyfile" /etc/caddy/Caddyfile
mkdir -p /etc/systemd/system/caddy.service.d
cat > /etc/systemd/system/caddy.service.d/override.conf <<'EOF'
[Service]
EnvironmentFile=/etc/antigravity-cloud/cloud.env
EOF

systemctl daemon-reload
systemctl enable --now agy-keyring-unlock.service
systemctl enable --now agy-linux-bridge.service
systemctl enable caddy.service
systemctl reload-or-restart caddy.service

if [[ -f "${CLOUD_HOME}/Projects/lifelog/mac-daemon/lifelog_daemon.py" ]]; then
  systemctl enable --now lifelog-cloud-daemon.service
else
  systemctl enable lifelog-cloud-daemon.service
fi

if [[ -f "${CLOUD_HOME}/Projects/day-copilot/day_copilot/daemon.py" ]]; then
  systemctl enable --now day-copilot-cloud.service
else
  systemctl enable day-copilot-cloud.service
fi

echo "==> [8/8] Bootstrap complete!"
echo "------------------------------------------------------------------------------"
echo "Public HTTPS Endpoint : https://${AGY_DOMAIN}"
echo "Service User          : ${CLOUD_USER} (UID ${CLOUD_UID})"
echo "Environment Config    : /etc/antigravity-cloud/cloud.env (0600)"
echo ""
echo "FINAL 1-TIME GOOGLE AI ULTRA AUTHENTICATION STEP:"
echo "Run the following command once to bind your Google AI Ultra subscription:"
echo "  sudo -iu ${CLOUD_USER} bash -lc 'export XDG_RUNTIME_DIR=/run/user/\$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus; printf \"\" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true; agy login --no-browser'"
echo ""
echo "Print iPhone Pairing URI anytime:"
echo "  sudo -iu ${CLOUD_USER} python3 ${DEST_BRIDGE_DIR}/agy_linux_bridge.py --print-pairing-uri"
echo "------------------------------------------------------------------------------"
