# Claude Code Session Supervision (Surviving A Notch App Restart)

A Claude Code session started from the iPhone used to be a plain `Process` child of
`AntigravityHUD.app`. Quitting or reinstalling the notch app closed the child's stdin (EOF) and destroyed
its stdout reader, so `claude` exited mid-turn. On 2026-12-29 one `make restart` orphaned four live
sessions at once: the phone showed `running 0`, no completion arrived, and the final replies existed
only inside `~/.claude/projects/<slug>/<sessionId>.jsonl`. Because new notch app builds ship several times
a day, every install was a choice between shipping and killing work in flight.

Sessions are now detached from the notch app process. The notch app is a viewer and a controller, not the owner.

---

## 1. What Changed

| | Before | Now |
| :-- | :--- | :--- |
| Spawn | `Foundation.Process`, child of the notch app, same process group | `posix_spawn` + `POSIX_SPAWN_SETSID`, own session and process group |
| stdin | anonymous pipe, dies with the notch app (EOF kills `claude`) | named FIFO opened `O_RDWR`, never reports EOF |
| stdout | anonymous pipe, reader thread dies with the notch app | append-only file, the child never blocks and never gets `SIGPIPE` |
| Notch app restart | session killed mid-turn, reply lost to the transcript | session keeps running, next notch app reattaches and keeps streaming |
| Notch app crash | same as a restart | identical recovery path, nothing special |
| Dead session | silent `running` chat forever | closed out honestly, completion delivered once |

## 2. State Directory

One directory per session under
`~/Library/Application Support/AntigravityHUD/claude-live-sessions/<sessionId>/`
(override with `AGY_CLAUDE_SESSION_STATE_DIR` for tests):

| File | Role |
| :-- | :--- |
| `stdin.fifo` | `mkfifo`, opened `O_RDWR` and dup'ed onto the child's fd 0. The descriptor carries a reader and a writer at once, so fd 0 never reports EOF even when no notch app process exists. A fresh notch app reopens the same path `O_RDWR` and keeps writing control frames. |
| `stdout.ndjson` | The child's fd 1. A regular file, so writes never block on a reader and never raise `SIGPIPE`. The full NDJSON control stream stays on disk, which is what makes an exact state replay possible. |
| `stderr.log` | The child's fd 2. Only its last 4 KB is ever read, as the error note for an unexpected exit. |
| `meta.json` | pid, process start time (to the microsecond), cwd, executable, model, effort, permission mode, title hint, start time and the prompts queued behind the running turn. |
| `answered.log` | One `can_use_tool` request id per line. A replay uses it to skip a permission prompt the previous notch app already answered. |

`POSIX_SPAWN_SETSID` matters as much as the FIFO: the notch app normally runs as a LaunchAgent, and
`launchctl kickstart -k` tears down the job's whole process group. A session that leads its own
session is not in that group.

`POSIX_SPAWN_CLOEXEC_DEFAULT` keeps the child from inheriting the bridge's listening sockets, which
is what `Foundation.Process` did implicitly. Without it a surviving session would hold port `17389`
and the fresh notch app could not bind it.

## 3. Launch Sequence

`AppDelegate.applicationDidFinishLaunching` calls
`ClaudeCodeRuntime.shared.reattachDetachedSessions()` before `ClaudeCodeMonitor.shared.start()`.
The pass runs off the main thread and, per persisted session:

1. **Alive** (`kill(pid, 0)` plus a start time matching `meta.json` to the microsecond): the FIFO is
   reopened, a `LiveProcessBox` is registered under the same `cc:<sessionId>` and the reader replays
   every byte already in `stdout.ndjson` with broadcasts suppressed, then tails the file live. The
   replay rebuilds the exact turn state: running or idle, streaming text, active subagents, queued
   prompts and an outstanding `can_use_tool` request, which can then be answered from the phone with
   its original `request_id` because the child is still blocked waiting for exactly that response.
2. **Gone**: the tail of `stdout.ndjson` is scanned for the terminal `result` frame.
   - A clean `result` means the turn finished while no notch app was watching. The chat is surfaced as
     completed with the transcript's own final reply, which delivers the completion push.
   - No `result`, or assistant frames after the last one, means the turn was cut off. The chat is
     still surfaced as completed, with the honest note
     `Stopped before it finished. The transcript holds everything it wrote.`
   - Either way the state directory is deleted, so the session can never come back as a ghost.

