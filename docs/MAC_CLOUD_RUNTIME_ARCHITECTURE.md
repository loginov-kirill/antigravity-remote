# Mac and Cloud Bridge: What Runs Where

The phone and Watch apps can talk to two hosts: the notch app (`AntigravityHUD`) on your Mac, and the optional headless bridge from `cloud-hetzner/` on your own server. This page describes the split between them and how the phone moves from one to the other.

---

## 1. Two hosts, one protocol

| | Mac (`AntigravityHUD`) | Server (`agy_linux_bridge.py`) |
| :--- | :--- | :--- |
| **Runs** | Antigravity Desktop and the Claude Code CLI | The headless `agy` CLI and the Claude Code CLI |
| **Only here** | Xcode builds, physical devices, macOS Keychain, CoreAudio, your logged-in browser | Works while the Mac is asleep or off |
| **Network** | Loopback, local Wi-Fi, Tailscale, optional quick tunnel | HTTPS through Caddy with bearer auth |

Both serve the same REST and SSE endpoints, so the apps need no separate mode for the server.

---

## 2. Automatic failover

```text
iPhone, Apple Watch, Share Extension, widgets
   |
   |-- Mac awake: use it directly over Wi-Fi, Tailscale or its HTTPS tunnel.
   |              The phone learns the server address from the Mac along the way.
   |
   `-- Mac asleep or unreachable: status, streaming, new chats, sending, voice and
                  uploads move to the server. The app names the Mac-only capabilities
                  that are paused and keeps probing for the Mac.
```

When the Mac answers again, the phone hands control back to it without any action from you.

---

## 3. Rules worth keeping if you copy state between the two

- **Never copy a live session store.** Messenger sessions, browser profiles and cookie files belong to one machine. Two hosts using the same session from two addresses is a common way to get both signed out.
- **Never copy a live SQLite file over another one.** Take a snapshot with `sqlite3 source.db ".backup copy.db"`, and merge rows if both sides write.
- **Never expose a Chrome debugging port** outside loopback. It gives full control of every logged-in account in that profile.
- **Run each scheduled job on one host only**, otherwise it fires twice.
