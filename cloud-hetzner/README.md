# Provider-Agnostic 24/7 Ubuntu 24.04 Cloud Stack (`cloud-hetzner/`)

Run **Google Antigravity** (`agy` CLI on your existing **Google AI Ultra** subscription), **Full Headed Agent Chrome `:9222`** (`Xvfb 1920x1080x24` + WebGL2 + Fail-Closed Residential Proxy Firewall + SSH-tunneled VNC), **all non-macOS MCP servers & scheduled sidecars** (`google_flow`, `telegram` TDLib RPC, `cognee` RAG, `lifelog`, `day_copilot`, `social-media`, `zalo`, `whatsapp`, `travel_booking`), and **`AntigravityRemote` (iOS & Apple Watch)** continuously 24/7 on **any Ubuntu 24.04 `x86_64` VPS/VDS** (**Netcup RS 4000/8000**, **Contabo**, or **Hetzner Cloud**) with your MacBook completely turned off.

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
 └───────────┬───────────────┬───────┘   └────────────────────┬─────────────────────┘
             │               ▲                                │
             ▼               └────────── `127.0.0.1` ─────────┴─────────────────────┐
 ┌───────────────────────────────────┐   ┌──────────────────────────────────────────┐
 │   Official `agy` CLI (`v1.5+`)    │   │   day_copilot + tdlib-rpc + cognee-sync  │
 │  `agy login --no-browser` (Ultra) │   │   + agy_sidecar_scheduler.py (10-Law)    │
 └───────────┬───────────────────────┘   └──────────────────────────────────────────┘
             │  CDP `http://127.0.0.1:9222` (`google_flow`, `social-media`, `zalo`, `whatsapp`)
             ▼
 ┌──────────────────────────────────────────────────────────────────────────────────┐
 │  agent-chrome-xvfb.service (`Xvfb :99` 1920x1080x24 + `openbox` + `x11vnc :5901`)│
 │  - Genuine Headed `google-chrome-stable` (NEVER `--headless`, zero stealth hacks)│
 │  - Always routed via `chrome_proxy_forwarder.py` (`127.0.0.1:19223`):            │
 │      * Fail-closes (`403`/`503`) 32+ social/messaging/marketplace domains unless │
 │        `CHROME_PROXY_SERVER` exits via a verified non-datacenter residential IP  │
 └──────────────────────────────────────────────────────────────────────────────────┘
```

### Provider-Agnostic Ubuntu 24.04 `x86_64` Server Recommendations
> **Why `x86_64` (`amd64`)?** Google publishes official **`google-chrome-stable`** (with full H.264/AAC/WebCodecs/WebGL2 support required by `flow.google.com` Veo video generation & Reels canvas) exclusively for `linux/amd64`. Choose an `x86_64` Ubuntu 24.04 LTS plan on any of these providers:

| Provider & Plan | Architecture | Dedicated / Shared vCPU & RAM | NVMe Storage | Approx. Monthly Cost | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Netcup `RS 4000 G11` / `RS 8000 G11`** | `x86_64` AMD EPYC | `8–12 Dedicated Cores` / `32–64 GB ECC RAM` | `1–2 TB NVMe` | `~€19–€36/mo` | Maximum RAM & dedicated CPU headroom for headed Chrome + 15+ parallel `agy` agents + Cognee RAG |
| **Hetzner Cloud `CPX31` / `CCX23`** | `x86_64` AMD EPYC | `4 vCPU` / `8–16 GB RAM` | `160 GB NVMe` | `~€15–€25/mo` | Instant hourly cloud snapshots in Falkenstein (`fsn1`) / Nuremberg (`nbg1`) |
| **Contabo `Cloud VPS 20 / 30`** | `x86_64` AMD EPYC | `6–8 vCPU` / `12–24 GB RAM` | `200–400 GB NVMe` | `~€10–€18/mo` | Budget high-RAM alternative; runs identical `bootstrap_hetzner_ubuntu.sh` |

---

## 2. Full Headed Agent Chrome `:9222` & `platform-ban-guard` Protections

1. **Genuine Headed Google Chrome Stable on `Xvfb :99` (`1920x1080x24` + `openbox`)**:
   - Never passes `--headless` (which breaks Google Flow WebGL canvas and triggers bot locks) and never passes `--disable-blink-features=AutomationControlled` or fingerprint/UA spoofing flags (`Law #7`).
   - Uses `~/.config/google-flow-chrome` (symlinked at `~/.config/agent-chrome`) with native unlocked Linux Secret Service (`--password-store=gnome-libsecret`, obeying Global Rule 8).
