<div align="center">
  <img src="docs/assets/app-icon.png" alt="Antigravity Remote Icon" width="128" height="128" />

  <h1>Antigravity Remote</h1>
  <p><strong>Native iOS, Apple Watch, Dynamic Island &amp; macOS Notch Mission Control for Google Antigravity and Claude Code</strong></p>

  <p>
    <a href="https://github.com/loginov-kirill/antigravity-remote/actions"><img src="https://img.shields.io/github/actions/workflow/status/loginov-kirill/antigravity-remote/ci.yml?branch=main&label=macOS%20%2B%20iOS%20Build" alt="Build Status" /></a>
    <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138?logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Platforms-iOS%2017%2B%20%7C%20watchOS%2010%2B%20%7C%20macOS%2014%2B-0A84FF?logo=apple&logoColor=white" alt="Platforms" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E" alt="MIT License" /></a>
  </p>

  <p>
    <a href="#why-antigravity-remote">Why We Built This</a> ·
    <a href="#native-screenshots">Screenshots</a> ·
    <a href="#architecture--security">Architecture &amp; Zero-QR Crypto</a> ·
    <a href="#quick-start-60-seconds">Quick Start</a> ·
    <a href="docs/ARCHITECTURE_AND_ENGINEERING.md">Systems Deep Dive</a>
  </p>
</div>

---

## Native Screenshots

<p align="center">
  <img src="docs/assets/01-mission-control.png" width="24%" alt="iOS Active Mission Control" />
  <img src="docs/assets/02-live-agent-approval.png" width="24%" alt="Live Agent Question Approval" />
  <img src="docs/assets/03-analytics-charts.png" width="24%" alt="Token & Step Analytics Charts" />
  <img src="docs/assets/04-live-previews-hub.png" width="24%" alt="Localhost Dev Tunnels & Live Previews" />
</p>

---

## Why Antigravity Remote?

When you orchestrate **10+ parallel autonomous coding agents** in **Google Antigravity** (`Gemini 4 Carbon`, `Neon`, `Hydrogen`, `/goal`, and subagent swarms), your bottleneck shifts from writing code to **human-in-the-loop steering away from your desk**: answering `ask_question` prompts, reviewing diffs, unblocking terminal errors, and checking localhost dev previews on the go.

Browser-based QR remote dashboards break down in real daily mobile usage: mobile Safari tabs get evicted in the background, Cloudflare Quick Tunnel URLs rotate whenever your Mac wakes from sleep, and web wrappers lack Lock Screen Live Activities, Apple Watch haptics, iOS Share Sheet routing, and 120Hz native scrolling.

**Antigravity Remote** is a **100% native Swift / SwiftUI / AppKit / WidgetKit / ActivityKit / WatchKit** companion ecosystem (~35,000 LOC, zero Electron, zero third-party SaaS servers):

| Capability | Web QR Remote Dashboard | **Antigravity Remote (Native Suite)** |
| :--- | :---: | :---: |
| **UI Runtime** | Mobile browser tab | **100% Native SwiftUI (`120Hz` ProMotion)** |
| **Cellular Reconnect After Mac Wake** | Re-scan QR when tunnel URL rotates | **Automatic (`<500ms` `AES-256-GCM` Zero-QR Rendezvous)** |
| **Apple Watch Support** | None | **Native `watchOS` App + Wrist Haptics + Voice Reply** |
| **Lock Screen & Dynamic Island** | None | **Live Activities (`ActivityKit`) + Interactive Widgets** |
| **System-Wide Sharing** | Copy/paste manually | **iOS Share Extension (`AntigravityShare`) + Siri Intents** |
| **Desktop Footprint** | Browser tab | **Notch / 4-Edge 3-Status Strip (`<0.1%` idle CPU via `kqueue`)** |
| **Localhost Port Previews on 5G** | Manual port forwarding | **1-Tap HTTPS Dev Tunnels (`localhost:3000` on iPhone)** |
| **Slash Commands & Force-Send** | Raw text input | **Native `/goal` `/plan` Lexical Chips + `Send Now` Flush** |
| **Agent Crash Recovery** | Desktop-only `Retry` | **3-Tier Mobile `Retry` (resumes cascade without duplicate prompt)** |

