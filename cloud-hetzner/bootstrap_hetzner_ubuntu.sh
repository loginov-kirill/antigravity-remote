#!/usr/bin/env bash
# ==============================================================================
# Provider-Agnostic Ubuntu 24.04 LTS 24/7 Cloud Bootstrap Script
# Deploys identically on Netcup RS 4000/8000, Contabo Cloud VPS/VDS, or Hetzner.
#
# Installs & hardens:
# - UFW default-deny firewall (ONLY 22, 80, 443 open; :9222, :5901, :19223, :17389, :17420 loopback-only)
# - Official Antigravity CLI (`agy`), Node.js 22 LTS, Python 3, `uv`/`uvx`, Caddy v2 TLS
# - Full Headed Google Chrome Stable (`:9222`) on `Xvfb :99` (`1920x1080x24`) + `openbox`
#   + SSH-tunneled `x11vnc` (`127.0.0.1:5901`) + Fail-Closed Residential Proxy Firewall (`127.0.0.1:19223`)
# - Systemd services for `agy-linux-bridge`, `agent-chrome-xvfb`, `agy-sidecar-scheduler`,
#   `lifelog-cloud-daemon`, `day-copilot-cloud`, `tdlib-rpc-daemon`, and `cognee-nightly-sync.timer`.
#
# Usage (as root or with sudo):
#   sudo bash bootstrap_hetzner_ubuntu.sh [--domain agy.example.com] [--chrome-proxy socks5://user:pass@ip:port]
# ==============================================================================

set -euo pipefail

CLOUD_USER="agy"
AGY_DOMAIN=""
BRIDGE_TOKEN_OVERRIDE=""
CHROME_PROXY_OVERRIDE=""
HOST_DISPLAY_NAME="Cloud 24/7"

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
    --chrome-proxy)
      CHROME_PROXY_OVERRIDE="${2:-}"
      shift 2
      ;;
    --host-name)
      HOST_DISPLAY_NAME="${2:-Cloud 24/7}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: sudo bash bootstrap_hetzner_ubuntu.sh [--domain agy.example.com] [--user agy] [--token <hex>] [--chrome-proxy <url>]"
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

echo "==> [1/9] Configuring 4 GB swapfile..."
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

echo "==> [2/9] Installing system, Xvfb/WebGL, VNC, TDLib/Cognee build deps, Node 22 LTS & Caddy..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends \
  apt-transport-https \
  build-essential \
  ca-certificates \
  curl \
  dbus-user-session \
  dbus-x11 \
  debian-archive-keyring \
  debian-keyring \
  fail2ban \
  ffmpeg \
  fonts-liberation \
  fonts-noto-color-emoji \
  git \
  gnome-keyring \
  gnupg \
  iproute2 \
  jq \
  libasound2t64 \
  libatk-bridge2.0-0 \
  libgbm1 \
  libgl1 \
  libgl1-mesa-dri \
  libgtk-3-0 \
  libnss3 \
  libpq-dev \
  libsecret-1-0 \
  libsecret-tools \
  libssl-dev \
  lsb-release \
  openbox \
  python3 \
  python3-cryptography \
  python3-pip \
  python3-venv \
  rsync \
  sqlite3 \
  ufw \
  unattended-upgrades \
  x11vnc \
  xvfb \
  zlib1g-dev

ARCH="$(dpkg --print-architecture)"
echo "==> [3/9] Installing genuine headed Google Chrome Stable (arch=${ARCH}) & Node.js 22 LTS..."
if [[ "${ARCH}" == "amd64" ]]; then
  if ! command -v google-chrome-stable >/dev/null 2>&1; then
    curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor --yes -o /usr/share/keyrings/google-chrome.gpg
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list
    apt-get update -y
    apt-get install -y google-chrome-stable
  fi
else
  echo "[WARN] Architecture is ${ARCH}; Google publishes google-chrome-stable for amd64 (x86_64) only. Installing chromium fallback."
  apt-get install -y chromium-browser || apt-get install -y chromium || true
fi

if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | cut -d. -f1 | tr -d 'v')" -lt 20 ]]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
fi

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
  echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -y && apt-get install -y gh || true
fi

