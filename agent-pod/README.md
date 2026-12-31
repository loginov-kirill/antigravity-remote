# Agentwhistle cockpit

A cockpit for running many Claude Code sessions at once. Each session can work in its own git
worktree, so agents do not step on each other. You get a compact sidebar with color labels, a chat
view, a diff review with notes for the agent, a terminal, and the same screens on your phone over
Tailscale.

Agentwhistle does not reimplement Claude Code. Every session runs the `claude` CLI installed on your machine
through the official Claude Agent SDK, with the standard Claude Code system prompt and your own
settings, CLAUDE.md files, hooks, skills and MCP servers. What you get in Agentwhistle is what you get in the
terminal, with a different window around it.

If Google Antigravity is installed, its conversations show up in Agentwhistle too, next to the Claude Code
sessions, and can be steered from the same screens while the app runs. See "Antigravity" below.

## What is inside

| Part | Path | What it does |
| --- | --- | --- |
| Daemon | `apps/server` | Node process. Runs sessions, worktrees, git, terminals and automations. Serves the API, the WebSocket and the built web app on `127.0.0.1:7717`. |
| Web app | `apps/web` | React interface for desktop and phone. |
| Mac app | `apps/desktop` | Small native Swift window around the web app with a menu bar item and notifications. No Electron. |
| Protocol | `packages/protocol` | Types shared by the daemon and every client. |

The daemon's modules live in `apps/server/src/modules`: `system`, `projects`, `claude`, `antigravity`,
`git`, `files`, `terminal`, `automations`, `analytics`, `search` and `push`.

## Requirements

- macOS (Linux should work for the daemon and web app, it is not tested)
- Node 22 or newer
- Claude Code installed and logged in (`claude --version` works in your terminal)
- git, and optionally the GitHub CLI `gh` for pull requests
- Tailscale on the Mac and the phone if you want phone access

## Run it

```bash
npm install
npm run build
npm start
```

Then, in another terminal:

```bash
npm run pair
```

That prints a pairing link. Open it in a browser on the same Mac. The link carries a secret token,
treat it like a password.

To build and open the Mac app instead:

```bash
make -C apps/desktop app
open apps/desktop/build/Agentwhistle.app
```

The Mac app starts the daemon by itself when it is not running and pairs automatically. Run
`npm run build` first: the app shows the built web app, and the daemon serves it from
`apps/web/dist`.

### Development

```bash
npm run dev
```

This runs the daemon and the Vite dev server together. Open the link from `npm run pair`, replacing
the port with `5273`.

## Phone access over Tailscale

Agentwhistle listens on loopback only. To reach it from your phone:

1. Open Settings, Remote access, and turn on "Reachable over Tailscale". Agentwhistle then also listens on
   this Mac's Tailscale address, and nowhere else.
2. Scan the QR code with the phone camera, or open the Tailscale link it shows. The phone must be on
   the same tailnet, which on Android and iPhone means the Tailscale app, signed in and connected.
   Without it, the only way in is the same Wi-Fi as the Mac with "Reachable on the local network" on.
3. On an iPhone or iPad, tap the host name at the top of the page, choose "Add to Home Screen" and
   follow the three steps. The icon opens Agentwhistle already paired. While those steps are on screen the
   page address carries the pairing link, so do not share the page from that screen.

There is no cloud relay. Traffic goes from the phone to the Mac inside your tailnet, which encrypts
it whether the address is http or https.

### The https address, for an Android phone and for notifications

Browsers give service workers, installable apps and push notifications to secure pages only, and
`http://100.x.y.z:7717` is not one, no matter what encrypts the wire underneath. Tailscale can put a real
certificate in front of the daemon, on a name only your tailnet resolves:

1. In the Tailscale admin console, open DNS and turn on MagicDNS, then HTTPS Certificates.
2. On this Mac, run `tailscale serve --bg 7717`. On a Mac App Store install the command lives at
   `/Applications/Tailscale.app/Contents/MacOS/Tailscale`. Use `tailscale serve reset` to undo it.
