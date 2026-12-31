<div align="center">
  <img src="docs/assets/app-icon.png" alt="Agentwhistle Icon" width="128" height="128" />

  <h1>Agentwhistle</h1>
  <p><strong>Native iOS, Apple Watch, Dynamic Island &amp; macOS Notch Mission Control for Google Antigravity and Claude Code</strong></p>

  <p>
    <a href="https://github.com/loginov-kirill/antigravity-remote/actions"><img src="https://img.shields.io/github/actions/workflow/status/loginov-kirill/antigravity-remote/apple.yml?branch=main&label=macOS%20%2B%20iOS%20Build" alt="Build Status" /></a>
    <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Platforms-iOS%2017%2B%20%7C%20watchOS%2010%2B%20%7C%20macOS%2014%2B%20(Apple%20Silicon)-0A84FF?logo=apple&logoColor=white" alt="Platforms" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-22C55E" alt="MIT License" /></a>
  </p>

  <p>
    <a href="#why-agentwhistle">Why We Built This</a> ·
    <a href="#native-screenshots">Screenshots</a> ·
    <a href="#architecture--security">Architecture &amp; Zero-QR Crypto</a> ·
    <a href="#quick-start">Quick Start</a> ·
    <a href="docs/ARCHITECTURE_AND_ENGINEERING.md">Systems Deep Dive</a>
  </p>
</div>

> Agentwhistle used to be called Antigravity Remote. Folders, Xcode targets, bundle identifiers, app
> files and this repository keep their old names, because installed apps, their permissions and their
> saved settings are tied to them. `antigravity-hud` is Agentwhistle Notch, the app in the notch of the
> Mac. `antigravity-watch` holds the iPhone and Watch apps. `agent-pod` is the cockpit, a window on
> the Mac and a web page on the phone.

---

## Native Screenshots

<p align="center">
  <img src="docs/assets/01-mission-control.png" width="24%" alt="iOS Active Mission Control" />
  <img src="docs/assets/02-live-agent-approval.png" width="24%" alt="Live Agent Question Approval" />
  <img src="docs/assets/03-analytics-charts.png" width="24%" alt="Token & Step Analytics Charts" />
  <img src="docs/assets/04-live-previews-hub.png" width="24%" alt="Localhost Dev Tunnels & Live Previews" />
</p>

---

## Why Agentwhistle?

When you orchestrate **10+ parallel autonomous coding agents** in **Google Antigravity** (`Gemini 4 Carbon`, `Neon`, `Helium`, `/goal`, and subagent swarms) and in **Claude Code**, your bottleneck shifts from writing code to **human-in-the-loop steering away from your desk**: answering `ask_question` prompts, approving tool permissions and plans, reviewing diffs, unblocking terminal errors, and checking localhost dev previews on the go.

Browser-based QR remote dashboards break down in real daily mobile usage: mobile Safari tabs get evicted in the background, Cloudflare Quick Tunnel URLs rotate whenever your Mac wakes from sleep, and web wrappers lack Lock Screen Live Activities, Apple Watch haptics, iOS Share Sheet routing, and 120Hz native scrolling.

**Agentwhistle** is a **100% native Swift / SwiftUI / AppKit / WidgetKit / ActivityKit / WatchKit** companion ecosystem (~86,000 LOC of Swift, zero Electron, no third-party relay carrying your prompts):