echo "==> [4/9] Enforcing UFW default-deny firewall (ONLY 22, 80, 443; VNC :5901 & CDP :9222 strictly loopback)..."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'SSH (and VNC SSH tunnel)'
ufw allow 80/tcp comment 'Caddy ACME HTTP-01'
ufw allow 443/tcp comment 'Caddy HTTPS'
ufw allow 443/udp comment 'Caddy HTTP3 QUIC'
ufw --force enable
systemctl enable --now fail2ban

echo "==> [5/9] Provisioning service user '${CLOUD_USER}' with lingering D-Bus session & Chrome profile..."
if ! id -u "${CLOUD_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "${CLOUD_USER}"
fi
CLOUD_UID="$(id -u "${CLOUD_USER}")"
CLOUD_HOME="$(eval echo "~${CLOUD_USER}")"

mkdir -p \
  "${CLOUD_HOME}/.ssh" \
  "${CLOUD_HOME}/Projects" \
  "${CLOUD_HOME}/.config/google-flow-chrome" \
  "${CLOUD_HOME}/.vnc" \
  "${CLOUD_HOME}/.local/share/keyrings" \
  "${CLOUD_HOME}/.gemini/antigravity-cli" \
  "${CLOUD_HOME}/.gemini/antigravity/scratch" \
  "${CLOUD_HOME}/.gemini/config/projects" \
  "${CLOUD_HOME}/.gemini/config/sidecars"

if [[ ! -e "${CLOUD_HOME}/.config/agent-chrome" ]]; then
  ln -s "${CLOUD_HOME}/.config/google-flow-chrome" "${CLOUD_HOME}/.config/agent-chrome"
fi

if [[ -f /root/.ssh/authorized_keys ]] && [[ ! -s "${CLOUD_HOME}/.ssh/authorized_keys" ]]; then
  cp /root/.ssh/authorized_keys "${CLOUD_HOME}/.ssh/authorized_keys"
fi
chmod 700 "${CLOUD_HOME}/.ssh" "${CLOUD_HOME}/.config/google-flow-chrome" "${CLOUD_HOME}/.vnc" "${CLOUD_HOME}/.local/share/keyrings"
[[ -f "${CLOUD_HOME}/.ssh/authorized_keys" ]] && chmod 600 "${CLOUD_HOME}/.ssh/authorized_keys"
chown -R "${CLOUD_USER}:${CLOUD_USER}" \
  "${CLOUD_HOME}/.ssh" \
  "${CLOUD_HOME}/Projects" \
  "${CLOUD_HOME}/.config" \
  "${CLOUD_HOME}/.vnc" \
  "${CLOUD_HOME}/.local" \
  "${CLOUD_HOME}/.gemini"

loginctl enable-linger "${CLOUD_USER}" || true

echo "==> [6/9] Installing uv/uvx, official Antigravity CLI (agy), Claude Code CLI (claude), and local Parakeet/Whisper voice engine for '${CLOUD_USER}'..."
su - "${CLOUD_USER}" -c 'curl -LsSf https://astral.sh/uv/install.sh | sh'
su - "${CLOUD_USER}" -c 'curl -fsSL https://antigravity.google/cli/install.sh | bash'
su - "${CLOUD_USER}" -c 'curl -fsSL https://claude.ai/install.sh | bash || npm install -g @anthropic-ai/claude-code || true'
su - "${CLOUD_USER}" -c '
  export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
  uv venv --python /usr/bin/python3 --clear "$HOME/.local/share/agy-voice-venv"
  uv pip install --python "$HOME/.local/share/agy-voice-venv/bin/python" onnx-asr faster-whisper
  "$HOME/.local/share/agy-voice-venv/bin/python" -c "import onnx_asr, faster_whisper; onnx_asr.load_model(\"nemo-parakeet-tdt-0.6b-v3\", quantization=\"int8\"); faster_whisper.WhisperModel(\"small\", device=\"cpu\", compute_type=\"int8\")" || true
  mkdir -p "$HOME/.local/bin"
  cat > "$HOME/.local/bin/whisper" <<\EOF_WHISPER
#!/usr/bin/env bash
exec "$HOME/.local/share/agy-voice-venv/bin/python" - "$@" <<\PY
import argparse, os, pathlib, sys
import faster_whisper