3. Agentwhistle notices within half a minute and puts `https://<this-mac>.<tailnet>.ts.net` at the top of the
   pairing links and into the QR code. Nothing is exposed to the internet: that is `tailscale funnel`,
   which Agentwhistle never asks for.

On that address an Android phone can install Agentwhistle: tap the host name at the top of the page and press
"Install Agentwhistle". The installed app is part of Chrome's profile and shares the pairing with the tab it
came from, so it opens paired and there is nothing to carry in the address. Push notifications then
work with the app closed, over the same Web Push an iPhone gets when it installs Agentwhistle this way. The
native AntigravityRemote app is a separate thing and uses Apple's own push instead.

A scheme change makes a new browser origin, so the pairing of each device is stored once per address.
Every phone and every browser pairs one more time when it moves from the http link to the https one.

## The sidebar

- One line per session, 23px tall. Each project shows its two newest sessions plus everything that is
  running, waiting for you, finished and unread, failed, or labeled. "See all (N)" expands the rest.
- A session with no status and no label leaves the list two days after its last activity, in projects
  and in Chats alike. It stays behind "See all (N)". Pinned sessions and the open one always show.
- A project with nothing left to show moves to "Quiet projects (N)", collapsed below the others, and
  comes back with its next session. A folder added in the last two days stays in the list.
- A collapsed project still shows the open session and any that is running, waiting, failed or finished
  and unread. Starting a session in a collapsed project opens the project.
- Seven label colors. A labeled session gets a colored stripe, a soft tint and a glowing dot, and is
  never hidden. Labels sync between devices with last-write-wins.
- Sessions started by automations are grouped under "Automations (N)", collapsed by default, with an
  "n active" badge.
- Pins, inline rename, a context menu, and a small dock with connection, Claude Code version and usage.
- While requests wait for you, an amber row under "New session" counts them and opens the inbox.
- "Chats" at the bottom holds every chat started without a project: a flat list, no folder, with a
  plus in its heading. Those chats run in your home folder.

## Sessions

- Start a session in the main checkout or in a fresh worktree on a new branch. A per-project setup
  script (for example `npm install`) and a list of files to copy (for example `.env`) prepare each
  new worktree.
- Permission prompts, questions from the agent and plan approvals show up as cards in the chat and as
  "Waiting for reply" in every list. The default permission mode is "Ask". Agentwhistle never turns on bypass
  by itself.
- Send while the agent is working: the message is queued for when the turn ends, or use "Now" to
  stop the turn and start on your message at once. Stop interrupts the turn and keeps the queue.
- Select text in a reply and a small comment box appears next to it. The quote and your comment are
  attached to your next message, so you can answer several points of a long reply in one go.
- Lists in a reply get checkboxes: tick the items you want and insert them into your message as a
  numbered "Selected items" list.
- The model, effort and permission mode you pick are remembered per project. A project drops its own
  permission mode once you pick the one settings already use, so a changed default reaches it.
- Any session can be opened in the real Claude Code terminal interface from the terminal tab, on the
  same conversation. The first time you open it, Claude Code may show its own one-time setup.
- Conversations you started in a plain terminal or in another Claude Code app can be imported and
  continued. They keep their own age in the lists.
- The task list the agent keeps for itself shows as "3 of 7" in the top bar, on the live card while
  it works, on the phone's session bar and on the fleet cards. Press the pill for the whole list.
- When the context window runs high, the ring in the top bar turns amber and a "Compact" button
  appears next to it. "Compact context" is in the session menu as well.
- Under every finished turn, chips name the files it changed with the lines added and removed. A
  chip opens that file's diff in the review panel.
- A thin minimap along the right edge of a long conversation marks your messages, the answers,
  failures and a waiting request. Press a mark to scroll there.
- "Export as Markdown" in the session menu downloads the conversation as a document: the messages
  in full, the work between them as a short list of steps.
