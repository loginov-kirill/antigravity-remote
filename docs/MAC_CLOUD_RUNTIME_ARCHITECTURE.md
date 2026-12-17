# MacBook vs. 24/7 Cloud Runtime Partitioning & Seamless Agent Sync

This document specifies the deterministic runtime boundary, session isolation guarantees, rule/skill synchronization protocol, and cross-host task deduplication engine implemented in `cloud-sync/`.

---

## 1. Two-Contour Runtime Partitioning (`mac_local` vs. `cloud_24x7`)

Every MCP server, scheduled sidecar, LaunchAgent, cron job, and queued `Lifelog` agent task is deterministically routed into one of two execution contours using a **fail-closed default-deny policy** (any unknown or browser-touching workload defaults to `mac_local`).

| Dimension | Contour A: `mac_local` (MacBook Pro) | Contour B: `cloud_24x7` (Ubuntu 24.04 Server) |
| :--- | :--- | :--- |
| **Network & IP Profile** | Residential ISP IP + macOS Keychain | Datacenter ASN (Hetzner / Netcup / Contabo) behind Caddy TLS `:443` |
| **Browser `:9222` Policy** | **Exclusive owner** of authenticated social, messaging, marketplace, and ATS sessions (`X`, `LinkedIn`, `Instagram`, `Threads`, `Facebook`, `FB Marketplace`, `VK`, `Reddit`, `YouTube`, `TikTok`, `Zalo`, `WhatsApp`, `Cho Tot`, job portals) via background CDP tabs (`BrowserRecorderTray` Focus Guard) | **Hard-blocked** from social/messaging/marketplace browser execution (`CLOUD_ALLOW_SOCIAL_BROWSER_MCPS=0` locked on non-Darwin; SSH forwarding of `:9222` forbidden). Restricted strictly to `pending_review` (`approved = 0`) draft staging |
| **Apple Hardware & Build** | `xcodebuild`, physical USB/Wi-Fi iPhone & Apple Watch `-configuration Release` deploys, `iphone` USB WebDriverAgent MCP (`DEVELOPER_DIR`), `AntigravityHUD.app` notch strip, Electron CDP `SidebarPatcher` | Excluded (`iphone` MCP and macOS AppKit/IOKit LaunchAgents stripped during config migration) |
| **Audio & Local Silicon ML** | `lifelog` `mac_audio_tap.swift` (CoreAudio built-in mic preserving AirPods 48 kHz A2DP), `WalkAndTalkEngine` (`mlx-audio` Whisper + local `Ollama` + `Kokoro-82M`/`Piper`), `Orbit` voice wake | Cloud `lifelog` REST/Orchestrator daemon (`:17420`) + `day_copilot` commitments & pre-call brief engine |
| **24/7 API, RAG & Cron** | Paused when `cron_leader_fence.json` promotes `active_runner: "cloud"` (except strictly local hardware daemons) | Headless `agy` CLI Ultra bridge (`:17389`), OAuth/API MCPs (`google_workspace`, `zoho_mail`, `todoist`, `yougile`, `sentry`, `langfuse_livekit`, `growth_analytics`, `stores_monetization`, `travel_booking` API, `customs_declarant`), Cognee RAG (`03:30` nightly sync, `CHUNKS` recall), `personal-cfo` cron |

---

## 2. Telegram TDLib `406 AUTH_KEY_DUPLICATED` Isolation

### Why Raw `tdlib_data/` Must Never Cross Hosts
TDLib persists an MTProto authorization key and monotonic sequence state inside `tdlib_data/database/td.binlog` and `db.sqlite`. If `tdlib_data/` is copied via `rsync` between MacBook and a cloud server, the moment both hosts connect concurrently from different IP addresses using the same auth key, Telegram's servers immediately terminate **both** sessions with **`406 AUTH_KEY_DUPLICATED`**.

### Enforced Safeguards & Supported Topologies (`cloud-sync/tdlib_rpc_gateway.py`)
1. **Hard Forbidden-Sync Blocklist (`FORBIDDEN_SYNC_PATTERNS`)**:
   - `runtime_contour_policy.py` permanently rejects syncing `tdlib_data/`, `td.binlog`, `*.session`, macOS Chrome profiles (`google-flow-chrome`, `agent-chrome`, `browser-profile`), Chromium `Cookies*` / `Login Data*` / `IndexedDB` / `Local Storage`, dot-prefixed `.*_session_state*.json` / `.*_session_backup*.json`, `.wwebjs_auth`, `baileys_auth_info`, symlinks (`--no-links`), and `search-job/**/CREDENTIALS.local.md`.
   - Out-of-band rate-limit state in `tg_join_guard.json` (`automationBlocked`, `blockedUntilEpoch`, `joinTimestamps`) is merged purely as validated JSON without ever touching `tdlib_data/database/`.
2. **Topology A: `per_host_qr` (Default for 24/7 Untethered Cloud Operation)**:
   - MacBook uses `$PROJECTS_ROOT/telegram-tdlib-manager/tdlib_data`.
   - Cloud server uses `/var/lib/antigravity-cloud/tdlib_data_cloud` (`TDLIB_DB_DIR`), paired once via `qr_login.py` so Telegram registers two independent device sessions (`MacBook` and `Antigravity Cloud`).
   - `tdlib_rpc_gateway.py verify-isolation` compares locally computed SHA-256 digests of `td.binlog` without copying the file and fails closed if two hosts ever share an identical key fingerprint.