p = argparse.ArgumentParser(add_help=False)
p.add_argument("audio")
p.add_argument("--model", default=os.environ.get("AGY_WHISPER_MODEL", "small"))
p.add_argument("--language", default=None)
p.add_argument("--output_format", default="txt")
p.add_argument("--output_dir", default=".")
p.add_argument("--fp16", default="False")
args, _ = p.parse_known_args(sys.argv[1:])

lang = None if not args.language or args.language.lower() == "auto" else args.language
m = faster_whisper.WhisperModel(args.model, device="cpu", compute_type="int8")
segs, _ = m.transcribe(args.audio, language=lang, beam_size=1, vad_filter=True, without_timestamps=True)
txt = " ".join(s.text.strip() for s in segs if s.text.strip()).strip()
out_dir = pathlib.Path(args.output_dir)
out_dir.mkdir(parents=True, exist_ok=True)
stem = pathlib.Path(args.audio).stem
(out_dir / f"{stem}.txt").write_text(txt + ("\n" if txt else ""), encoding="utf-8")
if txt:
    print(txt)
PY
EOF_WHISPER
  chmod +x "$HOME/.local/bin/whisper"
'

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

echo "==> [7/9] Writing /etc/antigravity-cloud/cloud.env (ENABLE_SOCIAL_SIDECARS=0 fail-closed cutover default)..."
mkdir -p /var/lib/antigravity-cloud/bridge /var/lib/antigravity-cloud/lifelog /var/lib/antigravity-cloud/day-copilot /etc/antigravity-cloud
chown -R "${CLOUD_USER}:${CLOUD_USER}" /var/lib/antigravity-cloud
chmod 700 /var/lib/antigravity-cloud
chown root:caddy /etc/antigravity-cloud 2>/dev/null || true
chmod 750 /etc/antigravity-cloud

PUBLIC_IP="$(curl -4 -fsSL --max-time 5 https://api.ipify.org || curl -4 -fsSL --max-time 5 https://ifconfig.me || hostname -I | awk '{print $1}')"
if [[ -z "${AGY_DOMAIN}" ]]; then
  AGY_DOMAIN="${PUBLIC_IP}.sslip.io"
fi

ENV_FILE="/etc/antigravity-cloud/cloud.env"
EXISTING_BRIDGE_TOKEN=""
EXISTING_LIFELOG_TOKEN=""
EXISTING_GIST_ID=""
EXISTING_CHROME_PROXY=""
EXISTING_SOCIAL_SIDECARS="0"

