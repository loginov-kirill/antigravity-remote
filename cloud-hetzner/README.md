# Hetzner Germany 24/7 Headless Linux Cloud Stack (`cloud-hetzner/`)

Run **Google Antigravity** (`agy` CLI on your existing **Google AI Ultra** subscription), **`AntigravityRemote` (iOS & Apple Watch)**, **`Lifelog` 24/7 Cloud Daemon**, and **`Day Copilot` Proactive Orchestrator** continuously on a **Hetzner Cloud Germany VPS** (`Ubuntu 24.04 LTS`) so your autonomous agents, voice pipelines, and mobile mission control stay online 24/7 even when your MacBook is shut off.

---

## 1. Architecture Overview

```text
  iPhone (AntigravityRemote, Widgets, Share, Lifelog)  &  Apple Watch (AntigravityWatch)
                                       │
                    HTTPS / TLS 1.3 (Let's Encrypt / ZeroSSL)
              + Edge Bearer Auth + Zero-Buffer SSE (`flush_interval -1`)
              + AES-256-GCM Zero-QR Cloud Rendezvous (`ntfy.sh` + Gist)
                                       ▼
                     ┌───────────────────────────────────┐
                     │   Caddy v2 Reverse Proxy (:443)   │
                     └─────────┬───────────────┬─────────┘
                               │               │
         `127.0.0.1:17389`     ▼               ▼     `127.0.0.1:17420` (`/lifelog/*`)
 ┌───────────────────────────────────┐   ┌──────────────────────────────────────────┐
 │      agy_linux_bridge.py          │   │          lifelog_daemon.py               │
 │  Asyncio REST + SSE Bridge Server │   │  WAL SQLite + FTS5 + Cross-Device Dedup  │
 │  - Parallel warm `agy` sessions   │   │  + Task Orchestrator + Google Drive Sync │
 │  - `--input-format stream-json`   │   └────────────────────┬─────────────────────┘
 │  - Read-only SQLite + JSONL parse │                        │
 └───────────┬───────────────┬───────┘                        │
             │               ▲                                ▼
             ▼               └────────── `127.0.0.1` ─────────┴─────────────────────┐
 ┌───────────────────────────────────┐   ┌──────────────────────────────────────────┐
 │   Official `agy` CLI (`v1.5+`)    │   │          day_copilot daemon              │
 │  `agy login --no-browser` (Ultra) │   │  Routine Learner + Calendar Briefs +     │
 │  D-Bus Headless GNOME Keyring     │   │  Open-Loops + Voice Task Dispatcher      │
 └───────────────────────────────────┘   └──────────────────────────────────────────┘
```

### Why Hetzner Cloud VPS Over Bare-Metal Dedicated (`AX42`)?
LLM reasoning (`Gemini 4 Carbon High`, `Neon`, `Hydrogen`, `Claude Opus/Sonnet 5.5`) runs on Google's cloud infrastructure under your existing **Google AI Ultra** quota, so the Germany host only needs fast multi-core CPU, 8–16 GB RAM, NVMe storage, and instant cloud snapshots:

| Hetzner Cloud Plan | Region (Germany) | Architecture | vCPU / RAM / NVMe | Approx. Monthly Cost | Best For |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`CAX31`** *(Best Value)* | Falkenstein (`fsn1`) / Nuremberg (`nbg1`) | Arm64 (`linux_arm64` native `agy`) | `8 vCPU` / `16 GB RAM` / `160 GB NVMe` | `~€12.5–€14.5/mo` | 10+ parallel `agy` agents + Lifelog + Day Copilot (4x cheaper than `$64/mo` bare-metal) |
| **`CPX31`** *(x86 Alternative)* | Falkenstein (`fsn1`) / Nuremberg (`nbg1`) | x86_64 (`linux_amd64` native `agy`) | `4 vCPU` / `8 GB RAM` / `160 GB NVMe` | `~€15–€16.5/mo` | Workloads requiring x86_64-only third-party binaries |

---

## 2. Wire-Protocol Compatibility with `AntigravityRemote` (iOS & watchOS)

`agy_linux_bridge.py` is a zero-dependency Python 3.10+ (`asyncio` + `sqlite3`) drop-in Linux replacement for macOS `WatchBridgeServer.swift`:

- **Core Status & Real-Time Streaming**:
  - `GET /api/ping`, `GET /api/status`
  - `GET /api/stream` & `GET /api/events` (SSE `event: status` frames + 15s `: keepalive` heartbeats + `X-Accel-Buffering: no`)
  - `GET /api/recent-chats?offset=0&limit=40&q=...` & `GET /api/archived-chats?offset=0&limit=40&q=...`
- **Parallel Headless `agy` Conversation Control**:
  - `POST /api/chat/new`, `POST /api/chat/new/upload`, `POST /api/chat/new/voice`
  - `GET /api/chat/{id}/messages?limit=14&prefetch=0` (64-bit FNV-1a `ETag` -> `304 Not Modified` + `gzip` compression + Lesson #15 embedded Markdown/artifact media extraction)
  - `POST /api/chat/{id}/send`, `POST /api/chat/{id}/send-queued` (`forceSend` immediate `SIGINT` interrupt + `--conversation` resume), `POST /api/chat/{id}/cancel-queued`
  - `POST /api/chat/{id}/answer` (interactive `ask_question` single/multi-select & write-in replies)
  - `POST /api/chat/{id}/stop` & `POST /api/chat/{id}/retry` (Lesson #21 `ERROR` hold recovery)
- **Triage, Workspace Inspection & Ultra Quota Telemetry**:
  - `POST /api/chat/{id}/read`, `POST /api/chats/read-all`, `/pin`, `/unpin`, `/color` (LWW `ts`), `/done` (LWW `ts`), `/archive`, `/unarchive`, `/delete`, `GET /api/chat-colors`, `GET /api/chat-done`
  - `GET /api/chat/{id}/artifacts`, `GET /api/chat/{id}/artifact?name=...`, `GET /api/chat/{id}/media?path=...`, `GET /api/chat/{id}/diff?projectId=...`
  - `GET /api/models`, `POST /api/model/select`, `GET /api/commands` (built-in `/goal`, `/plan`, `/compact`, `/boost` + workspace `SKILL.md` skills), `GET /api/account` (`agy usage --json` + `agy login --status`), `GET /api/analytics` & `/api/analytics/export`
- **Zero-QR Encrypted Cloud Rendezvous**:
  - Derives the exact `HKDF-SHA256` key and `HMAC-SHA256` `ntfy.sh` topic (`agy-rv-<28hex>`) from `BRIDGE_AUTH_TOKEN` and publishes `AES-256-GCM` `v1:<base64>` endpoint beacons so an already-paired iPhone cuts over from MacBook to Hetzner automatically without scanning a new QR code.

---

## 3. Quick Start (3 Commands to 24/7 Germany Cloud)

### Step 1 — Bootstrap & Sync from MacBook in One Command
Once you spin up a fresh **Ubuntu 24.04 LTS** Hetzner Cloud VPS (`CAX31` or `CPX31` in `fsn1` or `nbg1`) with your SSH key:

```bash
# Preview the WAL-safe SQLite backup & rsync plan first (zero remote changes):
./cloud-hetzner/sync_mac_to_hetzner.sh <HETZNER_IPV4> --bootstrap --dry-run

# Execute full Ubuntu bootstrap + firewall + Caddy TLS + Mac state/token migration:
./cloud-hetzner/sync_mac_to_hetzner.sh <HETZNER_IPV4> --bootstrap
```

*(Optional: pass `--domain agy.yourdomain.com` if you pointed an `A` record to `<HETZNER_IPV4>`; otherwise `bootstrap_hetzner_ubuntu.sh` automatically configures `<HETZNER_IPV4>.sslip.io` with a valid Let's Encrypt TLS certificate.)*

### Step 2 — Bind Your Google AI Ultra Subscription Once via SSH
`agy` CLI supports headless OAuth without a remote browser:

```bash
ssh root@<HETZNER_IPV4> "sudo -iu agy bash -lc '
  export XDG_RUNTIME_DIR=/run/user/\$(id -u)
  export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus
  printf \"\" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true
  agy login --no-browser
'"
```

1. Open the printed `https://accounts.google.com/...` URL in your local browser and sign in with your **Google AI Ultra** account.
2. Paste the authorization code back into the SSH prompt.
3. Verify with `agy login --status` and `agy usage`.

### Step 3 — Verify 24/7 Operation (Close Your MacBook!)
```bash
# Print the iOS 1-tap pairing deep link (only needed if not inheriting Mac's bridge_identity.json):
ssh agy@<HETZNER_IPV4> "python3 ~/Projects/antigravity-remote/cloud-hetzner/agy_linux_bridge.py --print-pairing-uri"

# Check all 24/7 systemd services:
ssh root@<HETZNER_IPV4> "systemctl status agy-linux-bridge lifelog-cloud-daemon day-copilot-cloud caddy"
```

---

## 4. Security & German BSI Hardening Built In

1. **Strict `ufw` Default-Deny Firewall**: `bootstrap_hetzner_ubuntu.sh` blocks all inbound ports except `22/tcp` (SSH), `80/tcp` (ACME HTTP-01), and `443/tcp+udp` (Caddy HTTPS/HTTP3). Internal daemons (`:17389`, `:17420`, `:17435`) and any future databases (`:5432`, `:6379`) bind strictly to `127.0.0.1` so German BSI open-port notices never occur.
2. **Dual-Layer Constant-Time Bearer Auth**: Caddy verifies `Authorization: Bearer <BRIDGE_AUTH_TOKEN>` at the TLS edge before proxying, and `agy_linux_bridge.py` re-verifies tokens via `secrets.compare_digest` (treating any request carrying `X-Forwarded-For` / `CF-Connecting-IP` as untrusted even over loopback).
3. **Zero Raw Secrets in Git**: All runtime tokens reside in `/etc/antigravity-cloud/cloud.env` (`0600`) and `/var/lib/antigravity-cloud/` (`0700`).

---

## 5. Running Automated Protocol & Crypto Tests

```bash
bash -n cloud-hetzner/bootstrap_hetzner_ubuntu.sh
bash -n cloud-hetzner/sync_mac_to_hetzner.sh
python3 -m unittest discover -v -s cloud-hetzner/tests
```
