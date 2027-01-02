# Changelog

All notable changes to Agentwhistle are recorded here. Older entries use its former
names: Antigravity Remote, the HUD (now Agentwhistle Notch) and Pod (now the cockpit).

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Entries are grouped by the part of the suite they affect: the iPhone app, the
Apple Watch app, the macOS HUD, the cloud bridge, and the tooling.

Releases are cut with `make release VERSION=x.y.z`. See
[docs/RELEASING.md](docs/RELEASING.md).

## [Unreleased]

The headline change is that the suite drives two agent runtimes instead of one.
Google Antigravity is still there, and the user's own installed Claude Code CLI
is now a first-class second engine on the phone, the watch, the HUD and the
cloud. The phone also stops depending on the Mac being awake.

### All apps

- **One name: Agentwhistle.** The notch app, the cockpit, the iPhone and Watch apps,
  their widgets, the installer, the docs and the landing page now show the same
  name. On the Mac the cockpit app is listed as Agentwhistle and the notch app as
  Agentwhistle Notch, so the two can be told apart. The cockpit is now
  installed as `Agentwhistle.app`. Bundle identifiers, folders, URL schemes,
  settings and pairing are unchanged. The name lives in one
  constant per platform, and tests fail when a plist, a page or a script holds a
  different one.
- **New logo.** A whistle with three dots of sound, one per agent, on every icon,
  in the menu bar and on the start screens. The notch app wears it in orange.
- App Intents titles no longer carry a product name: "Open Chat", "Agent Status",
  "New Agent Task" and "Stop Agent".

### iPhone

- **Draw and speak from the share sheet.** A shared picture can be marked with the
  red pen right in the share window. Speak opens the app with the same picture,
  lines, text and project, and starts recording, because iOS gives extensions no
  microphone. A send now skips a dead route in seconds, shows its progress and
  errors above the keyboard, and a swipe down can no longer cancel it.
- **Page editor in Safari.** A Safari extension that ships inside the app. Open your
  site and a round button floats on top of it: tap it to choose the project and how to
  mark things: hold an element with a finger while taps and scrolling keep working, draw
  with the pencil or a finger, or just browse. The editor stays open when you follow a
  link. Mark an element, say what to change and see it on the page in a few seconds. The
  button stays where you drag it and comes back by itself on sites you edited before.
  Marks made while you talk land in the text as numbers. Every change can be undone, one
  button shows the page as it was, and "Send to <project>" starts a chat in the project
  that puts the approved changes into the source without deploying them. Turn it on
  once: the puzzle button in Safari's address bar, Manage Extensions. Where Safari's own
  dictation refuses to work, the Mac writes the words down. Live edits need the Mac
  awake and an updated notch app.
- **Send selected text from Safari.** Select text on any page and "Send to agent" shows up
  under it. A tap starts the recording, Send puts your words and the text into a chat you
  picked or a new one, and the site remembers the choice. The agent also gets the address,
  the section, the block with its selector and classes, and the elements in the selection.
  Keys in the address and anything typed into fields stay out. A recording that did not
  reach the Mac is kept for another try, here and in the page editor. While the page editor
  is open in "Hold to mark", text cannot be selected.
- **iPad: hardware keyboard.** Command-Return sends, Command-N opens a new chat and
  Command-F jumps to the search field, also from an open chat or with the list hidden.
  In a chat Return sends and Shift-Return starts a new line. In the new chat screen
  Return starts a new line and Command-Return creates the chat. The message field keeps
  its focus after sending. The on-screen keyboard and the iPhone work as before.
- **iPad: drag and drop.** Photos and files dragged from Photos, Files or Safari onto an
  open chat or the new chat screen become attachments, with a highlight while they
  hover. Links and selected text still land in the message field as text. Folders are
  refused, and a file over 30 MB says so.
