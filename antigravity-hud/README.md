# Antigravity HUD & Bridge Server (macOS)

Native, ultra-lightweight macOS Mission Control (`Swift` + `SwiftUI` + `AppKit` + `SQLite3` + `CryptoKit`) that docks directly into the MacBook Notch / Menu Bar (or any screen edge) and acts as the encrypted local + internet bridge for **Antigravity Remote** on iPhone and Apple Watch.

---

## Key Capabilities

- **Menu-Bar / Notch 3-Status Strip & Hover Drawer (`<0.1%` Idle CPU)**:
  - Docks a pixel-aligned 3-status counter (`Running` · `Waiting for Input` · `Completed`) into the 38pt MacBook Notch / Menu-Bar band or any screen edge (`Top`, `Left`, `Right`, `Bottom`, or `Floating` non-activating `NSPanel`).
  - Clicking a status counter cycles directly to the corresponding Google Antigravity window; hovering unfolds the full interactive HUD drawer without stealing keyboard focus.
- **Claude Code Chats Open in Pod**:
  - Clicking a Claude Code chat asks the local Pod daemon (`127.0.0.1:7717`) for it and shows it in `Pod.app` over an `agentpod://session/<id>` link. Without Pod, or for a chat Pod does not have, it falls back to Claude Desktop or `claude --resume` in Terminal, but never resumes a session that is still working.
  - `defaults write com.solotounicorn.AntigravityHUD openClaudeChatsInPodV1 -bool false` turns the Pod step off.
  - Sessions started from the phone run detached and survive a HUD restart. One that sat idle for 15 minutes is asked to quit, and killed after 10 more seconds if it does not.
  - **Open Cockpit** in the menu and in the drawer brings Pod forward. New chats, accounts, quotas and automations live there, not in the HUD.
- **Zero-Locking Real-Time Agent Telemetry**:
  - Opens `~/.gemini/antigravity/conversation_summaries.db` in `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` mode and subscribes to kernel `kqueue` WAL write events via `DispatchSource`.
  - Streams the tail of each active conversation's `transcript.jsonl` to surface exact live tool steps (`Reading file...`, `Editing...`, `Running command...`, `MCP...`, `Thinking...`), recursive subagent counts (`+N`), terminal agent errors (`Retry`), and interactive `ask_question` prompts.
- **Local HTTP/SSE Bridge (`:17389`) & Self-Healing Cloudflare Quick Tunnel**:
  - Serves low-latency REST + Server-Sent Events (`/api/status`, `/api/events`, `/api/chat/{id}/messages`, `/api/chat/{id}/send`, `/api/chat/{id}/retry`, `/api/analytics`) with Bonjour (`_antigravity-hud._tcp`) LAN discovery.
  - Manages an automatic `cloudflared` HTTPS Quick Tunnel with `PreventUserIdleSystemSleep` assertions and AES-256-GCM (`HKDF-SHA256`) encrypted endpoint beacons (`ntfy.sh` + optional GitHub Gist) so paired iOS devices reconnect automatically when ephemeral tunnel URLs rotate.
- **Desktop Antigravity Sidebar Enhancements (Optional)**:
  - Per-conversation 7-color labels synced bidirectionally between Desktop and iOS (`LWW` timestamps).
  - Automatic collapsible `Automations (N)` section for scheduled sidecar agents.
  - Interactive list checkboxes (`1`, `2`, `3`...) for multi-selecting agent options, plus per-project last-used model & effort memory.
- **Hands-Free Voice Summon ("Orbit")**:
  - Zero-idle-CPU global hotkey (`⌥ Space`) and native Apple Shortcuts / Vocal Shortcuts integration with CoreAudio built-in mic routing (preserving AirPods stereo A2DP) and phonetic project routing (`"in project <name> ..."`).

---

## Build & Run

```bash
cd antigravity-hud

# Compile bin/AntigravityHUD.app
make

# Compile and launch locally
make run

# Install into /Applications/AntigravityHUD.app
make install
```