2. **Always-On Fail-Closed Proxy Firewall (`chrome_proxy_forwarder.py` on `127.0.0.1:19223`, `Law #9`)**:
   - Chrome launches unconditionally with `--proxy-server=http://127.0.0.1:19223`, `--disable-quic`, `--force-webrtc-ip-handling-policy=disable_non_proxied_udp`, `--enforce-webrtc-ip-permission-check`, and `--host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1, EXCLUDE localhost"`.
   - When `CHROME_PROXY_SERVER` (`http://user:pass@isp-ip:port` or `socks5://user:pass@isp-ip:port`) is empty or fails non-datacenter exit-IP verification (`upstream_exit_ip != SERVER_PUBLIC_IP`), `chrome_proxy_forwarder.py` **fail-closes (`403`/`503`, `0` retries)** all 32+ social, messaging, and marketplace domains (`x.com`, `instagram.com`, `threads.com`, `facebook.com`, `linkedin.com`, `reddit.com`, `tiktok.com`, `youtube.com`, `zalo.me`, `whatsapp.com`, `chotot.com`) so datacenter ASNs never touch your accounts.
   - Sets `FLOW_CHROME_EXECUTABLE` to `chrome_failclosed_launcher.sh` so no MCP can ever spawn an unproxied standalone Chrome process.
3. **Zero Cross-OS Cookie Replay (`Laws #7 & #9`) + 1-Time Human Login over SSH VNC (`127.0.0.1:5901`)**:
   - `sync_mac_to_hetzner.sh` explicitly excludes macOS Chrome profiles and `.*_session_state.json` cookie dumps so macOS cookies are never replayed inside Linux X11 Chrome.
   - Instead, tunnel `x11vnc` (`-localhost`) over SSH once to log into Google Flow / platforms naturally through your residential ISP proxy:
     ```bash
     ssh -L 5901:127.0.0.1:5901 agy@<SERVER_IPV4>
     # Read generated VNC password: ssh agy@<SERVER_IPV4> "cat ~/.vnc/passwd.txt"
     # Connect macOS Screen Sharing / VNC Viewer to: vnc://127.0.0.1:5901
     ```

---

## 3. Non-macOS MCPs & Scheduled Sidecars Migration (`mcp_sidecar_migrator.py` & `agy_sidecar_scheduler.py`)

