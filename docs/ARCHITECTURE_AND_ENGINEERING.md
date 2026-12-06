# Architecture & Systems Engineering Deep Dive

**Antigravity Remote** was built from daily heavy usage orchestrating 10+ parallel autonomous coding agents in **Google Antigravity**. While web-based QR dashboards work for occasional glances, steering multi-agent workflows away from your desk demands sub-second native responsiveness, zero-QR cellular reconnects, Lock Screen Live Activities, Apple Watch haptics, and zero desktop CPU overhead.

Below is an overview of the core architecture and key systems-engineering challenges solved across macOS, iOS, and watchOS.

---

## 1. System Topology

```mermaid
flowchart LR
    subgraph Mac["macOS Host (AntigravityHUD.app)"]
        AGY["Google Antigravity\n(SQLite WAL + transcript.jsonl + CDP / RPC)"]
        MON["AntigravityMonitor\n(kqueue WAL + Recursive Subagent Engine)"]
        HUD["Notch / 4-Edge 3-Status Strip\n& Non-Activating NSPanel Drawer"]
        SRV["WatchBridgeServer (:17389)\nREST + SSE + Bonjour"]
        TUN["RemoteTunnelManager\n(Self-Healing cloudflared + Sleep Guard)"]
        AGY --> MON
        MON <--> HUD
        MON <--> SRV
        SRV <--> TUN
    end

    subgraph Cloud["Zero-Knowledge Rendezvous"]
        BEACON["AES-256-GCM Encrypted Beacon\n(HKDF-SHA256 via ntfy.sh / Gist)"]
    end

    subgraph Apple["Native Apple Clients (SwiftUI)"]
        IOS["AntigravityRemote (iOS)\nLive Stream · Slash Chips · Diffs · Analytics"]
        WID["WidgetKit + ActivityKit\nLock Screen Live Activity & Dynamic Island"]
        WATCH["AntigravityWatch (watchOS)\nWrist Alerts · Voice Dictation · Quick Reply"]
        SHARE["AntigravityShare\niOS System Share Sheet"]
    end

    TUN -->|"Encrypted Endpoint"| BEACON
    SRV <-->|"Wi-Fi / Bonjour (<5ms)"| IOS
    SRV <-->|"Wi-Fi / WatchConnectivity"| WATCH
    TUN <-->|"HTTPS Quick Tunnel (5G)"| IOS
    BEACON -.->|"Auto-Resolve Rotated URL"| IOS
    IOS <--> WID
    IOS <--> SHARE
```

---

## 2. Key Engineering Challenges & Solutions

### 2.1 Zero-Locking Real-Time SQLite WAL Telemetry (`<0.1%` Idle CPU)
- **Challenge**: Polling `~/.gemini/antigravity/conversation_summaries.db` aggressively wastes battery and risks `SQLITE_BUSY` contention during `language_server` WAL checkpoints, while naive 500ms `SQLITE_OPEN_READONLY` reads can transiently return partial state during heavy multi-agent turns.
- **Solution**:
  - `AntigravityMonitor` attaches `DispatchSource.makeFileSystemObjectSource` (`kqueue` `EVFILT_VNODE`) directly to the `.db-wal` file descriptor, waking only on actual disk writes.
  - Database reads use `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` with a 2,000ms `busy_timeout`, exponential backoff retries, and strict `rc == SQLITE_DONE` validation.
  - Historical token and turn metrics are persisted incrementally in `~/Library/Application Support/AntigravityHUD/analytics.db` so transient live-DB contention never zeroes out 7D/14D/30D Swift Charts.

### 2.2 Accurate Subagent, Async Task & Wakeup-Timer State Resolution
- **Challenge**: When an Antigravity planner turn spawns child subagents (`invoke_subagent`), background commands (`run_command` exceeding `WaitMsBeforeAsync`), or scheduled wakeup timers (`schedule`), the parent row's `status` flips to `CASCADE_RUN_STATUS_IDLE` while `not_fully_idle` remains `1`. Naive monitors prematurely fire `"Done ✓"` notifications 850ms into a multi-minute subagent run.
- **Solution**:
  - `AntigravityMonitor` resolves subagent trees recursively to `nesting_depth == 0` and cross-references `GENERIC` `RUNNING` steps against `SYSTEM_MESSAGE` task completions and `IsDaemon` flags in `transcript.jsonl`.
  - Active non-daemon commands and subagents stay surfaced as `.running` with live tool summaries (`+N` subagent badge), while indefinite daemons (`IsDaemon == true`) map cleanly to `.backgroundTask`.

