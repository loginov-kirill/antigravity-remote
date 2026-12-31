#!/bin/bash
# Ship a Release build of AntigravityRemote to your iPhone over whichever
# transport is actually alive, instead of only over the USB cable.
#
#   status   what each transport can do right now, and why
#   build    build Release and pin the .app so a later install cannot drift
#   install  install a pinned build over USB or Wi-Fi, whichever CoreDevice has
#   watch    poll until the phone appears, then install the pinned build
#   ota      package the pinned build and serve it over Tailscale HTTPS so the
#            phone can install it from any network, including cellular
#   testflight  archive the committed HEAD and upload it to TestFlight, the only
#            path that also carries the Watch app and its widget
#
# Transport notes that drive the design:
#   - CoreDevice (devicectl) reaches the phone over USB or over the local
#     network. The network path needs Xcode's "Connect via network" ticked once
#     while wired, and the phone awake and unlocked, because iOS only
#     advertises _remotepairing._tcp in that state.
#   - CoreDevice never works over Tailscale: discovery is mDNS on a local
#     interface and the tunnel rides a link-local IPv6 address, and a WireGuard
#     overlay carries neither.
#   - So anything-from-anywhere means OTA: a signed .ipa plus an
#     itms-services manifest on publicly trusted HTTPS. Tailscale issues the
#     Mac a real Let's Encrypt cert for its tailnet name, so the phone can
#     fetch both straight from this Mac with no cloud hop.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The name people read. tests/test_product_name.py keeps it equal to the apps.
PRODUCT_NAME="Agentwhistle"
PROJECT="$REPO_ROOT/antigravity-watch/AntigravityWatch.xcodeproj"
SCHEME="AntigravityRemote"
APP_NAME="AntigravityRemote.app"
BUNDLE_ID="com.solotounicorn.AntigravityRemote"
PIN_ROOT="$REPO_ROOT/antigravity-watch/build/phone-pins"
OTA_ROOT="${AGY_OTA_ROOT:-$HOME/.agy-ota}"
OTA_PORT="${AGY_OTA_PORT:-8443}"

