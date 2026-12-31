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

## 4. Nothing That Describes the Owner's Private Life Goes in This Repository
- This repository is public. The rules above cover tokens, IDs and home paths, and those have held. Prose is the gap: a description can expose as much as a secret.
- Never commit anything that names or describes where the owner lives or is moving to, his finances, taxes, health, fitness, contact network, job search, prices, vendor accounts, personal projects, scheduled personal jobs, or any other person by name. The private board registry lives in `cloud-hetzner/hq-hub/`, which is untracked on purpose; keep it there and sync it to the server from the local copy.
- Never commit a device UDID, a Tailscale address, a tailnet or machine name, or a hostname that points at a personal machine. Use an environment placeholder and an untracked local file, the way `scripts/agy-phone-install.sh` reads `~/.config/agy/phone.env`.

## 5. Phone & Watch Builds Ship Through TestFlight
- After a finished and pushed change under `antigravity-watch/`, run `make phone-testflight` once, at the end of the task. The owner's phone installs it by itself through TestFlight Automatic Updates.
- Do not finish with a direct install (`phone-ship`, `phone-watch`, `phone-ota`): it can remove the Watch app and its widget. Use those only for debugging on the phone, and follow up with a TestFlight upload.
- Confirm the build finished processing in App Store Connect before reporting it as delivered. An accepted upload can still be rejected.
