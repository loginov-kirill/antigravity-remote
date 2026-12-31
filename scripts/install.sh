#!/usr/bin/env bash
# One-command install for the macOS side of Agentwhistle: checks what the
# machine needs, builds the notch app (AntigravityHUD.app) from source, and puts it in /Applications.
#
#   curl -fsSL https://raw.githubusercontent.com/loginov-kirill/antigravity-remote/main/scripts/install.sh | bash
#
# Run it inside a checkout and it builds that checkout. Run it anywhere else and
# it clones into $AGY_SRC (default ~/antigravity-remote) first.
#
# Flags: --force replaces a running notch app, --no-open skips launching the app.
set -euo pipefail

# The name people read. tests/test_product_name.py keeps it equal to the apps.
PRODUCT_NAME="Agentwhistle"
AGY_SRC="${AGY_SRC:-$HOME/antigravity-remote}"
REPO_URL="${AGY_REPO_URL:-https://github.com/loginov-kirill/antigravity-remote.git}"
FORCE=0
OPEN_APP=1

for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --no-open) OPEN_APP=0 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install: unknown flag $arg" >&2; exit 2 ;;
  esac
done

if [ -t 1 ]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; Z=$'\033[0m'
else B=; G=; Y=; R=; Z=; fi

ok()   { printf '  %s+%s %s\n' "$G" "$Z" "$1"; }
warn() { printf '  %s!%s %s\n' "$Y" "$Z" "$1"; }
die()  { printf '\n%serror%s %s\n' "$R" "$Z" "$1" >&2; exit 1; }
step() { printf '\n%s%s%s\n' "$B" "$1" "$Z"; }

step "Checking this Mac"

[ "$(uname -s)" = "Darwin" ] || die "$PRODUCT_NAME Notch is a macOS app. This is $(uname -s)."

macos_major=$(sw_vers -productVersion | cut -d. -f1)
if [ "$macos_major" -lt 14 ]; then
  die "macOS 14 (Sonoma) or newer is required. This Mac runs $(sw_vers -productVersion)."
fi
ok "macOS $(sw_vers -productVersion)"

if [ "$(uname -m)" != "arm64" ]; then
  die "The notch app is built arm64-only, so it needs an Apple Silicon Mac. This one is $(uname -m)."
fi
ok "Apple Silicon"

# The HUD builds with swiftc straight from the Xcode toolchain or the Command
# Line Tools; a full Xcode install is only needed for the iPhone and Watch apps.
if ! xcode-select -p >/dev/null 2>&1; then
  die "No Swift toolchain found. Install one with:  xcode-select --install"
fi
if ! command -v swiftc >/dev/null 2>&1 && [ ! -x "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" ]; then
  die "xcode-select points at $(xcode-select -p) but there is no swiftc there. Try:  xcode-select --install"
fi
ok "Swift toolchain at $(xcode-select -p)"

step "Checking what $PRODUCT_NAME will talk to"

if [ -d "$HOME/.gemini/antigravity" ]; then
  ok "Google Antigravity store found"
else
  warn "No ~/.gemini/antigravity yet. Install Google Antigravity and open it once,"
  warn "or run the notch app on the Claude Code engine only."
fi

if command -v claude >/dev/null 2>&1; then
  ok "Claude Code $(claude --version 2>/dev/null | head -1)"
else
  warn "No 'claude' on the PATH. The Claude Code engine stays off until it is installed."
fi

if command -v node >/dev/null 2>&1; then
  node_major=$(node -v | sed 's/^v//' | cut -d. -f1)
  if [ "$node_major" -ge 22 ]; then
    ok "Node $(node -v), so the cockpit can run too"
  else
    warn "Node $(node -v) is older than the 22 the cockpit needs. The notch app does not care."
  fi
else
  warn "No Node. The notch app does not need it, the cockpit does."
fi

step "Getting the source"

if [ -f "antigravity-hud/Makefile" ]; then
  SRC="$PWD"
  ok "Building the checkout in $SRC"
else
  command -v git >/dev/null 2>&1 || die "git is needed to clone the source. Install Xcode Command Line Tools."
  if [ -d "$AGY_SRC/.git" ]; then
    git -C "$AGY_SRC" pull --ff-only >/dev/null 2>&1 || warn "Could not fast-forward $AGY_SRC, building what is there."
    ok "Updated $AGY_SRC"
  else
    git clone --depth 1 "$REPO_URL" "$AGY_SRC"
    ok "Cloned into $AGY_SRC"
  fi
  SRC="$AGY_SRC"
fi

step "Building $PRODUCT_NAME Notch"

# A running HUD is the parent of the Claude Code sessions it started, so replacing
# it underneath someone mid-turn is rude. `make restart` knows how to do it safely.
hud_pid=$(ps -ax -o pid=,command= | awk '/Antigravity[H]UD\.app\/Contents\/MacOS\/AntigravityHUD/ {print $1; exit}' || true)
if [ -n "$hud_pid" ] && [ "$FORCE" -eq 0 ]; then
  die "$PRODUCT_NAME Notch is already running (pid $hud_pid).
       Update it safely with:  make -C \"$SRC/antigravity-hud\" restart
       Or re-run this script with --force to replace it anyway."
fi

make -C "$SRC/antigravity-hud" install
ok "Installed /Applications/AntigravityHUD.app"

# Built locally, so there is no quarantine flag and no Gatekeeper prompt. A
# downloaded build would need Developer ID notarization instead.
if [ "$OPEN_APP" -eq 1 ]; then
  [ -n "$hud_pid" ] && kill "$hud_pid" 2>/dev/null || true
  open /Applications/AntigravityHUD.app
  ok "Launched"
fi

cat <<DONE

${B}Done.${Z} The sparkles icon is in your menu bar. It turns into a speech bubble
when an agent is waiting on you and a check mark when everything is finished.

Next:
  1. Click the icon, then "Connect iPhone / QR Code..." to pair a phone.
  2. Build the iPhone and Watch apps from antigravity-watch/AntigravityWatch.xcodeproj
     (needs Xcode and your own signing team). See the README.
  3. Optional: the cockpit, for both runtimes in one window.
       make -C "$SRC" pod        # serves it
       make -C "$SRC" pod-pair   # prints the link

Source lives in $SRC
DONE