| Capability | Web QR Remote Dashboard | **Agentwhistle (Native Suite)** |
| :--- | :---: | :---: |
| **UI Runtime** | Mobile browser tab | **100% Native SwiftUI (`120Hz` ProMotion)** |
| **Cellular Reconnect After Mac Wake** | Re-scan QR when tunnel URL rotates | **Automatic (`AES-256-GCM` Zero-QR Rendezvous)** |
| **Apple Watch Support** | None | **Native `watchOS` App + Wrist Haptics + Voice Reply** |
| **Lock Screen & Dynamic Island** | None | **Live Activities (`ActivityKit`) + Interactive Widgets** |
| **System-Wide Sharing** | Copy/paste manually | **iOS Share Extension (`AntigravityShare`) + Siri Intents** |
| **Desktop Footprint** | Browser tab | **Notch / 4-Edge 3-Status Strip (kernel file-system events, no polling loop)** |
| **Localhost Port Previews on 5G** | Manual port forwarding | **1-Tap HTTPS Dev Tunnels (any listening port, e.g. `localhost:3000`)** |
| **Slash Commands & Force-Send** | Raw text input | **Native `/goal` `/plan` Lexical Chips + `Send Now` Flush** |
| **Agent Crash Recovery** | Desktop-only `Retry` | **3-Tier Mobile `Retry` (resumes cascade without duplicate prompt)** |
| **Second Agent Runtime** | None | **Claude Code CLI as a first-class engine, with 1-tap handoff** |
| **Mac Asleep / Closed Lid** | Dashboard goes dark | **Automatic failover to your own 24/7 cloud bridge** |

---

## What's Inside the Monorepo

### 1. `AntigravityRemote` (iOS 17+ Native App)
- **Real-Time SSE + ETag Streaming**: Sub-second updates for running agents, recursive subagent hierarchies (`+N` badge), live thinking streams, and tool executions.
- **1-Tap Interactive `ask_question` Approvals**: Answer single-select, multi-select, or custom write-in agent prompts straight from your phone.
- **Protected Slash-Command Chips & Frontier Model Picker**: Native `/goal`, `/plan`, `/compact`, `/teamwork-preview`, and `/boost` chips (fetched live per engine, so your own installed commands show up too) plus instant switching across `Gemini 4 Carbon`, `Neon`, and `Helium` effort tiers (`Low` / `Med` / `High`, and `XHigh` on Neon and Helium).
- **Dual Engine: Antigravity and Claude Code**: Switch the whole app between Google Antigravity and your own installed Claude Code CLI. Claude chats stream the same way and add interactive tool-permission, `AskUserQuestion`, and plan approvals, a Claude model and effort picker, a permission-mode control, and the account's 5-hour and 7-day rate-limit windows. One tap hands a conversation over to the other engine and back.
- **Automatic Cloud Failover**: When the Mac sleeps or the lid closes, the phone moves status, streaming, new chats, sending, voice, and uploads over to your own 24/7 cloud bridge, names the Mac-only capabilities that are paused while it is there, and hands control back the moment the Mac wakes.
- **Immediate `Send Now` Delivery & 3-Tier `Retry`**: Wake timer-paused or running agents immediately (`NEXT_INVOCATION`), or recover `ERROR_MESSAGE`-terminated cascades in one tap.
- **Git Diff Viewer, Markdown Carousels & Swift Charts Analytics**: Inspect workspace diffs, swipe multi-slide artifact carousels with zoomable galleries, and track 7D/14D/30D token, step, and turn velocity.
- **1-Tap Localhost Previews (`LivePreviewsHubView`)**: Discover every listening dev server on your Mac (`:3000`, `:5173`, `:8080`, or whatever your stack binds) and open authenticated HTTPS preview tunnels directly inside iPhone.
- **Action Button & Siri App Intents**: One press opens whichever agent is waiting on you, resumes a live Walk-and-Talk session, or opens the instant New Chat composer.

### 2. `AntigravityWatch` & `AntigravityWatchWidgets` (watchOS 10+ Native App)
- Glanceable active, waiting, and completed agent cards on your wrist, each badged with the engine it runs on.
- Haptic alerts when an agent pauses on a question, with instant voice dictation (on-device Parakeet `CoreML` on the Apple Neural Engine, falling back to local `Whisper` and then Apple Speech) or quick-tap option replies.
- Watch face complications (`accessoryCircular` / `accessoryRectangular` / `accessoryInline`) with the live counters.