3. **Topology B: `single_rpc_gateway` (Single-Session Loopback HTTP -> `rpc.sock` Tunnel)**:
   - When only a single Telegram device session is desired, `tdlib_rpc_gateway.py serve` binds strictly to `127.0.0.1:17431` on the session-owning host and proxies validated JSON-RPC calls to local `rpc.sock`.
   - Forwarded over SSH (`ssh -L 127.0.0.1:17431:127.0.0.1:17431`) or WireGuard, protected by constant-time `secrets.compare_digest` Bearer auth, strict method allowlisting (drafts, reads, Saved Messages, and rate-guarded `join_chat_safe`; unapproved outbound `send_message` / `delete_messages` blocked by default), and immediate fail-closed circuit breaking (`0` retries) on `FLOOD_WAIT_*`, `PEER_FLOOD`, or `406 AUTH_KEY_DUPLICATED`.

---

## 3. Config, Rules (`GEMINI.md`, `skills`), Guard & Task State Sync Protocol

`cloud-sync/mac_cloud_sync.py` (wrapped by `cloud-sync/sync_agents.sh`) performs deterministic, idempotent synchronization across four planes:

1. **Rules, Skills & Hooks Plane (`~/.gemini/config` + Workspace `GEMINI.md` / `LESSONS_LEARNED.md`)**:
   - Computes canonical content-addressed `SHA-256` manifests after normalizing `$MAC_HOME <-> $CLOUD_HOME` and macOS Homebrew binary paths (`/opt/homebrew/bin/*` -> Linux paths).
   - **Hard `< 20,000`-Byte Rule Cap**: Rejects any `GEMINI.md` or `AGENTS.md` whose UTF-8 size reaches `20,000` bytes either before or after path rewriting, preventing Antigravity's silent `24,000`-byte truncation.
   - Ensures `~/.gemini/config/hooks.json` keeps `platform-ban-guard` (`platform_ban_guard_hook.mjs`) active on `PreToolUse` on **both** contours while disabling macOS-only `:9222` `global-browser-recorder` on `cloud_24x7`.
   - Rewrites `sidecars/*/sidecar.json` and `config.json` on `cloud_24x7` so every `mac_local` sidecar is forced to `enabled: false` (while preserving each sidecar's dedicated `projectId`) and shifts round cron schedules (`:00`, `:15`, `:30`, `:45`, `*/N`) onto collision-free organic minutes (`>= 11m` social spacing; `>= 23m` `threads <-> instagram` spacing).
2. **8-File Fail-Closed Circuit-Breaker Guard Plane (`platform-ban-guard` Laws #4, #9, #10)**:
   - Synchronizes all 8 guard files (`twitter`, `linkedin`, `threads`, `instagram`, `facebook`, `fb_marketplace`, `gear_global`, and `vk`) plus `tg_join_guard.json` via fail-closed boolean OR:
     `blocked = mac_blocked OR cloud_blocked OR mac_corrupt OR cloud_corrupt`.
   - Preserves full in-place JSON schemas (`dailyHardLimits`, `targetCreators`), forces `allowedOperationsWhileBlocked = []` when blocked, propagates shared-account blast radius (`threads <-> instagram`, `facebook <-> fb_marketplace <-> gear_global`), and blocks any `True -> False` unlock unless `--kirill-confirmed-unlock --unlock-platform <name|all> --unlock-reason <text>` is explicitly supplied.
3. **Bidirectional Task State & Semantic Deduplication Plane (`lifelog.sqlite` + Execution Leases)**:
   - Captures online read-only WAL snapshots (`?mode=ro`, `busy_timeout = 2500ms`, SQLite `.backup`) before merging `agent_tasks` and `advisor_messages`.
   - Reconciles same-UUID rows via Last-Writer-Wins (`updated_at`) with terminal-status monotonicity so stale `pending_approval` rows never overwrite `running` or `completed` work unless explicitly reopened.
   - Collapses cross-host semantic duplicates (e.g., a spoken idea extracted locally on Mac and concurrently via synced transcript on Cloud) matching `dedupe_fingerprint` or `(target_project, source_day_key, canonical_title)` similarity `>= 0.88`, suppressing duplicate Lifelog notifications (`push_required = 0`).
   - Enforces single-owner execution claim leases (`TaskExecutionLeaseStore` + `cron_leader_fence.json` monotonic `epoch` & `fencingToken`) so `mac_local` tasks are never claimed by `cloud_24x7` and no task or cron job ever runs twice.
4. **Alert Routing (`Lifelog` Push-Only)**:
   - Emits notifications exclusively on actionable freezes or cutover/sync faults to `Lifelog` (`http://127.0.0.1:17420/api/v1/notify`, plain text `<= 380` chars, zero HTML, zero long dashes, zero Telegram bot pings).

---

## 4. CLI Usage

```bash
# 1. Audit 2-contour routing, GEMINI.md <20KB caps, TDLib 406 isolation, and 8 guard files locally:
./cloud-sync/sync_agents.sh audit

# 2. Preview full bidirectional sync plan against a cloud host (zero remote writes):
./cloud-sync/sync_agents.sh sync --cloud-host agy@<SERVER_HOST> --dry-run

# 3. Execute bidirectional rule/skill/guard/task-dedup sync + code rsync (excluding tdlib_data & cookies):
./cloud-sync/sync_agents.sh sync --cloud-host agy@<SERVER_HOST>

# 4. Run automated verification suite:
make test-cloud-sync
```