# A device UDID is a permanent hardware identifier that cannot be rotated, so it
# does not belong in a public repository. It lives in an untracked local file,
# or in the environment.
PHONE_ENV_FILE="${AGY_PHONE_ENV:-$HOME/.config/agy/phone.env}"
if [ -z "${AGY_PHONE_UDID:-}" ] && [ -f "$PHONE_ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$PHONE_ENV_FILE"
fi
PHONE_UDID="${AGY_PHONE_UDID:-}"
TS_BIN="${AGY_TAILSCALE_BIN:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"
LIFELOG_API="${LIFELOG_API_URL:-http://127.0.0.1:17420}"

XCODE_APP="$(ls -d /Applications/Xcode*.app 2>/dev/null | head -1)"
if [ -n "$XCODE_APP" ]; then
  export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
fi

log()  { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

ts() { TAILSCALE_BE_CLI=1 "$TS_BIN" "$@"; }

# ---------------------------------------------------------------- device state

# Every device operation needs the UDID, and an empty one fails deep inside
# devicectl with nothing a reader can act on.
require_udid() {
  [ -n "$PHONE_UDID" ] && return 0
  log "ERROR: no device UDID."
  log "Find it with: xcrun devicectl list devices"
  log "Then save it:  mkdir -p ~/.config/agy && echo AGY_PHONE_UDID=<udid> > ~/.config/agy/phone.env"
  log "Or pass it in: AGY_PHONE_UDID=<udid> $0 <command>"
  exit 2
}

# Prints "transport tunnel name" for the phone, or "absent - -".
device_state() {
  [ -z "$PHONE_UDID" ] && { echo "absent - -"; return 0; }
  local json
  json="$(mktemp -t agydev)" || return 1
  if ! xcrun devicectl list devices --json-output "$json" >/dev/null 2>&1; then
    rm -f "$json"
    echo "absent - -"
    return 0
  fi
  AGY_UDID="$PHONE_UDID" python3 - "$json" <<'PY'
import json, os, sys
want = os.environ["AGY_UDID"].lower()
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
for dev in devices:
    hw = dev.get("hardwareProperties", {}) or {}
    if (hw.get("udid") or "").lower() != want:
        continue
    conn = dev.get("connectionProperties", {}) or {}
    print(
        conn.get("transportType") or "none",
        conn.get("tunnelState") or "none",
        (dev.get("deviceProperties", {}) or {}).get("name") or "phone",
    )
    break
else:
    print("absent - -")
PY
  rm -f "$json"
}

device_ready() {
  local state tunnel
  state="$(device_state)"
  tunnel="$(echo "$state" | awk '{print $2}')"
  [ "$tunnel" = "connected" ]
}

# ---------------------------------------------------------------------- pinning

latest_pin() {
  ls -1d "$PIN_ROOT"/*/ 2>/dev/null | sort | tail -1 | sed 's:/*$::'
}

resolve_pin() {
  local pin="${1:-}"
  if [ -z "$pin" ]; then
    pin="$(latest_pin)"
  fi
  [ -n "$pin" ] || die "no pinned build found, run '$0 build' first"
  [ -d "$pin/$APP_NAME" ] || die "pin $pin has no $APP_NAME"
  echo "$pin"
}

cmd_build() {
  log "building $SCHEME Release for a physical iPhone"
  local xcconfig=()
  if [ -f "$REPO_ROOT/antigravity-watch/LocalSigning.xcconfig" ]; then
    xcconfig=(-xcconfig "$REPO_ROOT/antigravity-watch/LocalSigning.xcconfig")
  fi
  xcodebuild \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    "${xcconfig[@]}" \
    -allowProvisioningUpdates \
    build || die "xcodebuild failed"

  local built
  built="$(ls -1dt "$HOME/Library/Developer/Xcode/DerivedData/AntigravityWatch-"*/Build/Products/Release-iphoneos/"$APP_NAME" 2>/dev/null | head -1)"
  [ -n "$built" ] || die "built app not found in DerivedData"

  # Every session in this checkout shares one DerivedData folder, so a deferred
  # install would otherwise ship whatever another session built in the meantime.
  local version build_no stamp pin
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$built/Info.plist" 2>/dev/null || echo 0)"
  build_no="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$built/Info.plist" 2>/dev/null || echo 0)"
  stamp="$(date -u '+%Y%m%dT%H%M%SZ')"
  pin="$PIN_ROOT/$stamp-v$version-b$build_no"
  mkdir -p "$pin"
  ditto "$built" "$pin/$APP_NAME" || die "could not pin the build"
  {
    echo "pinned_at=$stamp"
    echo "version=$version"
    echo "build=$build_no"
    echo "git_head=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null)"
    echo "git_dirty=$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  } > "$pin/PIN.txt"
  log "pinned $version ($build_no) to $pin"
  echo "$pin"
}

# ---------------------------------------------------------------- installation

cmd_install() {
  local pin state transport
  pin="$(resolve_pin "${1:-}")" || exit 1
  state="$(device_state)"
  transport="$(echo "$state" | awk '{print $1}')"
  if ! device_ready; then
    log "phone is not reachable (transport=$transport). Try '$0 watch' or '$0 ota'."
    return 2
  fi
  require_udid
  log "installing $(basename "$pin") over $transport"
  xcrun devicectl device install app --device "$PHONE_UDID" "$pin/$APP_NAME" || {
    log "install failed over $transport"
    return 1
  }
  log "installed $(basename "$pin") over $transport"
  notify "Build installed on the iPhone" "$(cat "$pin/PIN.txt" | tr '\n' ' ')"
}

cmd_watch() {
  local pin deadline interval last=""
  pin="$(resolve_pin "${1:-}")" || exit 1
  interval="${AGY_WATCH_INTERVAL:-15}"
  deadline=$(( $(date +%s) + ${AGY_WATCH_TIMEOUT:-7200} ))
  log "waiting for the phone, will install $(basename "$pin") the moment it appears"
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local state
    state="$(device_state)"
    if [ "$state" != "$last" ]; then
      log "phone state: $state"
      last="$state"
    fi
    if device_ready; then
      cmd_install "$pin" && return 0
    fi
    sleep "$interval"
  done
  log "gave up waiting, the phone never came back"
  return 3
}

# ------------------------------------------------------------------------- OTA

ts_dns_name() {
  ts status --json 2>/dev/null | python3 -c '
import json,sys
try: print((json.load(sys.stdin).get("Self") or {}).get("DNSName","").rstrip("."))
except Exception: print("")'
}

ts_ipv4() {
  ts status --json 2>/dev/null | python3 -c '
import json,sys
try:
    ips=(json.load(sys.stdin).get("Self") or {}).get("TailscaleIPs") or []
    print(next((i for i in ips if ":" not in i), ""))
except Exception: print("")'
}

ts_https_enabled() {
  ts status --json 2>/dev/null | python3 -c '
import json,sys
try: sys.exit(0 if (json.load(sys.stdin).get("CertDomains") or []) else 1)
except Exception: sys.exit(1)'
}

cmd_ota() {
  local pin dns ip4
  pin="$(resolve_pin "${1:-}")" || exit 1
  dns="$(ts_dns_name)"
  ip4="$(ts_ipv4)"
  [ -n "$dns" ] || die "Tailscale is not up on this Mac"
  if ! ts_https_enabled; then
    die "Tailscale HTTPS certificates are off for this tailnet. Turn on HTTPS at https://login.tailscale.com/admin/dns once, then rerun. iOS refuses an itms-services manifest that is not on publicly trusted HTTPS."
  fi

  mkdir -p "$OTA_ROOT/payload" "$OTA_ROOT/certs"
  rm -rf "$OTA_ROOT/payload/Payload" "$OTA_ROOT/payload/$SCHEME.ipa"
  mkdir -p "$OTA_ROOT/payload/Payload"
  ditto "$pin/$APP_NAME" "$OTA_ROOT/payload/Payload/$APP_NAME" || die "could not stage the payload"
  ( cd "$OTA_ROOT/payload" && zip -qry "$SCHEME.ipa" Payload ) || die "could not zip the ipa"
  rm -rf "$OTA_ROOT/payload/Payload"

  local version build_no
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$pin/$APP_NAME/Info.plist" 2>/dev/null || echo 1.0)"
  build_no="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$pin/$APP_NAME/Info.plist" 2>/dev/null || echo 1)"

  cat > "$OTA_ROOT/payload/manifest.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key><string>software-package</string>
          <key>url</key><string>https://$dns:$OTA_PORT/$SCHEME.ipa</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key><string>$BUNDLE_ID</string>
        <key>bundle-version</key><string>$build_no</string>
        <key>kind</key><string>software</string>
        <key>title</key><string>$PRODUCT_NAME $version ($build_no)</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
PLIST

  local link="itms-services://?action=download-manifest&url=https://$dns:$OTA_PORT/manifest.plist"
  cat > "$OTA_ROOT/payload/index.html" <<HTML
<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<title>$PRODUCT_NAME $version ($build_no)</title>
<body style="font:-apple-system-body;margin:0;display:grid;place-items:center;height:100vh;background:#0b0b0d;color:#f2f2f7">
<div style="text-align:center">
<h1 style="font-size:22px">$PRODUCT_NAME</h1>
<p style="opacity:.6">$version ($build_no)</p>
<a href="$link" style="display:inline-block;padding:14px 28px;border-radius:999px;background:#0a84ff;color:#fff;text-decoration:none;font-weight:600">Install</a>
</div></body>
HTML

  ts cert --cert-file "$OTA_ROOT/certs/$dns.crt" --key-file "$OTA_ROOT/certs/$dns.key" --min-validity 168h "$dns" \
    || die "tailscale cert failed for $dns"

  log "serving OTA on https://$dns:$OTA_PORT (bound to $ip4)"
  AGY_OTA_DIR="$OTA_ROOT/payload" \
  AGY_OTA_CERT="$OTA_ROOT/certs/$dns.crt" \
  AGY_OTA_KEY="$OTA_ROOT/certs/$dns.key" \
  AGY_OTA_BIND="${ip4:-0.0.0.0}" \
  AGY_OTA_PORT="$OTA_PORT" \
  python3 "$REPO_ROOT/scripts/agy_ota_server.py" &
  local server_pid=$!
  echo "$server_pid" > "$OTA_ROOT/server.pid"
  sleep 1
  if ! kill -0 "$server_pid" 2>/dev/null; then
    die "the OTA server died on start, check the port"
  fi

  echo "$link"
  notify "Tap to install $PRODUCT_NAME $version ($build_no)" "https://$dns:$OTA_PORT/"
  log "install page: https://$dns:$OTA_PORT/  (stop with: kill $server_pid)"
}