- **iPad: rotation and a two-column layout.** The app turns with the iPad in all four
  orientations. The chat list stays on the left with the open chat next to it, and a
  button hides the list. Drag the border between them to resize the two. The width is remembered and a double tap resets it.
  In a narrow list the titles get shorter while the dates and buttons stay, and the rows
  do not get taller. The border stops where all of that still fits.
  A narrow iPad window falls back to the phone layout. The iPhone stays portrait.
- **iPad: files and changes next to the chat.** The files and the diff open in a column on
  the right that can be resized like the list, stays open between chats and reloads when
  the agent changes state. Upright, the chat list steps aside to make room.
- **iPad: gestures.** A swipe from the left edge pulls the hidden chat list out. A pinch
  changes the text size from 80% to 180%, separately for the chat and for the chat list,
  and both sizes are remembered. A photo can be dragged around while it is zoomed in.
- **iPad: a chat in its own window.** "Open in New Window" in the menu of a chat row puts
  it in a second window, so two chats can stay side by side.
- **iPad: layout shortcuts and pointer.** Control-Command-S shows or hides the list,
  Option-Command-I the files, Option-Command with the arrow keys moves between chats, and
  Command with plus, minus or zero sets the text size. Rows light up under the pointer.
- **iPad: start a chat from any screen.** A panel with your projects slides in from the
  right edge with a swipe. A tap on a project opens a
  new chat there, and the chat appears on the right as soon as it is created. Each
  project keeps its own engine, model and effort, and such a chat stays on its model
  without changing the default on the Mac.
- **iPad: double tap in any app to draw and talk.** A new Shortcuts action, Mark Up
  Screenshot, opens a fresh screenshot over the whole screen with the pen ready and the
  microphone on. Circle things, say what to change and tap Send, the words and the
  picture go to a project or a chat. Put Take Screenshot before it and the shortcut on
  AssistiveTouch's Double-Tap, or on a squeeze of Apple Pencil Pro. The floating panel
  shows the steps.
- **iPad: a floating panel for screenshots.** "Open the floating panel" in the project
  panel opens a small separate window. Put it into Slide Over once and it comes back with
  a swipe from the right edge over any app. On iPadOS 27 it captures the iPad screen, and
  it also takes a saved screenshot or a Chrome window on the Mac. Drag to select an area,
  mark it with a red pen, type or dictate what to change, and send it to a chat you
  already have or to a new chat in a project.
- **Claude Code chats on the phone.** Start, resume and steer a real `claude`
  session: live turns, thinking and tool calls, permission prompts,
  `AskUserQuestion` choices and plan approvals, the Claude model and effort
  picker, permission mode, attachments, dictation, and the account's 5 hour and
  7 day rate limit windows.
- **Working notes kept apart from the reply.** What Claude writes between tool
  calls now sits in the working card while a turn runs and folds into a one-line
  work log above the answer when it ends, so progress never reads as the result.
- **One-tap handoff between engines.** "Continue in Claude Code" and "Continue
  in Antigravity" carry a conversation across runtimes, and the same button
  appears on an error card.
- **Engine badge and filter.** Every chat row says which runtime it runs on, the
  list filters down to one engine, and recent and archived pages are paged per
  engine.
- **Automatic fallback to the 24/7 cloud bridge when the Mac is asleep.** The
  phone learns the cloud address by itself from the Mac's status, the pairing
  QR or the encrypted beacon. On a timeout or a 502, 503, 504 or 530 it moves
  status, streaming, new chats, sending, voice and uploads over to the cloud,
  shows a banner that names the Mac-only capabilities that are paused, and
  hands control back the moment the Mac wakes.
- **Plain-language turn summaries.** A chat row now leads with a TL;DR of what
  the agent actually did and an explicit Action Needed line, instead of the raw
  name of the last tool. Code, file paths, git output and test-runner noise are
  stripped out of the summary.