`sync_mac_to_hetzner.sh` automatically migrates and rebuilds native Linux environments for:
- **Rewritten `~/.gemini/config/mcp_config.json` & `~/.gemini/antigravity-cli/mcp_config.json`**: Rewrites macOS `$HOME` -> `/home/agy` and macOS `node`/`uvx` paths -> Linux paths, filters out macOS-only USB `iphone` WDA MCP, and injects Linux env paths for `google_flow` (`:9222`), `telegram` (`tdlib-rpc-daemon.service`), `cognee` (`cognee-nightly-sync.timer` at `03:30`), `lifelog`, `day_copilot`, `social-media`, `zalo`, `whatsapp`, `travel_booking`, `stores_monetization`, `eng-live-mcp`, and `customs_declarant`.
- **Global `platform-ban-guard` Hook (`~/.gemini/config/hooks.json`, `Law #10`)**: Registers `platform_ban_guard_hook.mjs` globally on `PreToolUse` without modifying tracked git files in `Projects/social-media`.
- **24/7 Sidecar Cron Dispatcher (`agy-sidecar-scheduler.service`) & Unified Cutover (`unified_cron_cutover.py`)**:
  - Defaults `ENABLE_SOCIAL_SIDECARS=0` AND `AGY_REQUIRE_LEADER_FENCE=1` (atomic `cron_leader_fence.json` single-leader lease fence so Cloud crons never overlap MacBook schedules during server provisioning).
  - Enforces a **2-Layer Fail-Closed Datacenter-IP & ASN Firewall** (`chrome_proxy_forwarder.py` + `DatacenterIpFirewall`): verifies non-datacenter exit IP + ASN + ISP/Org over TLS/HTTPS (blocking Contabo, Hetzner, Netcup, AWS, DO, Cloudflare WARP, M247/Datacamp commercial VPNs, same-ASN proxies, and missing ASN metadata) across 40+ social/messaging/marketplace domains including `VK` (`vk.com`/`vk.ru`), `X`, `Instagram`, `Threads`, `Facebook`, `LinkedIn`, `Reddit`, `TikTok`, `YouTube`, `Zalo`, `WhatsApp`, and `Cho Tot`.
  - Checks `/__proxy_health__`, all 7 circuit-breaker guard files (treating missing required or corrupt JSON as `automationBlocked: true` and linking `threads <-> instagram` + all FB/Marketplace guards), and enforces a cross-process `fcntl.flock` single-flight social mutex (`social_single_flight.lock` + `social_cooldown_state.json`) with `19m 13s .. 28m 47s` organic non-round jitter and `0` retries.
  - CLI workflow (`unified_cron_cutover.py`):
    * `python3 cloud-hetzner/unified_cron_cutover.py inventory`
    * `python3 cloud-hetzner/unified_cron_cutover.py verify-no-overlap`
    * `python3 cloud-hetzner/unified_cron_cutover.py stage-cloud-crontab --dry-run`
    * `python3 cloud-hetzner/unified_cron_cutover.py cutover-to-cloud --pause-desktop --cloud-host agy@<SERVER_IPV4> --apply`
    * `python3 cloud-hetzner/unified_cron_cutover.py rollback-to-mac --apply`

---

## 4. Quick Start (Netcup / Contabo / Hetzner Ubuntu 24.04)

```bash
# 1. Preview full migration plan (WAL-safe SQLite backups, MCP/hook rewrites, redacted tokens):
./cloud-hetzner/sync_mac_to_hetzner.sh <SERVER_IPV4> --bootstrap --dry-run

# 2. Provision Ubuntu 24.04 + Headed Xvfb Chrome :9222 + Caddy TLS + sync all repos & DBs:
./cloud-hetzner/sync_mac_to_hetzner.sh <SERVER_IPV4> --bootstrap \
  --chrome-proxy "socks5://USER:PASS@RESIDENTIAL_ISP_IP:PORT"

# 3. Bind your Google AI Ultra subscription once over SSH:
ssh root@<SERVER_IPV4> "sudo -iu agy bash -lc '
  export XDG_RUNTIME_DIR=/run/user/\$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$(id -u)/bus
  printf \"\" | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1 || true
  agy login --no-browser
'"
```

---

## 5. Automated Verification Suite

```bash
bash -n cloud-hetzner/bootstrap_hetzner_ubuntu.sh
bash -n cloud-hetzner/sync_mac_to_hetzner.sh
bash -n cloud-hetzner/agent_chrome_xvfb.sh
bash -n cloud-hetzner/chrome_failclosed_launcher.sh
python3 -m unittest discover -v -s cloud-hetzner/tests
pytest -v cloud-hetzner/tests
```

## 6. Cognee Memory Replica (Mac Builds, Cloud Receives)

The Cognee index is rebuilt on the Mac only. The Mac holds the source material (vault, project docs, transcripts), the cloud node does not, and a cloud-side rebuild prunes the index down to the few sources it can see. The cloud node therefore runs no Cognee sync at all. It receives a signed copy of the finished index (`cognee_snapshot.py`).