- A project can name a check command (for example `npm test`). It runs in the session's workspace
  after every finished turn, and the session bar shows a green or red pill with the output. "Run
  check" in the session menu runs it on demand.
- Before every turn that starts with uncommitted changes, Agentwhistle copies those files aside. "Checkpoints"
  in the session menu lists them and puts them back. Only files are restored; commits, branches and
  the conversation stay as they are.
- Saved prompts live on the project and appear next to the composer's plus button. Picking one puts
  its text in the draft, so it can be edited before it goes out.
- The microphone next to the composer dictates into the draft, through the browser's own speech
  recognition. It is absent where the browser has none.
- "Compare runs" in the project menu starts the same prompt as two to four runs, each on its own
  model or effort and in its own worktree, and marks them "A/B" in the lists.

## Antigravity

Antigravity has no command line or API for its agent: the agent lives inside the desktop app. Agentwhistle
therefore does not run it. It reads what the app writes to disk and drives the app itself, the way
a person would, so the agent keeps the full harness of the desktop app.

- Conversations of the last two weeks appear as sessions with an orbit mark, under the Agentwhistle project
  whose folder they work in. A folder Agentwhistle does not know yet is added as a project. Conversations
  outside any folder go under Chats. Subagent conversations are not listed; they count into the
  "+N" badge of their parent.
- The sidebar and the inbox show the same phases as for Claude Code: working, waiting for your
  answer, done and unread, failed. A question the agent asks shows up as a card and can be answered
  from Agentwhistle, including from the phone.
- Opening a conversation loads its transcript: your messages, the agent's thinking and answers,
  every tool call with its output. Live conversations stay in step with the app.
- Sending a message, stopping, retrying a failed turn, "Send now" on a queued message, and the
  model pick in the composer all go to the running app. Agentwhistle's own queue shows what the app has
  queued. The app has to be running for these; reading works without it.
- "Open in Antigravity" in the session menu shows the conversation in the app.
- New sessions: the "New session" dialog offers Antigravity as the agent once its data folder is on
  this Mac. The project folder has to be open in Antigravity as a project already.
- Deleting such a session in Agentwhistle only forgets it here. The conversation stays in the app.
- The mirror can be turned off in Settings, General. Mirrored sessions are removed then and come
  back when it is turned on again.

What Agentwhistle reads: `~/.gemini/antigravity/conversation_summaries.db` (read-only), the transcript files
under `~/.gemini/antigravity/brain/<conversation>/.system_generated/logs`, the per-conversation
annotations, and the project configs under `~/.gemini/config/projects`. Agentwhistle never writes to any of
them. What Agentwhistle drives: the app window over the DevTools protocol the app has open on loopback, and
a few calls of the app's own language server (mark as read, pin, archive, retry). These are private
interfaces of the app and can change with an update of Antigravity.

## The setup panel

The fifth tab of the right panel, "Setup", lists what Claude Code actually loads in that workspace:
skills, MCP servers and whether they connected, subagents, plugins, hooks, slash commands, the
CLAUDE.md files in effect and the tool names. While a session has run in the folder the list comes
from the process itself; before that it is read from the config files on disk, which the panel says.

## Inbox and search

- The inbox (Cmd+I, or the amber row in the sidebar) lists every permission prompt, question and
  plan from every session, oldest first, with the same cards as in the conversation. Answer them
  there without opening each session. Failed turns are listed under them with a retry button. On the
  phone the same list sits at the top of the Active tab.
- Cmd+. opens the session that has been waiting the longest, and walks through the rest on repeat.
- The command palette (Cmd+K) also searches inside the conversations from three characters on, and
  lists the passages found under "In conversations". Picking one opens the session scrolled to that
  message.
- With no session open, the main area shows the fleet: every running, waiting, unread or failed
  session as a card with what it is doing, how long the turn has run, its task list progress and
  its context ring.

## Review