- **In-chat triage.** Mark a chat done or put a colour label on it from a slim
  bar inside the chat, and the Done state now syncs last-writer-wins across
  phone, watch and HUD instead of being a local flag.
- **Dictation anywhere in the composer.** The mic stays available with text or
  files already staged, finishing a recording inserts the transcript for review
  instead of sending it, a second recording appends to the first, and a task
  can be dictated straight into the New Chat sheet.
- **Walk and Talk on iPhone.** Hold a conversation over AirPods, dispatch
  several spoken ideas as separate tasks across projects in one session, and
  hear completions read back.
- **Action Button router.** One press opens whichever agent is waiting on you,
  resumes a live Walk and Talk session, or opens the instant New Chat composer.
- Live Activities now refresh over push tokens, so the Lock Screen and Dynamic
  Island stay current while the app is suspended.
- Drafts, slash-command chips and staged attachments survive a cold launch, and
  moved out of Caches into Application Support so an OS or app update cannot
  purge them. A draft follows you when you switch projects in the New Chat
  sheet instead of leaving a duplicate behind.
- Tapping a push notification, a widget or a Live Activity opens that exact
  chat, including from a cold launch, instead of landing on the chat list.
- The chat viewport no longer jumps when you send, notifications for the same
  chat stack instead of replacing each other, older projects stay visible in
  the sidebar, and photos load reliably over cellular and after a long
  background.
- The thinking card is quieter: a shimmering label instead of a spinner and a
  duplicated progress bar, with a long reasoning trace faded down to its tail
  until "Show full reasoning" is tapped.
- The app presents itself as **Agents** on the Home Screen, since it no longer
  drives only Antigravity.
- **New Chat fits a short iPad window.** In a half-height window the top rows slid under
  Cancel and the start button fell off the sheet. The sheet now opens tall enough for the
  whole composer, scrolls when it still does not fit, and keeps the start button in view.

### Apple Watch

- A watchOS widget bundle, so active, waiting and completed counts appear as
  watch face complications. The counters no longer lag behind the app.
- Chat detail shows the TL;DR and Action Needed summary and the engine badge.
- Answering from the wrist is routed to the Mac window that already has that
  chat open, instead of hijacking another window or another signed-in account.
- The watch follows the same Mac-to-cloud fallback as the phone, so the wrist
  keeps working while the Mac sleeps.

### macOS HUD

- **Chrome windows for the iPad.** The bridge lists the open Chrome windows and takes a
  picture of one on request. It needs the Screen Recording permission and asks for it the
  first time.
- **Claude Code engine.** The HUD drives the user's own installed `claude` CLI
  over the official `stream-json` protocol, so their `CLAUDE.md` files,
  subscription login, installed skills, slash commands, hooks and MCP servers
  are all preserved rather than reimplemented. The menu-bar strip, counters,
  hover drawer, open-next-waiting actions and voice hotkeys all follow the
  selected engine.
- **Multi-account Antigravity clients (`agy-profiles`).** Run several
  Antigravity Desktop clients side by side, each signed into its own Google
  account, over one shared conversation store, so projects and chat logs are
  identical everywhere. Phone, watch and voice actions are ranked across every
  client's windows (the window already showing that chat, then one showing its
  project, then the client that last served it, then the primary), so nothing
  has to be switched by hand. New Antigravity Clients menu with live per-client
  state and a Wake action, and a `doctor` subcommand that fails loudly when two
  clients share an account.
- **On-device dictation on the Apple Neural Engine.** Parakeet CoreML
  transcription is now the default engine, with Apple Speech as the fallback
  when the model is not on disk. Smart Paste drops the text at the cursor in
  whatever app is focused, an editable filler blacklist removes "uh" and "um"
  deterministically, output is lowercase while URLs and paths keep their case,
  system audio mutes itself while recording, corrections are learned, selected
  text can be edited by voice, and a copyable fallback appears when macOS
  refuses accessibility insertion. New `ctrl_opt` and `ctrl_cmd` hotkey
  presets. The microphone unit is pre-warmed on key-down, which takes hundreds
  of milliseconds off the hotkey path without an orange recording indicator.
  Optional local-LLM cleanup of long dictations is off by default.
