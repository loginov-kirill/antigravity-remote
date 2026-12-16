#!/usr/bin/env bash
# ==============================================================================
# Persistent Full Headed Agent Chrome `:9222` on Virtual Display (`Xvfb :99`)
# Provider-agnostic (Netcup RS 4000/8000, Contabo, Hetzner Ubuntu 24.04 LTS).
#
# Strict Compliance with Global Rule 8 & `platform-ban-guard` Laws #7 and #9:
# - NEVER passes `--headless` (preserves real WebGL2 canvas for Google Flow & desktop viewport)
# - NEVER passes `--disable-blink-features=AutomationControlled` or stealth/UA spoofing flags
# - NEVER passes `--use-mock-keychain` or `--password-store=basic` (uses `gnome-libsecret`)
# - ALWAYS routes through local fail-closed proxy firewall `http://127.0.0.1:19223`
#   (`chrome_proxy_forwarder.py`) with `--disable-quic`, WebRTC non-proxied UDP disabled,
#   and remote DNS resolver rules so datacenter ASN IPs never leak to social platforms.
# - Exposes `x11vnc` strictly on `127.0.0.1:5901` (`-localhost`) for SSH-tunneled manual login.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
XVFB_DISPLAY="${CHROME_XVFB_DISPLAY:-:99}"
XVFB_RESOLUTION="${CHROME_XVFB_RESOLUTION:-1920x1080x24}"
CDP_PORT="${FLOW_CDP_PORT:-9222}"
FORWARDER_PORT="${CHROME_FORWARDER_PORT:-19223}"
VNC_PORT="${CHROME_VNC_PORT:-5901}"

PROFILE_DIR="${CHROME_PROFILE_DIR:-$HOME/.config/google-flow-chrome}"
ALT_PROFILE_LINK="$HOME/.config/agent-chrome"

mkdir -p "${PROFILE_DIR}" "$HOME/.config" "$HOME/.vnc" "$HOME/.local/share/keyrings"
chmod 700 "${PROFILE_DIR}" "$HOME/.vnc" "$HOME/.local/share/keyrings"

if [[ ! -e "${ALT_PROFILE_LINK}" ]]; then
  ln -s "${PROFILE_DIR}" "${ALT_PROFILE_LINK}"
fi

# Clean orphaned Chromium lockfiles if no Chrome process is alive
if ! pgrep -u "$(id -u)" -f "google-flow-chrome" >/dev/null 2>&1; then
  rm -f "${PROFILE_DIR}/SingletonLock" "${PROFILE_DIR}/SingletonCookie" "${PROFILE_DIR}/SingletonSocket"
fi

# Unlock headless GNOME Keyring Secret Service (0 password on isolated service account)
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ -S "${XDG_RUNTIME_DIR}/bus" ]]; then
  export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi
printf "" | /usr/bin/gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true

# Resolve genuine headed Google Chrome Stable binary (with Chromium fallback on arm64)
CHROME_BIN=""
for cand in /usr/bin/google-chrome-stable /usr/bin/google-chrome /usr/bin/chromium-browser /usr/bin/chromium; do
  if [[ -x "${cand}" ]]; then
    CHROME_BIN="${cand}"
    break
  fi
done
if [[ -z "${CHROME_BIN}" ]]; then
  echo "[ERROR] Neither google-chrome-stable nor chromium is installed." >&2
  exit 1
fi

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill -TERM "${pid}" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# 1. Start Always-On Fail-Closed Local Proxy Firewall (`127.0.0.1:19223`)
python3 "${SCRIPT_DIR}/chrome_proxy_forwarder.py" \
  --bind 127.0.0.1 \
  --port "${FORWARDER_PORT}" &
PIDS+=("$!")

for _ in {1..30}; do
  if curl -fsSL --max-time 1 "http://127.0.0.1:${FORWARDER_PORT}/__proxy_health__" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done
if ! curl -fsSL --max-time 2 "http://127.0.0.1:${FORWARDER_PORT}/__proxy_health__" >/dev/null 2>&1; then
  echo "[ERROR] chrome_proxy_forwarder.py failed to start on 127.0.0.1:${FORWARDER_PORT}" >&2
  exit 1
fi

# 2. Start Persistent Virtual Display (`Xvfb :99` `1920x1080x24` with GLX)
Xvfb "${XVFB_DISPLAY}" -screen 0 "${XVFB_RESOLUTION}" -ac +extension GLX +render -noreset >/dev/null 2>&1 &
PIDS+=("$!")
export DISPLAY="${XVFB_DISPLAY}"
sleep 0.8

# 3. Start Lightweight Window Manager (`openbox`) so fullscreen/viewport geometry matches desktop
if command -v openbox >/dev/null 2>&1; then
  openbox >/dev/null 2>&1 &
  PIDS+=("$!")
fi

# 4. Start SSH-Tunneled Loopback VNC (`127.0.0.1:5901` ONLY) for 1-Time Human Login
if command -v x11vnc >/dev/null 2>&1; then
  if [[ ! -f "$HOME/.vnc/passwd" ]]; then
    VNC_PASS="$(openssl rand -hex 8)"
    x11vnc -storepasswd "${VNC_PASS}" "$HOME/.vnc/passwd" >/dev/null 2>&1 || true
    printf "%s\n" "${VNC_PASS}" > "$HOME/.vnc/passwd.txt"
    chmod 600 "$HOME/.vnc/passwd" "$HOME/.vnc/passwd.txt" 2>/dev/null || true
  fi
  VNC_AUTH_ARGS=()
  [[ -f "$HOME/.vnc/passwd" ]] && VNC_AUTH_ARGS=(-rfbauth "$HOME/.vnc/passwd")
  x11vnc -display "${XVFB_DISPLAY}" -localhost -rfbport "${VNC_PORT}" -forever -shared "${VNC_AUTH_ARGS[@]}" >/dev/null 2>&1 &
  PIDS+=("$!")
fi

# 5. Launch Genuine Headed Google Chrome Stable on `127.0.0.1:9222`
CHROME_ARGS=(
  "--user-data-dir=${PROFILE_DIR}"
  "--remote-debugging-address=127.0.0.1"
  "--remote-debugging-port=${CDP_PORT}"
  "--password-store=gnome-libsecret"
  "--no-first-run"
  "--no-default-browser-check"
  "--disable-dev-shm-usage"
  "--window-position=0,0"
  "--window-size=1920,1080"
  "--enable-webgl"
  "--ignore-gpu-blocklist"
  "--proxy-server=http://127.0.0.1:${FORWARDER_PORT}"
  "--proxy-bypass-list=127.0.0.1;localhost;*.internal"
  "--disable-quic"
  "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"
  "--enforce-webrtc-ip-permission-check"
  "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1, EXCLUDE localhost"
)

echo "[agent-chrome-xvfb] Starting headed ${CHROME_BIN} on DISPLAY=${DISPLAY} CDP=127.0.0.1:${CDP_PORT} via proxy 127.0.0.1:${FORWARDER_PORT} (VNC=127.0.0.1:${VNC_PORT})"
"${CHROME_BIN}" "${CHROME_ARGS[@]}" "about:blank" &
CHROME_PID="$!"
PIDS+=("${CHROME_PID}")

wait "${CHROME_PID}"