---

## What's Inside the Monorepo

### 1. `AntigravityRemote` (iOS 17+ Native App)
- **Real-Time SSE + ETag Streaming**: Sub-second updates for running agents, recursive subagent hierarchies (`+N` badge), live thinking streams, and tool executions.
- **1-Tap Interactive `ask_question` Approvals**: Answer single-select, multi-select, or custom write-in agent prompts straight from your phone.
- **Protected Slash-Command Chips & Frontier Model Picker**: Native `/goal`, `/plan`, `/compact`, `/teamwork-preview`, and `/boost` chips plus instant switching across `Gemini 4 Carbon`, `Neon`, and `Hydrogen` effort tiers (`Low` / `Med` / `High` / `XHigh`).
- **Immediate `Send Now` Delivery & 3-Tier `Retry`**: Wake timer-paused or running agents immediately (`NEXT_INVOCATION`), or recover `ERROR_MESSAGE`-terminated cascades in one tap.
- **Git Diff Viewer, Markdown Carousels & Swift Charts Analytics**: Inspect workspace diffs, swipe multi-slide artifact carousels with zoomable galleries, and track 7D/14D/30D token, step, and turn velocity.
- **1-Tap Localhost Previews (`LivePreviewsHubView`)**: Discover listening dev servers on your Mac (`:3000`, `:5173`, `:8080`) and open authenticated HTTPS preview tunnels directly inside iPhone.

### 2. `AntigravityWatch` (watchOS 10+ Native App)
- Glanceable active, waiting, and completed agent cards on your wrist.
- Haptic alerts when an agent pauses on a question, with instant voice dictation (`Whisper CLI` / `Apple Speech`) or quick-tap option replies.

### 3. `AntigravityWidgets` & `AntigravityShare` (iOS Extensions)
- **Dynamic Island & Lock Screen Live Activities**: Watch step progress and active tool calls without unlocking your iPhone.
- **Home Screen & Lock Screen Widgets**: Live active/waiting counters, top chats, and per-model quota gauges (`Carbon` / `Neon` / `Hydrogen`) + Control Center **New Chat** widget.
- **System Share Sheet**: Share screenshots, stack traces, URLs, or text from any iOS app straight into an existing or new Antigravity project conversation.

### 4. `AntigravityHUD` (macOS 14+ Notch / Menu-Bar App & Encrypted Bridge)
- **Pixel-Locked MacBook Notch / 4-Edge 3-Status Strip**: Shows live `Running` (blue), `Waiting` (orange), and `Completed` (green) counts in the 38pt menu-bar band (`statusBar + 1`), unfolding an interactive non-activating `NSPanel` drawer on hover without stealing focus.
- **Zero-Locking SQLite WAL Watcher (`<0.1%` Idle CPU)**: Uses kernel `kqueue` (`EVFILT_VNODE`) on `~/.gemini/antigravity/conversation_summaries.db-wal` in `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` mode.
- **Optional Desktop Sidebar Power-Ups**: Bidirectional 7-color conversation tags (`LWW` sync), collapsible `Automations (N)` grouping for scheduled sidecars, interactive list checkboxes, and per-project model/effort memory.
- **Hands-Free Voice Summon ("Orbit")**: `⌥ Space` global hotkey and zero-CPU Apple Vocal Shortcuts integration with CoreAudio built-in mic routing (keeping AirPods in stereo A2DP) and phonetic project routing (`"in project <name> ..."`).
- **Multi-Account Client Routing (`agy-profiles`)**: Run several Antigravity Desktop clients side by side, each signed into its own Google account, with one shared `~/.gemini/antigravity` store so projects and chat logs are identical everywhere. Every phone, watch and voice action is ranked across all clients' CDP windows (already-open chat -> same project -> sticky per-chat binding -> primary), so nothing has to be selected or switched by hand. See **[docs/MULTI_CLIENT_PROFILES.md](docs/MULTI_CLIENT_PROFILES.md)**.