### 3. `AntigravityWidgets` & `AntigravityShare` (iOS Extensions)
- **Dynamic Island & Lock Screen Live Activities**: Watch step progress and active tool calls without unlocking your iPhone, kept current over push tokens while the app is suspended.
- **Home Screen & Lock Screen Widgets**: Live active/waiting counters, top chats, and per-model quota gauges + Control Center widgets for **New Chat**, **Walk & Talk**, and the smart action router.
- **System Share Sheet**: Share screenshots, stack traces, URLs, or text from any iOS app straight into an existing or new Antigravity project conversation.

### 4. `AntigravityHUD` (macOS 14+ Notch / Menu-Bar App & Encrypted Bridge)
- **Pixel-Locked MacBook Notch / 4-Edge 3-Status Strip**: Shows live `Running` (blue), `Waiting` (orange), and `Completed` (green) counts in the 38pt menu-bar band (`statusBar + 1`), unfolding an interactive non-activating `NSPanel` drawer on hover without stealing focus.
- **Zero-Locking, Zero-Polling SQLite WAL Watcher**: Watches `~/.gemini/antigravity/conversation_summaries.db-wal` through kernel file-system events (`O_EVTONLY` + a GCD vnode source over `kqueue`) and only ever opens the store in `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` mode, so it never takes a lock and never wakes up on a timer.
- **Color Labels Inside Antigravity**: Seven conversation colors in Antigravity's own sidebar and title bar, kept in sync both ways with the phone, the Watch and the cockpit (newest edit wins). Nothing else in Antigravity's window is changed, and its app files are never touched.
- **Claude Code Engine**: Drives your own installed `claude` CLI over its official `stream-json` + stdio control protocol, so your `CLAUDE.md` files, subscription login, skills, slash commands, hooks, and MCP servers are kept as-is rather than reimplemented. The strip, counters, drawer, and voice hotkeys all follow the selected engine.
- **Hands Chats To The Cockpit**: The cockpit (below) owns chats and automations. Clicking a Claude Code chat opens it in the cockpit window, and **Open Cockpit** in the menu leads to new chats, accounts, and quotas. The notch app itself stays the status strip, voice, and the bridge for iPhone and Watch.
- **Hands-Free Voice Summon ("Orbit")**: `⌥ Space` global hotkey and zero-CPU Apple Vocal Shortcuts integration with CoreAudio built-in mic routing (keeping AirPods in stereo A2DP) and phonetic project routing (`"in project <name> ..."`). Transcription runs on-device with Parakeet `CoreML` on the Apple Neural Engine by default, falling back to Apple Speech when the model is not installed.
- **Battery-Aware Sleep Handoff**: On AC power the Mac stays reachable for your phone with the display asleep. On battery it releases the wake assertion after an idle grace window (10 minutes with a cloud fallback configured, 20 without) so a MacBook in a bag sleeps instead of draining, and the phone follows the agents to the cloud.
- **Multi-Account Client Routing (`agy-profiles`)**: Run several Antigravity Desktop clients side by side, each signed into its own Google account, with one shared `~/.gemini/antigravity` store so projects and chat logs are identical everywhere. Every phone, watch and voice action is ranked across all clients' CDP windows (already-open chat -> same project -> sticky per-chat binding -> primary), so nothing has to be selected or switched by hand. See **[docs/MULTI_CLIENT_PROFILES.md](docs/MULTI_CLIENT_PROFILES.md)**.