if [[ -f "${ENV_FILE}" ]]; then
  EXISTING_BRIDGE_TOKEN="$(grep -E '^BRIDGE_AUTH_TOKEN=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_LIFELOG_TOKEN="$(grep -E '^LIFELOG_AUTH_TOKEN=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_GIST_ID="$(grep -E '^RENDEZVOUS_GIST_ID=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_CHROME_PROXY="$(grep -E '^CHROME_PROXY_SERVER=' "${ENV_FILE}" | cut -d= -f2- || true)"
  EXISTING_SOCIAL_SIDECARS="$(grep -E '^ENABLE_SOCIAL_SIDECARS=' "${ENV_FILE}" | cut -d= -f2- || echo 0)"
fi

BRIDGE_TOKEN="${BRIDGE_TOKEN_OVERRIDE:-${EXISTING_BRIDGE_TOKEN:-$(openssl rand -hex 24)}}"
LIFELOG_TOKEN="${EXISTING_LIFELOG_TOKEN:-$(openssl rand -hex 24)}"
CHROME_PROXY="${CHROME_PROXY_OVERRIDE:-${EXISTING_CHROME_PROXY}}"
DEST_BRIDGE_DIR="${CLOUD_HOME}/Projects/antigravity-remote/cloud-hetzner"

cat > "${ENV_FILE}" <<EOF
AGY_DOMAIN=${AGY_DOMAIN}
BRIDGE_HOST_NAME="${HOST_DISPLAY_NAME}"
PUBLIC_BRIDGE_URL=https://${AGY_DOMAIN}
SERVER_PUBLIC_IP=${PUBLIC_IP}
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
CHROME_XVFB_DISPLAY=:99
CHROME_XVFB_RESOLUTION=1920x1080x24
DISPLAY=:99
FLOW_CDP_PORT=9222
CHROME_FORWARDER_PORT=19223
CHROME_VNC_PORT=5901
CHROME_PROFILE_DIR=${CLOUD_HOME}/.config/google-flow-chrome
FLOW_CHROME_EXECUTABLE=${DEST_BRIDGE_DIR}/chrome_failclosed_launcher.sh
CHROME_PROXY_SERVER=${CHROME_PROXY}
ENABLE_SOCIAL_SIDECARS=${EXISTING_SOCIAL_SIDECARS:-0}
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
TDLIB_RPC_ENABLED=1
EOF
chown root:caddy "${ENV_FILE}" 2>/dev/null || true
chmod 640 "${ENV_FILE}"

printf "%s\n" "${LIFELOG_TOKEN}" > /var/lib/antigravity-cloud/lifelog/auth_token.txt
chmod 600 /var/lib/antigravity-cloud/lifelog/auth_token.txt
if [[ ! -f /var/lib/antigravity-cloud/lifelog/daemon_state.json ]]; then
  printf '{"paused":false,"mac_capture":{"enabled":false}}\n' > /var/lib/antigravity-cloud/lifelog/daemon_state.json
fi
chown -R "${CLOUD_USER}:${CLOUD_USER}" /var/lib/antigravity-cloud/lifelog

echo "==> [8/9] Installing systemd services, timers & Caddy HTTPS reverse proxy..."
mkdir -p "${DEST_BRIDGE_DIR}"
if [[ "${SCRIPT_DIR}" != "${DEST_BRIDGE_DIR}" ]]; then
  cp -a "${SCRIPT_DIR}/." "${DEST_BRIDGE_DIR}/"
fi
chmod +x "${DEST_BRIDGE_DIR}"/*.sh "${DEST_BRIDGE_DIR}"/*.py 2>/dev/null || true
chown -R "${CLOUD_USER}:${CLOUD_USER}" "${CLOUD_HOME}/Projects/antigravity-remote"

for unit_path in "${DEST_BRIDGE_DIR}"/systemd/*.service "${DEST_BRIDGE_DIR}"/systemd/*.timer; do
  [[ -f "${unit_path}" ]] || continue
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
systemctl enable --now agent-chrome-xvfb.service
systemctl enable --now agy-linux-bridge.service
systemctl enable --now agy-sidecar-scheduler.service
systemctl enable caddy.service
systemctl restart caddy.service

[[ -f "${CLOUD_HOME}/Projects/lifelog/mac-daemon/lifelog_daemon.py" ]] \
  && systemctl enable --now lifelog-cloud-daemon.service \
  || systemctl enable lifelog-cloud-daemon.service

[[ -f "${CLOUD_HOME}/Projects/day-copilot/day_copilot/daemon.py" ]] \
  && systemctl enable --now day-copilot-cloud.service \
  || systemctl enable day-copilot-cloud.service

[[ -f "${CLOUD_HOME}/Projects/telegram-tdlib-manager/rpc_daemon.py" ]] \
  && systemctl enable --now tdlib-rpc-daemon.service \
  || systemctl enable tdlib-rpc-daemon.service

[[ -f "${CLOUD_HOME}/.gemini/antigravity/scratch/cognee-memory/nightly_sync.sh" ]] \
  && systemctl enable --now cognee-nightly-sync.timer \
  || systemctl enable cognee-nightly-sync.timer

echo "==> [9/9] Bootstrap complete!"
echo "------------------------------------------------------------------------------"
echo "Public HTTPS Endpoint : https://${AGY_DOMAIN}"
echo "Headed Chrome CDP     : http://127.0.0.1:9222 (via Proxy Firewall 127.0.0.1:19223)"
echo "SSH-Tunneled VNC      : ssh -L 5901:127.0.0.1:5901 ${CLOUD_USER}@${PUBLIC_IP}  (password in ~${CLOUD_USER}/.vnc/passwd.txt)"
echo "Social Sidecars Fence : ENABLE_SOCIAL_SIDECARS=0 (fail-closed until Mac paused + CHROME_PROXY_SERVER set)"
echo ""
echo "1-TIME GOOGLE AI ULTRA CLI LOGIN:"
echo "  sudo -iu ${CLOUD_USER} bash -lc 'export XDG_RUNTIME_DIR=/run/user/\$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus; printf \"\" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true; agy login --no-browser'"
echo "------------------------------------------------------------------------------"