cmd_ota_stop() {
  if [ -f "$OTA_ROOT/server.pid" ]; then
    kill "$(cat "$OTA_ROOT/server.pid")" 2>/dev/null
    rm -f "$OTA_ROOT/server.pid"
    log "OTA server stopped"
  else
    log "no OTA server running"
  fi
}

# ------------------------------------------------------------------ TestFlight

# App Store Connect rejects a build during processing (error 90626) when App
# Intent text names an Apple device, and by then xcodebuild has already printed
# "Upload succeeded". Catch it before spending an upload on it.
check_intent_text() {
  local hits
  hits="$(grep -rn -i -E '(IntentDescription\(|static var title: LocalizedStringResource = ).*(iphone|ipad|apple|[^a-z]mac[^a-z])' \
    "$1/antigravity-watch" --include='*.swift')"
  [ -z "$hits" ] && return 0
  log "App Intent text must not name an Apple device (error 90626):"
  printf '%s\n' "$hits" >&2
  return 1
}

cmd_testflight() {
  local work head xcconfig=() attempt uploaded=no
  head="$(git -C "$REPO_ROOT" rev-parse --short HEAD)" || die "not a git checkout"
  if [ -n "$(git -C "$REPO_ROOT" status --porcelain -- antigravity-watch)" ]; then
    log "note: uncommitted changes in antigravity-watch are left out, shipping $head"
  fi
  work="$(mktemp -d -t agytf)" || die "no temp folder"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  # Build an exported copy of HEAD: other sessions edit this checkout, and their
  # unfinished work must not reach the phone.
  mkdir -p "$work/src"
  git -C "$REPO_ROOT" archive "$head" antigravity-watch | tar -x -C "$work/src" || die "could not export $head"
  check_intent_text "$work/src" || exit 1
  if [ -f "$REPO_ROOT/antigravity-watch/LocalSigning.xcconfig" ]; then
    xcconfig=(-xcconfig "$REPO_ROOT/antigravity-watch/LocalSigning.xcconfig")
  fi

  log "archiving $head"
  xcodebuild archive \
    -project "$work/src/antigravity-watch/AntigravityWatch.xcodeproj" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$work/dd" \
    -archivePath "$work/app.xcarchive" \
    -allowProvisioningUpdates \
    "${xcconfig[@]}" > "$work/archive.log" 2>&1 \
    || { grep 'error:' "$work/archive.log" | head -10 >&2; die "archive failed"; }
  [ -d "$work/app.xcarchive/Products/Applications/$APP_NAME/Watch" ] || die "the archive has no Watch app"

  # Xcode picks the next free build number itself, so a routine upload needs no
  # version bump commit.
  cat > "$work/upload.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><true/>
</dict>
</plist>
PLIST

  for attempt in 1 2 3; do
    log "uploading to TestFlight, attempt $attempt"
    if xcodebuild -exportArchive \
      -archivePath "$work/app.xcarchive" \
      -exportOptionsPlist "$work/upload.plist" \
      -exportPath "$work/out" \
      -allowProvisioningUpdates > "$work/upload.log" 2>&1; then
      uploaded=yes
      break
    fi
    grep 'error:' "$work/upload.log" | head -10 >&2
    # Apple's signing service times out now and then. Anything else is real.
    grep -q 'timed out' "$work/upload.log" || break
  done
  [ "$uploaded" = yes ] || die "upload failed"
  log "uploaded $head. Apple still has to process it and can reject it at that point,"
  log "so check the final state on the TestFlight page in App Store Connect."
}