- **Walk and Talk on the Mac.** A dedicated window plus a local voice daemon
  that keeps Whisper Large v3 Turbo on the Metal GPU and neural text-to-speech
  warm on loopback, for sub-second turn-taking over AirPods.
- **Battery-aware sleep handoff.** On AC power the Mac stays reachable for the
  phone with the display asleep, as before. On battery it now releases the wake
  assertion after an idle grace window, 10 minutes when a cloud fallback is
  configured and 20 minutes when there is none, so a MacBook in a bag sleeps
  instead of draining. A running agent or a live Walk and Talk session resets
  the window.
- **One cockpit for Mac and cloud agents.** Local and 24/7 cloud conversations
  appear and are controlled in the same list.
- **"Open Cockpit".** One menu item and one drawer button bring Pod forward: the
  app when it is installed, else its page in the browser.
- Tailscale mesh addresses are published in the pairing beacon and in the
  status payload and preferred over the public tunnel, and a Tailscale
  `100.64/10` address is no longer mistaken for the LAN IP.
- Analytics include headless `antigravity-cli` conversations and their token
  usage, skipping zero-turn probes and labelling the rest as background CLI
  tasks.
- A turn that finished without writing a reply now closes with an honest
  placeholder saying how many planning steps and tool runs it burned, instead
  of appearing to think forever.
- Claude Code chats are ordered by their newest turn rather than by file
  modification time, a force-sent message no longer ends a turn with a
  fabricated error, and a chat stays attributed to you after a background task
  reports into it.
- **A Claude Code chat opens in Pod.** Clicking one, or "open on Mac" from the
  phone, shows it in the Pod window when Pod knows the chat. When Pod is not
  running, is older than this change or does not have the chat, the click does
  what it did before, with one exception: a session that is still working is
  never resumed a second time in Terminal, because two processes writing one
  transcript corrupt it. The Mac beeps instead. Setting the default
  `openClaudeChatsInPodV1` to `false` turns the Pod step off.
- **Replies to a Pod chat go through Pod.** A message, an answer, a stop or a
  queued message from the phone, the Watch, the notch or voice is handed to Pod
  when the chat is Pod's. Before, the HUD started a second `claude` on the same
  conversation. When Pod does not confirm in time, the reply is reported as
  possibly delivered and never sent again on its own. When Pod is down and
  another process still has the chat open, nothing is sent and the phone says so.
  `defaults write com.solotounicorn.AntigravityHUD forwardClaudeChatsToPodV1
  -bool false` brings the old behaviour back.
- **The counters know what Pod chats are doing.** Working, waiting for you, done
  and failed come from Pod, with the question, its options and an id, so the
  phone and the Watch can show and answer it.
- **Finished Claude Code processes no longer pile up.** The HUD asked an idle
  session to quit, forgot it at once and never looked again, while the CLI can
  catch that request and stay. It now checks, kills the process after 10 seconds
  if it is still there, and remembers it across a HUD restart until it is gone.
  A process is only touched when its pid, start time and command all match the
  record. Changing the effort of a chat also no longer wipes the record of the
  process that replaced the old one, and a session that dies on its own is
  noticed right away instead of showing as running.
- **Dictation keeps its speed while the Mac is busy.** launchd ran the notch app as
  a background daemon, which capped every thread at a low priority, so a build or
  a video render could stretch a 0.1 second transcription to 3 to 15 seconds. The
  LaunchAgent now asks for the `Interactive` process type, and one written by an
  older build is upgraded on launch and takes effect at the next login.

### Desktop and phone cockpit (`agent-pod`)

