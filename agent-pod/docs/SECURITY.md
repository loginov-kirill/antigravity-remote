# Security model

Agentwhistle can run shell commands and edit files on your machine through Claude Code. Anyone who can talk to
the daemon with a valid token can do the same. This page explains what protects it.

## What listens where

- The daemon binds `127.0.0.1` only. It never binds all interfaces.
- With "Reachable over Tailscale" on, a small forwarder also listens on this machine's Tailscale
  address (an address in `100.64.0.0/10` on the Tailscale interface) and pipes connections to
  loopback. With "Reachable on the local network" on, the same happens for the LAN address. Both are
  off by default and can be turned off again at any time without a restart.
- With `tailscale serve` set up by hand, tailscaled terminates TLS for this machine's MagicDNS name
  and proxies to loopback itself. That front end carries a Let's Encrypt certificate, stays inside
  the tailnet, and is what gives a phone a secure page: no service worker, installable app or push
  notification exists on a plain http address. `tailscale serve reset` takes it down again.
- There is no cloud relay and no account. Phone traffic stays inside your tailnet.

## The pairing token

- 32 random bytes from the system CSPRNG, stored in `~/.agent-pod/token.json` with mode `0600`.
- Required on every API call and every WebSocket, loopback included. A web page that happens to be
  open in your browser cannot drive the daemon just because it runs on the same machine.
- Compared in constant time.
- Sent as an `Authorization: Bearer` header for HTTP and as the first frame of a WebSocket. It is
  never accepted from a query string, so it does not end up in access logs or browser history.
- Pairing links carry the token in the URL fragment (`/#token=...`). Browsers do not send fragments
  to servers. The web app stores the token in local storage and removes it from the address bar.
- "Rotate token" replaces it and closes every open connection at once, event streams and terminals
  included. Every paired device has to pair again.

- "Add to Home Screen" on a phone puts the token back into the address for up to five minutes, or
  until you press Done. A home screen app has storage of its own, and the icon remembers the address
  it was made from, so this is how the installed app starts out paired. The icon keeps that link on
  the device.

Treat a pairing link like a password. Do not paste it into chats or screenshots.

## Request checks

Every request passes three checks before any handler runs:

1. **Host allowlist.** The `Host` header must be one of the names the daemon actually serves:
   loopback, the Tailscale or LAN address while that access is on, and the MagicDNS name while
   `tailscale serve` fronts the daemon on it. This blocks DNS rebinding,
   where a hostile page resolves its own name to `127.0.0.1`.
2. **Origin allowlist.** A browser `Origin` header, when present, must be one of the same hosts.
   Cross-origin pages are refused even if they somehow had the token.
3. **Token.** As described above.

Trust is never derived from the `Host` header or from the request being local.

## The web page

- Every response carries a Content-Security-Policy. Scripts load only from the daemon itself, with no
  inline scripts and no `eval`. Network connections go only to the daemon. The page cannot be framed
  by another site.
- Agent output is rendered as text and sanitized markdown, never as raw HTML. Images in a reply that
  point at another site are shown as links, so opening a session does not call out to that site.
- The preview panel shows pages you choose (for example your dev server) in a frame. Those pages run
  with their own origin and cannot read Agentwhistle's token.

## Files and commands

- File routes resolve symlinks and refuse any path outside the session's workspace.
- The folder browser used when adding a project is limited to your home directory.
- The daemon starts programs without a shell and passes arguments as an array. The exceptions are
  the things that are shell commands by nature: your own setup script for new worktrees, and the
  terminals.
- Deleting a project or a session in Agentwhistle never deletes files from disk. Removing a worktree does
  remove that worktree folder, and refuses when it has uncommitted changes unless you force it.

## Permissions for the agent

Agentwhistle passes Claude Code's own permission system through unchanged. The default mode is "Ask": edits
and commands wait for your approval in the chat. "Bypass" skips every prompt. It is never the
default, it is marked as dangerous in the interface, and it takes a second press to select.

Claude Code only enters bypass when it starts, so picking it for a running session restarts the
process after the turn. Until then Agentwhistle itself approves the calls that process asks about, so the
mode you see is the mode you get. Questions from the agent and plan approvals still reach you in
every mode.

Automations run unattended. Pick their permission mode deliberately.

Files you attach to a message are stored under `~/.agent-pod/attachments/<session>`. That one folder
is readable by its session without a prompt. Nothing else outside the workspace is.

## Antigravity

With the Antigravity desktop app installed, Agentwhistle reads the app's data folder under `~/.gemini` and
drives the running app through the DevTools port the app opens on loopback, plus a few calls to the
app's own language server on loopback. Both are private interfaces of that app, bound to this
machine, and reachable by any local process already. Agentwhistle reads the language server's token from the
process list, the same way the app's own window gets it; the token never leaves the daemon and is
not logged. Agentwhistle never writes to the app's files. Transcripts of mirrored conversations are copied
into `~/.agent-pod/transcripts` like every other session's. Messages, answers and model picks sent
from Agentwhistle are typed into the app's window as if by a person, so the app's own permission prompts
and settings apply unchanged. The mirror can be turned off in Settings.

## Logs

Tokens are redacted from log lines. Pairing links are printed only by `npm run pair`, in your own
terminal, because you asked for them.

## What is not protected

- Anyone with access to your unlocked user account on the Mac can read the token file.
- Tailscale access control is yours to configure. Agentwhistle trusts any device on your tailnet that
  presents the token.
- Traffic to the Tailscale address is plain HTTP inside the encrypted Tailscale tunnel, unless
  `tailscale serve` is in front of it. Do not expose the port through a public tunnel or a reverse
  proxy without adding TLS and your own access control. `tailscale funnel` would do exactly that, and
  Agentwhistle never sets it up.
- LAN access has no transport encryption at all. Use it only on networks you control.
