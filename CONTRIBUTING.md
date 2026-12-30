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