### 5. `agent-pod` (Desktop & Phone Web Cockpit)
- **One Window For Both Runtimes**: A local Node daemon plus a React app that lists Claude Code sessions and Antigravity conversations side by side, with the same phases (working, waiting for you, done and unread, failed), the same inbox, and the same composer. Nothing of either runtime is reimplemented: Claude sessions run the installed `claude` binary through the official Agent SDK with the Claude Code preset and your own settings, and Antigravity conversations are read from the app's own store and steered in the running app.
- **Parallel Sessions In Git Worktrees**: Start a session in the main checkout or on a fresh branch in its own worktree, with a per-project setup script and a list of files to copy, so ten agents do not step on each other.
- **Diff Review, Terminal, Checkpoints**: Review a session's diff with inline notes that go back to the agent, open the same conversation in the real Claude Code terminal interface, and roll a worktree back to a checkpoint.
- **Multi-Account Antigravity**: Every signed-in Antigravity client shows up with its own label and quota, and a conversation is steered in the window that already holds it.
- **Same Screens On The Phone**: The daemon binds loopback, and optionally this Mac's Tailscale address, so the phone opens the identical interface with no cloud relay in between. `make pod` serves it, `make pod-pair` prints the link.

### 6. `cloud-hetzner` (Optional 24/7 Headless Linux Bridge)
- Runs the official Antigravity CLI on your own headless Ubuntu server and serves the **same** REST + SSE protocol as the Mac notch app, so the unmodified iPhone, Watch, widget, and Share Extension talk to it without knowing the difference.
- Ships a `Dockerfile`, a compose file, a `Caddy` TLS config, `systemd` units, a one-shot Ubuntu bootstrap script, and a test suite. Zero third-party Python dependencies. See **[cloud-hetzner/README.md](cloud-hetzner/README.md)**.
- Entirely optional. Without it the suite works exactly as before, and the phone simply waits for the Mac.

### 7. `harness_doctor.py` (Fast Harness Self-Diagnostics)
- **Zero-Dependency Audit (`make doctor`)**: Checks `language_server_real` and SQLite WAL health, `GEMINI.md`/`AGENTS.md` byte caps (20 KB soft, 24 KB hard), `hooks.json` GUI `PATH` safety, the notch app bridge on `:17389`, a local Ollama if you use one, all configured stdio and remote JSON-RPC MCP servers, and `LaunchAgents`, in a few seconds (`--json`, `--offline`, `--fix-safe`).
- **Your Own Checks**: Drop a `harness_doctor_local.py` into `~/.config/agy/` and its checks join the same report. The format is described at the top of `harness_doctor.py`.

### 8. Build & Release Tooling
- **`make release VERSION=x.y.z`**: Bumps `MARKETING_VERSION`, `CURRENT_PROJECT_VERSION`, and every `Info.plist` together, and turns the `CHANGELOG.md` Unreleased section into a dated release. Dry run by default. See **[docs/RELEASING.md](docs/RELEASING.md)**.
- **`make phone-status` / `phone-ship` / `phone-watch` / `phone-ota`**: Install a signed Release build on a physical iPhone over the USB cable, over Wi-Fi, or over the air from another network, with every build pinned to its version, build number, and git HEAD. See **[docs/PHONE_BUILD_DELIVERY.md](docs/PHONE_BUILD_DELIVERY.md)**.

---

## Architecture & Security

Read the full deep dive in **[docs/ARCHITECTURE_AND_ENGINEERING.md](docs/ARCHITECTURE_AND_ENGINEERING.md)** and **[SECURITY.md](SECURITY.md)**.

