# Agentwhistle on your Mac

A small native shell around the Agentwhistle web app. It shows the page that the daemon serves in a
window, starts the daemon when none is running, and adds a menu bar item and notifications.
Plain Swift sources compiled with `swiftc`. No Xcode project, no Electron.

## Build and run

```bash
cd apps/desktop
make app      # build/Agentwhistle.app, optimised, arm64, ad hoc signed
make run      # build and open it
make debug    # same as app, with debug info and the web inspector enabled
make test     # unit tests of everything that needs no window
make clean
```

Needs macOS 14 or later and the Xcode command line tools. A universal binary is
`make app ARCHS="arm64 x86_64"`.

`make app` writes the path of this checkout into the built bundle (`PodRepoRoot` in its
Info.plist), so the app can start the daemon from it. The bundle is build output and is not
committed. Build it again after moving the checkout.

## What it does

- Pings the daemon on `127.0.0.1`. When nothing answers it starts one through your login shell,
  in the repository root, and shows "Starting Agentwhistle" until it answers. A daemon the app started is
  stopped when the app quits. A daemon that was already running is left alone, and a second one
  is never started.
- Reads the pairing token from `token.json` in the data directory and loads the paired page.
  Without a readable token it shows an error with a Retry button and loads nothing.
- Stays paired. Anything that goes wrong after a good start, a daemon that exited, a page that
  would not load, a Mac that woke up to a dead port, is retried by itself with a growing delay
  and after every wake, so the window finds its way back without the Retry button.
- Keeps navigation inside the daemon. Other links open in the default browser, and pop-ups
  are refused.
- Closing the window hides it. The Dock icon and "Open Agentwhistle" in the menu bar bring it back.
- The menu bar item shows how many sessions are waiting, lists waiting, failed and finished
  sessions, and can copy the pairing link for a phone.
- The status widget counts what every session is doing, above the Dock or in the menu bar band.
  Hovering over it unfolds the list of them.
- Notifications tell you when a session starts waiting, finishes or fails while you are not
  looking at the window. They follow the notification settings of the daemon.

## The status widget

A small strip that docks to an edge of the screen: in the middle just above the Dock to begin
with, or in the menu bar band, where it goes next to the notch on a laptop and in the middle of
the menu bar on a display without one. It counts running, waiting and finished sessions, and adds
a fourth counter while something has failed. Dimmed counters mean the daemon is not answering.

- Resting the pointer on it unfolds a list beside it, under a strip in the menu bar and above one
  at the bottom: one group per status, the newest session first, with the project, the title and
  what the agent is doing or asking for. Clicking a row opens that session in the window.
- Clicking a counter opens the first session behind it, and clicking it again walks through the
  rest. Clicking the Agentwhistle mark on the left opens the window.
- Dragging the mark moves the strip along the band, onto another display as well. The place is
  remembered.
- A right click opens its menu: open Agentwhistle, the edge to dock to, keep the list open, put the widget
  back where it started, copy the pairing link, hide the widget, quit. Each edge remembers the
  place the strip was given on it.
- "Status Widget" in the View menu and "Status widget" in the menu bar menu turn it on and off.
  It stays out of sight while another window covers a whole screen.

Its settings live in the user defaults of the app (`PodHudVisible`, `PodHudPinned`, `PodHudEdge`,
`PodHudCenterX`, `PodHudBottomCenterX`).

## Options

Arguments win over environment variables, which win over the defaults.

| Argument | Environment | Default |
| --- | --- | --- |
| `--port <n>` | `POD_PORT` | 7717 |
| `--home <dir>` | `POD_HOME` | `~/.agent-pod` |
| `--repo <dir>` | `POD_REPO` | the checkout the app was built in |
| `--log-dir <dir>` | `POD_DESKTOP_LOG_DIR` | `~/Library/Logs/Pod` |

`--hidden` starts in the menu bar without showing the window, `--session <id>` shows a session
once the page is ready, and `--self-test` checks the connection without opening anything:

```bash
POD_PORT=7811 POD_HOME=/path/to/test-home build/Agentwhistle.app/Contents/MacOS/Pod --self-test
```

It prints one line per step and exits 0 when the daemon answers, the token is readable and
`/api/state` accepts it. With `--spawn` it also starts and stops a daemon. To pass options to
the app bundle: `open build/Agentwhistle.app --args --port 7811 --home /path/to/test-home`.

## Links

`agentpod://session/<id>` shows a session in the window, and starts the app when it is not running.
The id is the Agentwhistle session id: letters, digits, `_` and `-`, up to 100 characters. Any other address
is ignored. The Mac notch app uses these links to open Claude Code chats here.

## Logs

The app logs to the unified log (`log show --last 5m --predicate 'subsystem == "dev.pod.desktop"'`)
and to standard output. The output of a daemon the app started goes to `daemon.log` in the log
folder. The token and the paired address are never logged.

About a second after launch the app logs where the widget ended up, as a line that starts with
`Status widget:`, with its frame and the height of the menu bar band it had to fit into.

A failure inside the page (a script error, a file that did not load, a blocked request) is written to
the same log as a line that starts with `Page:`. About a second after each load the app also logs one
`Page loaded (...)` line with what it found: the desktop class, the title bar inset, and whether the
page took the pairing token and exposed its session hook.

## What the web app provides

- `window.__pod.selectSession(id)`: called when a session is picked in the menu bar or a
  notification is clicked. The app retries for a few seconds while the page is still loading.
- The page gets the class `pod-desktop` on `<html>` before its own scripts run, plus
  `pod-fullscreen` while the window is in full screen. `--titlebar-inset` is the height of the
  strip that the title bar covers (0px in full screen), and `--traffic-light-inset` is the width
  that the window buttons take on the left.
- The page marks its own drag handles: any element with the class `drag-region` or the attribute
  `data-pod-drag` moves the window, and a double click on it zooms. Buttons, links and fields
  inside a handle keep working, and `no-drag` / `data-pod-no-drag` excludes any other child.
  The web app's top bars are such handles.
- The window buttons are centered in a 44px top bar. `--traffic-light-inset` is the room they
  need on the left, and it is 0px in full screen.
- `window.__podDesktop` is `{ platform: 'macos', version }`, and the user agent ends with
  `PodDesktop/<version>`.
- The page is loaded as `/#token=<token>`. The web app is expected to store the token and
  remove it from the address.