- **Other Mac apps can open a session.** Pod.app answers
  `agentpod://session/<id>` links, also when the link is what starts it. A link
  can only name a session to show, and anything malformed is dropped.
- **One window for both runtimes.** The Pod cockpit moved into this repo under
  `agent-pod/`. Claude Code sessions and Antigravity conversations sit in the
  same sidebar, inbox and composer, with the same phases: working, waiting for
  you, done and unread, failed. Claude sessions run the installed `claude`
  binary through the official Agent SDK; Antigravity conversations are read
  from the app's own store and steered in the running app.
- **A new chat is always in the list.** A chat started in a collapsed project had
  no row in the sidebar, only a count on the folder. Starting one now opens the
  project, and a collapsed project keeps the open chat and any that is working,
  waiting, failed or unread on screen, on the desktop and on the phone.
- **Antigravity across several signed-in clients.** Per-profile DevTools port
  discovery, a sticky window binding per conversation, quota buckets, slash
  commands and the environment per workspace, and HUD colour labels kept in
  step both ways.
- **Starting an Antigravity session no longer needs the folder opened by hand.**
  A folder the app has never seen is registered as a project of the app on the
  spot. Only a folder that is not on disk is refused.
- **A chat under `/goal` stays readable.** A run of stop-hook nudges folds into
  one line that counts them, system messages lose the boilerplate first line
  the app wraps them in, and a background task report keeps the task, how it
  ended and a short tail of its output.
- **Android phones get the cockpit as an app.** With `tailscale serve` in front
  of the daemon, Pod hands out an `https://<mac>.<tailnet>.ts.net` pairing link
  and puts it in the QR code. On that address Chrome installs Pod from a web
  manifest with a one-tap "Install Pod" button in the host sheet, and Web Push
  works with the app closed, the same notifications the iPhone already got. The
  installed Android app shares the pairing with the tab it came from, so it
  opens paired. iPhone keeps its own "Add to Home Screen" flow untouched.
  Moving a device from the http link to the https one costs one more pairing.
  Where push is impossible, settings now say why instead of hiding the switch.
- **`make pod`, `make pod-pair`, `make pod-test`, `make pod-app`,
  `make pod-install-app`** with `POD_PORT` and `POD_HOME`, so a second instance
  can run next to the one that already serves live sessions.

### Security

- **The bridge authenticates by the TCP peer address, not the `Host` header.**
  Any device on the LAN could previously skip the bearer token by sending a
  local-looking `Host`. Only connections that really originate on the Mac are
  tokenless now, and the token comparison is constant time.
- **Chrome screenshots are only for paired devices.** Requests from the Mac itself need no
  token, so a web page could have read them. The bridge refuses such requests here.

### Cloud bridge

- **A 24/7 headless Linux bridge.** `cloud-hetzner/agy_linux_bridge.py` runs
  the official Antigravity CLI on a headless Ubuntu server and serves the same
  REST and SSE protocol as the Mac HUD, so the unmodified iPhone, watch, widget
  and share-extension clients talk to it without knowing the difference. Ships
  with a Dockerfile, compose files, a Caddy TLS config, systemd units, a
  WAL-safe migration script from the Mac, and a test suite. No third-party
  Python dependencies.
- Headed Chrome under Xvfb behind a fail-closed proxy firewall, plus a migrator
  that ports MCP servers and scheduled sidecars from macOS to Linux.
- A single-leader lease fence for the desktop-to-cloud cron cutover, so no
  scheduled job can run twice across the two hosts, with per-platform network
  guards.
- A documented and enforced Mac versus cloud runtime boundary, Telegram session
  isolation so the two hosts never trigger a duplicate-auth logout, and
  last-writer-wins task sync that collapses cross-host duplicates.
- An operations stack for the Ubuntu box: a webhook hub, a document OCR worker,
  SQLite streaming replication, a local search service, and scheduled state,
  endpoint and backup audits.
