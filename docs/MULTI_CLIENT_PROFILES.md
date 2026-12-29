# Multiple Antigravity Clients on One Mac

Run two (or more) Antigravity Desktop clients side by side, each signed into its own Google
account, while projects, conversations and chat logs stay identical in every client. From iPhone
and Apple Watch there is nothing to switch: the Mac decides which client serves each action.

## How the split works

| Thing | Scope | Where it lives |
| :--- | :--- | :--- |
| Google account / session | **Per client** | `~/Library/Application Support/Antigravity[-<id>]` (Electron user-data dir) |
| Window set, layout, DevTools port | **Per client** | same user-data dir |
| Projects, conversations, chat logs, brain artifacts | **Shared** | `~/.gemini/antigravity` (one SQLite WAL store) |
| Rules, MCP servers, skills, sidecars, project definitions | **Shared** | `~/.gemini/config` |
| Language server (`language_server_real`) | **Per client** | one process per client, its own CSRF token |

Antigravity derives its store path from the app name (`~/.gemini/<appname>`), so every client
launched from `/Applications/Antigravity.app` reads and writes the same conversation database.
The account, however, is bound to the Electron user-data dir, which is exactly what
`--user-data-dir` separates. One app bundle plus one user-data dir per account gives separate
logins with a single shared history.

## Setup

```bash
# once: put the CLI on PATH
antigravity-hud/scripts/agy-profiles install

# register a second client and build a launcher app for it
agy-profiles add 2 --label "Account 2" --color purple
agy-profiles app 2            # /Applications/Antigravity Account 2.app

# start it, then sign in with the second Google account
agy-profiles launch 2
```

`agy-profiles launch all` starts every registered client, and the HUD menu bar gains an
**Antigravity Clients** submenu (green dot = frontmost, blue = running, white = stopped) with an
**Open All Clients** entry.

Check the result at any time:

```bash
agy-profiles list
agy-profiles doctor
```

`doctor` verifies that every client reads the shared conversation store, that its DevTools port
answers, and that two clients are not signed into the same account. It exits non-zero when
something needs attention.

## How mobile actions get routed

`AntigravityProfiles` (HUD) enumerates every client's renderer windows over CDP and ranks them per
conversation before sending anything:

1. the window that already renders that chat (`/c/<id>`),
2. a window showing that chat's project section,
3. the client that last served this chat (sticky binding, persisted),
4. the primary client.

So answering an `ask_question` from the Watch lands in the window where the chat is already open
instead of hijacking whatever the other client is showing, and follow-up messages keep going to
the same client. Voice dictation and "which project is open" detection use the frontmost client
instead of the first one that answers.

The phone sees the clients as status only:

- `GET /api/clients` and the `clients` array inside `/api/status`
- `POST /api/clients/launch {"id": "2"}` wakes a stopped client
- iOS **Settings -> Antigravity Clients** lists each account with a live dot and a `Wake` button

## Two profiles in one window

One Electron window cannot hold two Google sessions, so a single window with both accounts is not
possible without patching Antigravity itself. What the HUD does instead is make the two windows
behave like one surface: identical project and chat lists, shared sidebar power-ups (tags, done
checkboxes, automation grouping are patched into every client's windows), and routing that keeps
each chat in the window it already lives in.

## Isolated-home profiles (fallback)

`agy-profiles add <id> --isolate-home` runs a client under its own `HOME`
(`~/.agy-profiles/<id>`), which is only needed if a future Antigravity build moves the account
token out of the user-data dir. The fake home symlinks every top-level entry of the real home, so
terminals, git, ssh and caches still resolve to the real files, and `.gemini/config` plus the
conversation store are symlinked back to the shared originals. SQLite resolves the database
symlink, so the `-wal` and `-shm` files are created next to the real database and all clients
share one write-ahead log. `agy-profiles doctor` reports any file that was created only inside an
isolated home.

## Limits worth knowing

- A conversation started by account A and continued from account B runs the new turn on account
  B's quota. The local trajectory renders either way, but server-side continuation of someone
  else's cascade is not something Antigravity documents, so keep long cascades in the client that
  started them (the sticky binding does this by default).
- `installation_id` is shared between clients launched from the same bundle.
- Antigravity's own updater replaces `/Applications/Antigravity.app`; launcher wrappers created by
  `agy-profiles app` keep working because they call the CLI, not the bundle.