| Step | Where | What happens |
| :--- | :--- | :--- |
| `push` | Mac LaunchAgent `com.solotounicorn.cognee-cloud-snapshot` (05:17 and 13:43 local) | Waits for a running rebuild, clones `data/` and `prepared_docs/` (APFS clone, SQLite online backup, graph checkpoint), packs them, signs a manifest with the shared key and sends both files over Taildrop. Skips the upload when nothing changed or the last push is under 12 hours old, so the midday slot only acts as a catch-up. |
| `receive` | Cloud, root, `agy-cognee-snapshot-receive.timer` (every ~10 min) | Drains the Taildrop inbox into a root-owned folder, checks the HMAC, the checksum and that the snapshot is newer than the applied one. Anything else is deleted and the unit exits non-zero. |
| `apply` | Cloud, user `agy` | Unpacks only plain files under `data/` and `prepared_docs/`, refuses a graph journal written on another host, swaps the rest in, then asks one recall question per dataset and counts the graph nodes. If a dataset that answered before is silent now, the previous index is put back. One previous generation is kept as `data.prev-<id>`. |

Why Taildrop: Tailscale SSH runs in check mode on this tailnet, so an unattended `rsync` over SSH hangs until someone approves the session in a browser. Taildrop needs no approval. Any device on the tailnet can drop files though, which is why the cloud node applies nothing without a valid signature.

One-time setup:

```bash
# Mac: create the signing key (never printed), copy this script to a stable path, schedule the push
python3 cloud-hetzner/cognee_snapshot.py install-launchagent

# Copy the key to the cloud node once. The receive unit stays idle until this file exists.
ssh <cloud-host> 'umask 077; cat > /etc/antigravity-cloud/cognee_snapshot.key' < ~/.config/antigravity-cloud/cognee_snapshot.key
```

Alerts: the receiver posts to the local Lifelog notify endpoint when a snapshot is rejected and when nothing was applied for 72 hours, which is how a push job that died quietly on the Mac gets noticed. The endpoint needs the daemon's bearer token even on loopback, so the receiver reads it from the Lifelog `auth_token.txt`.

Consumers: `day-copilot` entity dossiers read the replica through `/opt/agy-cloud-ops/cognee-replica-view`, a root-owned view that links `prepared_docs`, the LanceDB vector store and the index interpreter (no `.env`, no graph, no relational database). The dossier's semantic pass keeps one warm worker on that interpreter: about 1 GB while warm, gone after 5 idle minutes, first query after a quiet period takes about 7 s. The daemon unit and the agents' `day_copilot` MCP entry get it as `DAY_COPILOT_COGNEE_REPLICA_DIR`, and the unit mounts the index read-only (`ReadOnlyPaths`). Never set `COGNEE_MEMORY_DIR` on this node: that is the writable knob, and it would start the ledger's Cognee worker and the daily hygiene against the replica.

Self-healing: every receiver run checks that the retired `cognee-nightly-sync.timer` is still off. A deploy from a checkout that predates this design reinstalls it, so the receiver disables it again and sends an alert.

launchd note: without a terminal the macOS Tailscale app binary assumes a GUI launch and exits 0 without sending anything. The script sets `TAILSCALE_BE_CLI=1` and checks `tailscale file cp --targets` before every send. Verify changes with `launchctl kickstart gui/$(id -u)/com.solotounicorn.cognee-cloud-snapshot`, not only from a shell.

Graph journal note: any Cognee process that opens the graph on the Mac leaves `cognee_graph_kuzu.wal` behind, and that journal holds `LOAD EXTENSION '<path into the Mac virtualenv>'`. Replayed on the cloud node the path does not exist, the graph fails to open and every dataset goes silent. `push` therefore checkpoints the staged copy of the graph with the index's own interpreter before packing (the live index is never opened) and refuses to ship when that fails. The receiver also turns down a snapshot whose journal names an extension that is missing on its host, before anything is swapped.

Slow link note: only one `push` runs at a time (lock file next to the push state). A send can outlast the gap between two slots when the tunnel drops large packets, and a second push would wipe the archive that is still going out. A crawling transfer with fast internet on both ends is usually the tunnel: compare `ping <peer>` with `ping -s 1200 <peer>` before suspecting the script.

Checks: `python3 cloud-hetzner/cognee_snapshot.py push --force` sends a snapshot right now. On the cloud node, `journalctl -u agy-cognee-snapshot-receive` shows each verdict and `/var/lib/agy-cognee-snapshots/state.json` holds the last applied snapshot id.