- The cloud web dashboard and its floating dock were rebuilt on one shared
  design system, with the pairing step rendered inline instead of bouncing
  through a browser prompt.
- Hardened the Caddy v2 authorization expressions, made the Mac sync script
  work with the `openrsync` that ships on macOS, fixed token loading for the
  headless systemd unit, and aligned the cloud status, health and beacon role
  with what the phone's fallback logic expects.

### Tooling and docs

- **One-command install for anyone who is not a Swift developer.**
  `scripts/install.sh`, runnable straight from `curl`, checks the macOS version,
  the architecture, the Swift toolchain, the Antigravity store, the `claude` CLI
  and Node, says plainly which of them is missing, then builds and installs
  `/Applications/AntigravityHUD.app`. It refuses to replace a HUD that is
  already running, because that process is the parent of the Claude Code
  sessions it started, and points at `make -C antigravity-hud restart` instead.
  The README Quick Start now leads with that line and is honest about the two
  walls behind it: there is no App Store build, and a free personal signing team
  expires an installed iPhone build after 7 days.
- **A written plan for selling this.**
  [docs/MONETIZATION_AND_DISTRIBUTION.md](docs/MONETIZATION_AND_DISTRIBUTION.md)
  records where the money can come from and in what order: free and MIT for the
  Mac HUD, the bridge, Pod and the cloud bridge, one $39 non-consumable unlock
  for the iPhone and Watch app, no hosted relay and no subscription. It also
  names the single hard gate, which is that no Apple Developer Program account
  is connected yet, so there is currently no App Store, no TestFlight and no
  notarized download.
- **Ship a build to the iPhone over Wi-Fi or from another country.**
  `scripts/agy-phone-install.sh` and `make phone-status`, `phone-ship`,
  `phone-watch` and `phone-ota` cover three transports: the USB cable, Wi-Fi
  over CoreDevice, and an over-the-air install served from the Mac itself over
  the certificate Tailscale issues for its tailnet name, so no build bytes
  touch a cloud host. Builds are pinned with their version, build number and git
  HEAD, because a deferred install once shipped another session's uncommitted
  work under an unchanged build number. `make phone-status` says which tier is
  live and what is blocking the others. See
  [docs/PHONE_BUILD_DELIVERY.md](docs/PHONE_BUILD_DELIVERY.md).
- **`harness_doctor.py` and `make doctor`.** A zero-dependency self-diagnostic
  that concurrently audits language server and SQLite WAL health, rule-file
  byte caps, hook `PATH` safety, local daemons, RAG lock contention, every
  configured MCP server, OAuth token refresh and LaunchAgents, with `--json`,
  `--offline` and `--fix-safe`. Paired with a lock-free `/api/health` endpoint
  on the bridge.
- **CI actually runs tests.** Until now it only compiled Swift. A new
  `ubuntu-latest` job runs a shell syntax check and three unit-test suites, and
  reports within a minute even when the hosted macOS pool refuses to hand out a
  runner. Superseded runs on the same ref are cancelled, every job has a
  timeout, and the watchOS target is typechecked alongside iOS. `make
  test-python` runs exactly that job locally.
- `make restart` on the HUD refuses to kill the app while a Claude Code turn is
  in flight, and `scripts/hud-restart-when-idle.sh` waits for an idle moment.
  Phone-started agent sessions are child processes of the HUD, so restarting it
  at the wrong time kills live work.
- `make test-cloud-sync` plus a `cloud-sync` CLI for auditing and previewing
  the two-host sync plan.

### Removed

- The automation scheduler inside the macOS HUD. It had imported a copy of every
  cockpit automation and ran it a second time, seconds apart from the original.
  Automations now live in the cockpit only.
- The web dashboard built into the macOS HUD. The pairing link now opens a small
  page with an "Open in the iPhone app" button, and Pod is the web cockpit. The
  bridge no longer accepts its access key as a `?token=` query parameter.