Changed files, a diff viewer, line notes that are sent back to the agent as one message, stage,
unstage, discard, commit with a suggested message, push and pull request creation through `gh`.

When a pull request exists, a "CI" pill next to it counts its checks: green when they all passed,
red on a failure, amber while runs are going.

"Review the diff with Claude" at the bottom of the panel asks a throwaway prompt with no tools to
read the change and answer with line notes. Each finding can be taken into the notes tray, where it
travels to the agent like a note written by hand. A project can turn this on for every finished turn
in its settings.

A worktree also gets a finish row: how many commits it is ahead of and behind its base branch,
"Update from main" (a rebase onto the newest base, undone on conflicts) and "Merge into main" with a
choice of merge commit, fast-forward or squash. The merge runs in the folder where the base branch
is checked out, which has to be clean. Tick "Remove the worktree and its branch afterwards" to be
done with it in one go; the sessions of that worktree go with it, while Claude Code keeps their
conversation files.

## Automations

Saved prompts that start a fresh session on a schedule (interval, daily, or manual). An optional
webhook receives a small JSON message when a session needs attention, so you can forward it to your
own push service.

## Notifications on the phone

Settings, Notifications, "Push notifications on this device" subscribes the phone through its
browser's push service (Apple's or Google's). The daemon then sends a push when a session waits for
a reply, finished or failed, under the same event switches as the webhook, and a tap on it opens that
session. On iPhone and iPad this works for the Home Screen app only, so install Agentwhistle first.

What leaves the machine is the title and one short line, with file paths, the pairing token and
email addresses removed, encrypted for that one device as the Web Push protocol requires. The push
service only relays bytes. The key pair and the subscriptions live in `~/.agent-pod` next to the
other state. A test button in the settings sends one to every subscribed device.

## Data and privacy

Everything stays on your machine under `~/.agent-pod`: the pairing token, settings, the list of
projects and sessions, Agentwhistle's copy of the transcripts, the checkpoint copies of changed files, and
worktrees. Claude Code keeps its own conversation files under `~/.claude` as usual, and Agentwhistle never
deletes them. Agentwhistle sends nothing anywhere except what Claude Code itself sends to Anthropic, the
optional webhook you configure, and the push notifications you subscribe a phone to.

Versions before January 2027 could write a transcript file out of order. The daemon sorts such files
once, in the background after it starts, and keeps every original untouched in
`~/.agent-pod/transcripts-backup`, one file per repaired session. Agentwhistle never deletes these backups, not
even when you delete the session. Keep the folder for 30 days after the repair. If your older chats
look right by then, delete the whole folder by hand.

Dictation is the one part that leaves the machine without Claude Code: the microphone button uses
the browser's speech recognition, so Safari and Chrome hand that audio to Apple's or Google's
service, the same one the on-screen keyboard's microphone uses. Nothing is recorded by Agentwhistle, and the
button is absent where the browser has no recognizer.

The theme setting has a "System" choice that follows the appearance of each device the page is open
on, and is remembered per device so the first paint already matches.

Read `docs/SECURITY.md` before turning on remote access.

## A note on accounts

Agentwhistle uses your own Claude Code installation and login on your own machine. It is a personal tool. If
you ever plan to distribute something built on the Agent SDK to other people, read Anthropic's terms
first: products for third parties are expected to use API keys, not claude.ai logins.

## Commands

| Command | What it does |
| --- | --- |
| `npm start` | Run the daemon |
| `npm run pair` | Print pairing links and a QR code |
| `npm run dev` | Daemon and web dev server |
| `npm run build` | Build the web app |
| `npm run typecheck` | Type-check every package |
| `npm test` | Run the tests |

Environment: `POD_HOME` (data directory, default `~/.agent-pod`), `POD_PORT` (default 7717),
`POD_CLAUDE_PATH` (path to the `claude` binary when it is not on the PATH), `POD_ALLOWED_HOSTS`
(extra host names the daemon should answer to, comma separated), `POD_LOG_LEVEL`.
