# Project Rules — Antigravity Remote (`antigravity-hud` & `antigravity-watch`)

## 1. Strict English-Only UI & Codebase Policy
All user-facing text, comments, docstrings, and documentation across every target in this repository (`antigravity-hud`, `AntigravityRemote`, `AntigravityWatch`, `AntigravityWidgets`, `AntigravityShare`, embedded mobile web dashboard, and shortcut scripts) MUST be written strictly in **English**.

## 2. Zero Hardcoded Secrets, Team IDs, or Personal Identifiers
- Never commit bearer tokens, GitHub Gist IDs, `ntfy.sh` private topics, Apple `DEVELOPMENT_TEAM` IDs, LAN IP addresses, or personal machine paths.
- Keep `SharedBridgeStore.defaultBootstrapAuthToken`, `SharedBridgeStore.defaultRendezvousGistId`, `SharedBridgeStore.fallbackTeamPrefix`, and `RemoteTunnelManager.defaultRendezvousGistId` set to `""` in Git; configure pairing dynamically via QR code, Bonjour, or local gitignored overrides.

## 3. Non-Intrusive Antigravity Telemetry & 120Hz UI Performance
- Open `~/.gemini/antigravity/conversation_summaries.db` strictly in `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` mode with `kqueue` WAL observation (`<0.1%` idle CPU).
- Keep `LazyVStack` as the direct root child of `ScrollView` on iOS with section- and phase-namespaced `Equatable` row IDs.
- Always consult `LESSONS_LEARNED.md` at the start of every session and append concrete root-cause learnings whenever fixing bugs or subtle platform edge cases.

## 4. Keep `hq.solotounicorn.com` Integrations Registry Up to Date
- Whenever a new active third-party service or SaaS integration is connected to Kirill's founder stack, add its dashboard entry (name, URL, category, description, and connected projects — zero secrets or PII) to `cloud-hetzner/hq-hub/index.html` (`INTEGRATIONS`) and sync it live to `agy-cloud:/srv/hq-boards/hq/index.html`.
