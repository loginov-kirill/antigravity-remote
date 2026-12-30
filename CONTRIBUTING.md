# Contributing to Antigravity Remote

Thank you for your interest in contributing to **Antigravity Remote**!

## Engineering Principles

1. **100% Native Performance & Zero Idle CPU**:
   - Keep macOS HUD idle CPU `<0.1%` (`kqueue` file-descriptor watchers over polling loops; gate continuous SwiftUI animations behind visibility checks; avoid software-rasterized `AngularGradient` inside hidden `NSPanel` windows).
   - Keep iOS frame rates locked at 120Hz ProMotion (`LazyVStack` as the direct child of `ScrollView`, deterministic section-namespaced row IDs, and `-O` Release builds on physical devices).
2. **Zero Hardcoded Secrets or Personal Identifiers**:
   - Never commit auth tokens, Gist IDs, Apple `DEVELOPMENT_TEAM` IDs, LAN IP addresses, or personal file paths.
   - For local physical-device signing in Xcode, select your own Personal/Developer Team locally (do not commit `DEVELOPMENT_TEAM` changes to `project.pbxproj`).
3. **Non-Intrusive Antigravity Compatibility**:
   - Never open `~/.gemini/antigravity/conversation_summaries.db` in read-write mode; strictly use `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX` with `busy_timeout` retries.
   - Never merge or mutate `~/.gemini/config/config.json` sidecar `projectId` permissions on disk.

## Local Build Verification Before Opening a PR

```bash
# 0. Pure-logic Swift suite (transcript parsing, status derivation, TL;DR extraction, LWW sync).
#    Add a case in `antigravity-hud/tests/` for every regression you fix, naming the incident.
make test-swift

# 1. Build macOS HUD & Bridge Server
make mac

# 2. Build iOS App, Widgets & Share Extension (Simulator)
SIM_ID=$(xcrun simctl list devices available | grep -E "iPhone [0-9]+" | head -n 1 | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/')
xcodebuild -project antigravity-watch/AntigravityWatch.xcodeproj \
  -scheme AntigravityRemote \
  -destination "platform=iOS Simulator,id=$SIM_ID" \
  CODE_SIGNING_ALLOWED=NO build
```

## Auditing a Day of Agent Edits

Claude Code sessions and Antigravity chats edit this checkout at the same time,
often the same file inside the same hour. `make audit-day` answers the question
that follows a heavy day: did everything land, and did a parallel session
overwrite or swallow somebody else's work.

```bash
make audit-day                      # today
make audit-day DAY=2026-12-30       # a named local day
make audit-day AUDIT_ARGS=--json    # machine readable, for a scheduled run
```

The report has three sections. First, edits whose new text is no longer in the
working tree and never appeared in any of the day's commits, named with the
session, the time, the file and the missing fragment. Second, files both
families touched inside the same window (`--window-minutes`, 30 by default).
Third, commits that carry content a different session authored, which is the
`git add -A` swallow case, matched by lining each session's authored fragments
up against what the commit introduced. The exit code is `0` when the day is
clean and non-zero when something needs a look, so it can be scheduled. Call
`python3 scripts/agy_edit_audit.py --day ...` directly if you want that exact
code, since `make` turns any non-zero recipe into its own error 2.

Two things to know when reading the output. Most edits in this repo are made by
a `python3 - <<'PY'` heredoc inside a Bash call rather than by the Edit or Write
tools, so `scripts/agy_edit_audit.py` parses those heredoc bodies with `ast` and
recovers the `str.replace` pairs and whole-file writes from the syntax tree. An
audit that only read Edit and Write would see about a sixth of a busy day. And
edits made inside an agent worktree are counted and then skipped, because they
belong to another branch's tree and cannot be checked against this one.

Every store the audit reads is opened read only: the transcripts under
`~/.claude/projects/`, and `~/.gemini/antigravity/conversation_summaries.db`
plus the per chat step stores. Those are WAL databases and are opened with the
`mode=ro` URI, because `sqlite3 -readonly` cannot open them at all. The audit
never writes anything under either agent home.