Identity is pid plus `p_starttime` from `sysctl(KERN_PROC_PID)`. Executable paths are deliberately
not compared: `~/.local/bin/claude` is a symlink to `claude.exe`, and `proc_pidpath` reports the
resolved file, which would reject a healthy session and wrongly close out a live run.

## 4. Honest Completions

`ClaudeCodeMonitor.resolvePhase` cannot see a transcript-only finish: without a Claude Desktop
record or a live runtime box it returns `nil`, which is exactly how the four replies went missing.
The reattach pass therefore records a reconciled completion (`chatId` to finished edge, plus an
optional note) in `UserDefaults`, and `resolvePhase` honours it ahead of every other rule. The entry
survives a second restart, is pruned after 24 hours, and is dropped the moment the chat is read
(`markCompletedAsSeen`), opened (`activateConversation`) or dismissed (`dismissChat`), so one cut-off
turn produces exactly one notification.

A session closed out this way stays in `ClaudeCodeRuntime.sessions` only until the idle reaper runs,
which is why the durable record lives in the monitor instead of the runtime.

## 5. Prompt Queue Durability

Prompts queued behind a running turn live in `meta.json` and are rewritten on every queue change.
A dispatch writes the frame to the FIFO **first** and rewrites `meta.json` second: a crash in that
window can duplicate a prompt, while the opposite order would silently lose one. On reattach the
restored queue is merged back once the replay finishes, and the first item is dispatched only if the
session is genuinely idle.

## 6. Deliberate Shutdown

`shutdown()` (idle reap after 15 minutes, effort recycle, explicit close) sends `SIGTERM` to the
negated pid first so the whole session group goes down, including MCP servers and subshells, then
deletes the state directory. Nothing in `applicationWillTerminate` touches sessions: that is the
entire point.

## 7. Verifying Without Touching The Running Notch App

`antigravity-hud/tools/session_supervisor_harness.swift` drives the real supervisor against a
disposable state root:

```sh
cd antigravity-hud
swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
  src/ClaudeSessionSupervisor.swift tools/session_supervisor_harness.swift \
  -o bin/agy-session-harness

export AGY_CLAUDE_SESSION_STATE_DIR="$PWD/bin/harness-state"
./bin/agy-session-harness spawn "Reply with the single word pong."   # parent exits immediately
./bin/agy-session-harness inspect                                    # pid, liveness, stdout bytes
./bin/agy-session-harness reattach "Now reply with the single word pang."
./bin/agy-session-harness stop
```

`ps -ax -o pid=,ppid=,pgid=,command=` shows the session with `ppid 1` and its own process group
after the harness exits, and both `stdout.ndjson` and the `~/.claude/projects` transcript keep
growing. `pgrep` and `pkill` return nothing at all from a sandboxed agent shell and fail open, so
every guard and check here uses `ps` with the bracket trick.

## 8. `make restart`

Detached sessions survive a restart, so the guard no longer blocks on them. It now refuses only when
`claude` processes are still direct children of the running notch app, which only happens with a binary
built before the supervisor landed. `FORCE=1` still overrides.

## 9. Not Done Yet

- **Partial-turn text on reattach.** The replay rebuilds structural state, but `streamingAssistantText`
  only refills from frames that arrive after the reattach. Text streamed while no notch app was running is
  in the transcript, not in the live card, so the chat shows the committed turns and then continues
  from the current frame. Rebuilding mid-turn partial text means replaying `content_block_delta`
  frames for the open block only, keyed off the last `message_start`.
- **Model and effort drift.** `meta.json` records the model, effort and permission mode, and a
  reattached box reuses them, but the notch app does not re-send `set_model` after adopting a session: the
  child already has the right flags from its own spawn, and a mismatch is only possible if the state
  file was edited by hand.
- **Unbounded `stdout.ndjson`.** The file holds the full `--include-partial-messages` stream for the
  session's whole life and is only removed when the session closes. A very long-running session can
  reach hundreds of megabytes. Rotation would need a replay that can start from a checkpoint instead
  of byte 0.
- **No cross-reboot recovery.** A reboot kills every session, and the state directories are then
  reconciled as dead on the next launch, which is correct but means a reboot still reports cut-off
  turns rather than resuming them.
- **Cloud bridge parity.** `cloud-hetzner/agy_linux_bridge.py` still spawns `claude` as a plain
  child of the Python bridge. The same FIFO plus append-only stdout layout applies there and is not
  implemented yet.