### 5. `harness_doctor.py` (Sub-3-Second Harness Self-Diagnostics)
- **Zero-Dependency 360-Degree Audit (`make doctor`)**: Concurrently verifies `language_server_real` & SQLite WAL health, `<20 KB` `GEMINI.md`/`AGENTS.md` byte caps, `hooks.json` GUI `PATH` safety, local daemons (`:17389` lock-free `/api/health`, `:17420`, `:17435`, `:9222`, `:11434`), `Cognee` Kuzu lock/CPU contention, all configured stdio & remote JSON-RPC MCP servers, OAuth token refresh grants, and `LaunchAgents` in `~2.5s` (`--json`, `--offline`, `--fix-safe`).

---

## Architecture & Security

Read the full deep dive in **[docs/ARCHITECTURE_AND_ENGINEERING.md](docs/ARCHITECTURE_AND_ENGINEERING.md)** and **[SECURITY.md](SECURITY.md)**.

- **Zero Third-Party Relay Servers**: Your prompts, diffs, and artifacts flow directly between your Mac (`127.0.0.1:17389`) and your iPhone/Watch over local Wi-Fi (Bonjour `_antigravity-hud._tcp`) or your own ephemeral Cloudflare Quick Tunnel (`cloudflared`).
- **192-Bit CSPRNG Pairing Token**: Generated locally via `SecRandomCopyBytes` on first launch and stored in the iOS Keychain (`SharedBridgeStore`).
- **`AES-256-GCM` Encrypted Zero-QR Cloud Rendezvous**: When your Mac wakes from sleep and `cloudflared` assigns a new `*.trycloudflare.com` URL, `RemoteTunnelManager` derives a 256-bit key via `HKDF-SHA256` from your pairing token and publishes an authenticated `AES-256-GCM` ciphertext beacon so your iPhone reconnects in `<500ms` without ever exposing your tunnel URL in plaintext.

---

## Quick Start (60 Seconds)

### 1. Build & Launch the macOS HUD + Bridge

Requirements: macOS 14.0+ and Xcode 16+ (or Command Line Tools) + Google Antigravity installed.

```bash
git clone https://github.com/loginov-kirill/antigravity-remote.git
cd antigravity-remote/antigravity-hud

# Compile and install /Applications/AntigravityHUD.app
make install
open /Applications/AntigravityHUD.app
```

Click the `✦` icon in your macOS Menu Bar -> **Connect iPhone / QR Code…** (`cloudflared` is downloaded automatically if you enable Internet Access).

### 2. Build & Install the iOS + Apple Watch Apps

1. Open `antigravity-watch/AntigravityWatch.xcodeproj` in Xcode.
2. In **Signing & Capabilities**, select your Apple Developer / Personal Team for the `AntigravityRemote`, `AntigravityWidgets`, `AntigravityShare`, and `AntigravityWatch` targets.
3. Build and run `-configuration Release` onto your iPhone (and paired Apple Watch).
4. On iPhone, either pick your Mac automatically under **Discovered Macs on Wi-Fi** (Bonjour) or scan the QR code from `AntigravityHUD` once — future cellular/Wi-Fi transitions and tunnel URL rotations reconnect automatically.

---

## License & Disclaimer

Released under the [MIT License](LICENSE). Built by [Kirill Loginov](https://solotounicorn.com) ([@solotounicorn](https://x.com/solotounicorn)).

*Disclaimer: Antigravity Remote is an independent, community-built open-source companion project and is not affiliated with, sponsored by, or endorsed by Google LLC or Google DeepMind.*