- Everything the HUD changed in Google Antigravity's own window except the seven
  colour labels: the "See all" limit and inline link, compact rows, the hidden
  top menu, the Automations group, list checkboxes, TL;DR highlighting and the
  remembered model per project. The HUD no longer rewrites Antigravity's code,
  so an Antigravity update can no longer send its window into a reload loop.
  Windows changed by an earlier version are cleaned up with a single reload.
- HUD screens that the cockpit covers: the new-chat form in the drawer, the quota
  bar with its model switcher, and the Account and Analytics tabs in Settings.
  The phone keeps its own account, quota and analytics screens, and the HUD still
  collects the data behind them. Starting a chat by voice is unchanged.
- The separate **Today** tab on iPhone, added and then withdrawn during this
  cycle. Its useful half, the in-chat triage bar and the last-writer-wins Done
  state, stayed.

## [1.0.0] - 2026-12-06

First public release: a native iPhone, Apple Watch, Dynamic Island and macOS
notch companion for steering Google Antigravity agents away from the desk.

### iPhone

- Mission control over every Antigravity conversation, with live step, tool and
  thinking streams arriving over Server-Sent Events, and recursive subagent
  hierarchies collapsed behind a `+N` badge.
- One-tap answers to an agent's `ask_question` prompt, including single-select,
  multi-select and free-text replies.
- Slash-command chips and a model and effort picker, so `/goal`, `/plan` and
  `/compact` are reachable without typing them.
- Immediate Send Now delivery for a timer-paused or running agent, and a
  three-tier Retry that recovers an error-terminated cascade without issuing a
  duplicate prompt.
- Git diff viewer, swipeable markdown artifact carousels with a zoomable image
  gallery, and Swift Charts analytics over 7, 14 and 30 days of token, step and
  turn counts.
- Live previews hub: the dev servers listening on the Mac are discovered and
  opened on the phone through an authenticated HTTPS tunnel.
- App Intents and Siri shortcuts for opening a chat and starting a new one.

### Apple Watch

- Active, waiting and completed agent cards on the wrist, with a chat detail
  view for reading a turn.
- Haptic alert when an agent stops on a question, answered by a quick-tap
  option or by dictation.

### Widgets and share extension

- Live Activities on the Lock Screen and in the Dynamic Island, tracking step
  progress and the running tool.
- Home Screen and Lock Screen widgets with active and waiting counters, top
  chats and per-model quota gauges, plus a Control Center widget for a new chat.
- A share extension that routes a screenshot, stack trace, URL or text from any
  app into an existing or new conversation.

### macOS HUD

- Menu-bar notch strip showing running, waiting and completed counts, unfolding
  a non-activating panel on hover so focus never leaves the editor.
- Read-only watcher on the Antigravity SQLite write-ahead log driven by kernel
  file-system events rather than polling, so the HUD never opens the store for
  writing and never holds a lock.
- Optional sidebar power-ups injected into the Antigravity window: seven-colour
  conversation tags, grouped automations, list checkboxes and per-project model
  memory.
- Hands-free voice summon on a global hotkey, with built-in microphone routing
  that keeps AirPods in stereo, and phonetic project names.
- Local bridge server on `127.0.0.1:17389`, advertised over Bonjour as
  `_antigravity-hud._tcp`, with a QR pairing window and an optional Cloudflare
  quick tunnel for cellular access.
- `AES-256-GCM` rendezvous beacon keyed with `HKDF-SHA256` from the pairing
  token, so the phone finds the Mac again after the tunnel URL rotates on wake
  without the URL ever travelling in plaintext.

### Tooling

- `Makefile` targets for the macOS HUD and for iOS and watchOS simulator builds.
- A GitHub Actions workflow compiling the macOS HUD and the simulator schemes on
  every push.

[Unreleased]: https://github.com/loginov-kirill/antigravity-remote/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/loginov-kirill/antigravity-remote/releases/tag/v1.0.0