### 2.3 Terminal Agent Error Detection & 3-Tier Mobile `Retry`
- **Challenge**: When upstream network/API retries exhaust (`ExecutorTerminationReason.ERROR`), `status` transitions `RUNNING -> IDLE` (`not_fully_idle = 0`) with a trailing `"type": "ERROR_MESSAGE"` step in `transcript.jsonl`. Treating every `RUNNING -> IDLE` transition as `.completed` falsely notifies the user `"Response ready"` while the agent actually halted.
- **Solution**:
  - On idle transitions, `readChatStreamState` inspects the final non-`CHECKPOINT` entry in `transcript.jsonl`, routing error-terminated chats into `errorHold` (`⚠️ Error`) instead of `.completed`.
  - Tapping **Retry** on iPhone, Apple Watch, or macOS HUD executes a 3-tier recovery (`POST /api/chat/{id}/retry`): (1) Desktop `"Retry"` button activation, (2) direct `LanguageServerService/SendUserCascadeMessage` RPC with empty `items: []` (`allowEmpty: true`) so execution resumes cleanly without duplicating the user prompt, and (3) continuation fallback.

### 2.4 Zero-QR Cellular Reconnect Across Ephemeral Tunnel Rotations
- **Challenge**: Cloudflare Quick Tunnels (`cloudflared tunnel --url http://127.0.0.1:17389`) require zero account setup, but assign a new random `*.trycloudflare.com` hostname whenever the Mac wakes from sleep or switches Wi-Fi networks — stranding mobile clients away from home without a fresh QR scan.
- **Solution**:
  - `AntigravityMonitor` holds `kIOPMAssertionTypePreventUserIdleSystemSleep` whenever remote access is enabled (allowing the MacBook display to turn off while keeping CPU, network, and `cloudflared` online).
  - Whenever `RemoteTunnelManager` registers a new tunnel URL, it derives a 256-bit key via `HKDF-SHA256` from the 192-bit pairing `authToken`, encrypts `{ v, url, lan, host, ts }` with `AES-256-GCM`, and publishes the ciphertext to a deterministic `HMAC-SHA256` `ntfy.sh` topic (plus optional private GitHub Gist).
  - On iOS (`AntigravityRemote`, Home/Lock Widgets, and Share Extension), `SharedRendezvousResolver` automatically resolves and decrypts the rotated HTTPS endpoint in `<500ms` whenever cached candidates fail.

### 2.5 Native Lexical Slash-Command Chips & Immediate Delivery (`Send Now`)
- **Challenge**: Typing `/goal`, `/plan`, or `/compact` on mobile keyboards often drops trailing spaces before non-ASCII characters or fails to bind Antigravity Desktop's Lexical `contextScopeItemMention` (`data-lexical-decorator="true"`) node. Sending follow-ups into a timer-paused or running agent also defaults to `WHEN_IDLE` queueing unless explicitly flushed.
- **Solution**:
  - `AntigravityRemote` elevates selected slash commands into a dedicated `SelectedSlashCommandChipView` above the text field and binds the true Lexical decorator chip on dispatch.
  - Tapping **Send Now** reads `queuedMessageDeliveryStrategy` to apply `NEXT_INVOCATION` delivery accurately and flushes pending messages so timer-paused agents wake immediately.

### 2.6 Pixel-Locked MacBook Notch Strip & 120Hz ProMotion SwiftUI Lists
- **macOS Notch / Menu-Bar Strip**: Overrides `FloatingHUDPanel.constrainFrameRect(_:to:)` at `statusBar + 1` window level (`26`) so AppKit never clamps the strip below the 38pt menu bar, anchoring optical baselines to `frame.maxY - 19pt` with strobe-free `NSTrackingArea` hover expansion.
- **iOS 120Hz Scroll Virtualization**: Keeps `LazyVStack` as the direct root child of `ScrollView` with phase- and color-namespaced `Equatable` `SectionedChatRowItem` identifiers, overlap-safe cursor pagination (`/api/recent-chats`), and Keychain-first cold-boot snapshots stored in `Library/Application Support` so Frame 0 renders instantly without flashing `"Connecting..."`.