# ---------------------------------------------------------------- notification

notify() {
  local title="$1" body="$2" token="${LIFELOG_AUTH_TOKEN:-}"
  [ -n "$token" ] || return 0
  curl -s -m 5 -X POST "$LIFELOG_API/api/v1/notify" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $token" \
    -d "$(python3 -c '
import json,sys
print(json.dumps({"title":sys.argv[1],"body":sys.argv[2],"advisor_key":"ops","severity":"info"}))' "$title" "$body")" >/dev/null 2>&1
}

# iOS advertises _remotepairing._tcp on Wi-Fi only once the Mac has asked for a
# network connection and only while the phone is awake and unlocked. dns-sd
# never exits on its own and drops output when piped, so capture to a file and
# keep only the Wi-Fi interface index: the cable shows up as its own interface
# and would otherwise read as a working wireless path.
wifi_pairing_advertised() {
  local wifi_if wifi_idx out
  wifi_if="$(networksetup -listallhardwareports 2>/dev/null \
    | awk '/Hardware Port: Wi-Fi/{getline; print $2; exit}')"
  [ -n "$wifi_if" ] || return 1
  wifi_idx="$(python3 -c 'import socket,sys; print(socket.if_nametoindex(sys.argv[1]))' "$wifi_if" 2>/dev/null)"
  [ -n "$wifi_idx" ] || return 1
  out="$(mktemp -t agyrp)" || return 1
  timeout "${AGY_MDNS_WAIT:-6}" dns-sd -B _remotepairing._tcp > "$out" 2>&1
  local hit
  hit="$(awk -v idx="$wifi_idx" '$2 == "Add" && $4 == idx {print; exit}' "$out")"
  rm -f "$out"
  [ -n "$hit" ]
}

# --------------------------------------------------------------------- status

cmd_status() {
  local state transport tunnel dns pin
  state="$(device_state)"
  transport="$(echo "$state" | awk '{print $1}')"
  tunnel="$(echo "$state" | awk '{print $2}')"

  echo "phone ${PHONE_UDID:-not set, see ~/.config/agy/phone.env}"
  echo "  CoreDevice transport : $transport (tunnel $tunnel)"

  local wifi_adv=no
  if wifi_pairing_advertised; then wifi_adv=yes; fi
  if [ "$wifi_adv" = yes ]; then
    echo "  _remotepairing._tcp  : yes, on Wi-Fi"
  else
    echo "  _remotepairing._tcp  : no, cable interfaces only"
    echo "    -> no network pairing. Tick 'Connect via network' in Xcode > Window >"
    echo "       Devices and Simulators once while the cable is in, and keep the"
    echo "       phone awake and unlocked when you want a wireless install."
  fi

  dns="$(ts_dns_name)"
  echo "  tailscale name       : ${dns:-offline}"
  if ts_https_enabled; then
    echo "  tailscale HTTPS      : on, OTA over the internet is available"
  else
    echo "  tailscale HTTPS      : off"
    echo "    -> turn on HTTPS at https://login.tailscale.com/admin/dns to unlock"
    echo "       OTA installs from any network."
  fi

  pin="$(latest_pin)"
  if [ -n "$pin" ]; then
    echo "  latest pinned build  : $(basename "$pin")"
    sed 's/^/    /' "$pin/PIN.txt" 2>/dev/null
  else
    echo "  latest pinned build  : none"
  fi
}

case "${1:-status}" in
  status)   cmd_status ;;
  build)    cmd_build ;;
  install)  shift; cmd_install "${1:-}" ;;
  watch)    shift; cmd_watch "${1:-}" ;;
  ota)      shift; cmd_ota "${1:-}" ;;
  ota-stop) cmd_ota_stop ;;
  testflight) cmd_testflight ;;
  ship)     pin="$(cmd_build | tail -1)"; cmd_install "$pin" || cmd_watch "$pin" ;;
  *)        sed -n '2,32p' "$0"; exit 64 ;;
esac
