# Security Architecture & Threat Model

**Antigravity Remote** is engineered around a strict **Zero-Hardcoded-Secrets, Local-First Security Model** so you can monitor and steer autonomous coding agents on your Mac from anywhere without routing source code through third-party SaaS servers.

---

## 1. Cryptographic Pairing & Bearer Authentication

- **192-Bit Ephemeral / Persistent Bearer Token**:
  - On first launch, `AntigravityHUD` generates a 24-byte (`48` hex characters, 192 bits of entropy) token via Apple's CSPRNG (`SecRandomCopyBytes(kSecRandomDefault, ...)`).
  - Every non-loopback HTTP, SSE, and media request to `WatchBridgeServer` (`:17389`) requires `Authorization: Bearer <token>` (verified cleanly before serving status, transcripts, diffs, or command dispatch).
  - Tokens can be rotated in 1 click inside `AntigravityHUD -> Settings -> Remote Access`.
- **iOS Keychain Storage**:
  - Paired credentials on iPhone (`AntigravityRemote`, `AntigravityWidgets`, and `AntigravityShare`) are stored in the shared iOS Keychain (`kSecAttrAccessibleAfterFirstUnlock`) using dynamic `AppIdentifierPrefix` group discovery.

---

## 2. Encrypted Zero-QR Cloud Rendezvous (`AES-256-GCM` + `HKDF-SHA256`)

Cloudflare Quick Tunnels (`cloudflared tunnel --url http://127.0.0.1:17389`) rotate their random `https://<slug>.trycloudflare.com` hostname whenever the Mac wakes from sleep or changes networks.

To reconnect paired iOS devices automatically over cellular/5G **without** exposing your live tunnel URL or LAN IP in plaintext:

1. **Key Derivation (`CryptoKit`)**:
   - Both Mac and iPhone derive a 256-bit symmetric key from the shared pairing `authToken` via `HKDF<SHA256>.deriveKey` (with a domain-separated salt and context info) and a deterministic `HMAC-SHA256` rendezvous channel identifier.
2. **Authenticated Encryption (`AES.GCM.seal`)**:
   - The endpoint beacon (`{ v, url, lan, host, ts }`) is encrypted with a fresh 96-bit random nonce via `AES.GCM.seal` before publishing to the rendezvous channel (`ntfy.sh` stream and/or optional private GitHub Gist).
   - Observers without your 192-bit `authToken` see only opaque authenticated ciphertext and cannot discover or probe your tunnel URL.

---

## 3. Non-Intrusive, Read-Only SQLite & Filesystem Boundaries

- **Read-Only SQLite WAL Monitoring**:
  - `AntigravityMonitor` and `AnalyticsEngine` open `~/.gemini/antigravity/conversation_summaries.db` strictly with `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX`, never writing to or locking Google Antigravity's own database.
- **Scoped Media & Artifact Resolution**:
  - `/api/chat/{id}/media` validates canonical resolved paths (`resolvingSymlinksInPath`) against the conversation's `brain/<id>` artifact directory and active project workspace, blocking arbitrary path traversal (`../`).

---

## Reporting a Vulnerability

If you discover a security issue, please open a GitHub Security Advisory on this repository or contact `k.loginov.dev@gmail.com` with reproduction details before public disclosure.