- **No Third-Party Relay Carries Your Prompts**: Your prompts, diffs, and artifacts flow between your Mac (`127.0.0.1:17389`) and your iPhone/Watch over a transport you own, tried in this order: a Tailscale WireGuard mesh address, local Wi-Fi (Bonjour `_antigravity-hud._tcp`), your own ephemeral Cloudflare Quick Tunnel (`cloudflared`), and finally your own 24/7 cloud bridge if you run one. There is no vendor-hosted dashboard or message broker in the path.
- **Where Third Parties Do Appear**: The rendezvous beacon that tells your phone the Mac's current address is published to a public `ntfy.sh` topic and, optionally, to a private GitHub Gist. Both carry only `AES-256-GCM` ciphertext under a key your phone and Mac already share, and the topic name itself is an `HMAC-SHA256` derivative of the pairing token, but the requests themselves are visible to those services. Cloudflare terminates the quick tunnel when you enable it.
- **192-Bit CSPRNG Pairing Token**: Generated locally via `SecRandomCopyBytes` on first launch, stored in the iOS Keychain on the phone and Watch (`SharedBridgeStore`) and in `UserDefaults` plus a `0600` identity file on the Mac.
- **`AES-256-GCM` Encrypted Zero-QR Cloud Rendezvous**: When your Mac wakes from sleep and `cloudflared` assigns a new `*.trycloudflare.com` URL, `RemoteTunnelManager` derives a 256-bit key via `HKDF-SHA256` from your pairing token and publishes an authenticated `AES-256-GCM` ciphertext beacon, so your iPhone reconnects on its own without ever exposing your tunnel URL in plaintext and without a QR rescan.
- **Peer-Address Authentication**: The bridge decides whether a request is local from the socket's real peer address, never from a client-supplied `Host` header, and compares bearer tokens in constant time. Anything that is not genuinely loopback must present the token.

---

## Quick Start

### 1. Install the Notch App + Bridge

Requirements: macOS 14.0+ on Apple Silicon (the notch app is built `arm64`-only), a Swift toolchain from
Xcode or the Command Line Tools (`xcode-select --install`), and Google Antigravity installed.
The Claude Code engine additionally needs the `claude` CLI installed and logged in.

```bash
curl -fsSL https://raw.githubusercontent.com/loginov-kirill/antigravity-remote/main/scripts/install.sh | bash
```

The script checks the Mac, tells you plainly what is missing, builds the notch app, installs
`/Applications/AntigravityHUD.app`, and launches it. It refuses to replace a notch app that is already
running, because a running notch app is the parent of the Claude Code sessions it started. Use
`make -C antigravity-hud restart` for that instead.

From a checkout it builds the checkout; from anywhere else it clones into `~/antigravity-remote`
first (override with `AGY_SRC`). To do it by hand:

```bash
git clone https://github.com/loginov-kirill/antigravity-remote.git
cd antigravity-remote/antigravity-hud
make install && open /Applications/AntigravityHUD.app
```

Click the sparkles icon in your macOS Menu Bar (it turns into a speech bubble when an agent is
waiting on you, and a check mark when everything is done) -> **Connect iPhone / QR Code...**
(`cloudflared` is downloaded automatically if you enable Internet Access).

### 2. Build & Install the iOS + Apple Watch Apps

There is no App Store build yet, so the phone and Watch apps are built from source in Xcode.

1. Open `antigravity-watch/AntigravityWatch.xcodeproj` in Xcode.
2. In **Signing & Capabilities**, select your Apple Developer / Personal Team for all five targets: `AntigravityRemote`, `AntigravityWidgets`, `AntigravityShare`, `AntigravityWatch`, and `AntigravityWatchWidgets`.
3. Build and run `-configuration Release` onto your iPhone (and paired Apple Watch).
4. On iPhone, either pick your Mac automatically under **Discovered Macs on Wi-Fi** (Bonjour) or scan the QR code from the notch app once: future cellular/Wi-Fi transitions and tunnel URL rotations reconnect automatically.

On a free personal team an installed build stops launching after 7 days and has to be rebuilt. A
paid Apple Developer Program membership raises that to a year.

### 3. Optional: the Cockpit

Both runtimes in one window, on this Mac and on the phone. Needs Node 22+.

```bash
make pod        # builds the web app, then serves it on 127.0.0.1:7717
make pod-pair   # prints the pairing link (it carries a secret token, treat it like a password)
```

---

## License & Disclaimer

Released under the [MIT License](LICENSE). Built by [Kirill Loginov](https://solotounicorn.com) ([@solotounicorn](https://x.com/solotounicorn)).

*Disclaimer: Agentwhistle is an independent, community-built open-source companion project and is not affiliated with, sponsored by, or endorsed by Google LLC or Google DeepMind.*
