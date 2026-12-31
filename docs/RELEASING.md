# Releasing Agentwhistle

Versions live in eight places across two build systems: the Xcode project that
builds the iPhone app, its three extensions and the watch app, and a plain
`swiftc` Makefile that builds the macOS notch app. Bumping them by hand is how the
tree ended up with the notch app stuck at build 1 while the phone was on build 22.
`scripts/agy-release.sh` is the one command that moves all of them together.

## Where a version actually lives

| File | Keys | Who reads it |
| --- | --- | --- |
| `antigravity-watch/AntigravityWatch.xcodeproj/project.pbxproj` | `MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` | All five iOS and watchOS targets inherit from the two project-level configurations |
| `antigravity-watch/AntigravityRemote/Info.plist` | `CFBundleShortVersionString` | iPhone app |
| `antigravity-watch/AntigravityWidgets/Info.plist` | `CFBundleShortVersionString` | Widgets and Live Activities |
| `antigravity-watch/AntigravityShare/Info.plist` | `CFBundleShortVersionString` | Share extension |
| `antigravity-watch/AntigravitySafari/Info.plist` | `CFBundleShortVersionString` | Safari page editor |
| `antigravity-watch/AntigravityWatch/Info.plist` | `CFBundleShortVersionString` | Watch app |
| `antigravity-watch/AntigravityWatchWidgets/Info.plist` | `CFBundleShortVersionString` | Watch complications |
| `antigravity-hud/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` | macOS notch app, built outside Xcode |
| `CHANGELOG.md` | `## [Unreleased]` | Humans, and the GitHub release body |

`CFBundleVersion` in the five Xcode plists is `$(CURRENT_PROJECT_VERSION)` and
has to stay that way. The pbxproj owns the build number for everything Xcode
builds. The notch app plist carries its own literal copy because no build setting
reaches a `swiftc` invocation, and the script keeps the two in step.

## The sequence

### 1. Write the changelog entry first

Everything that landed since the last tag belongs under `## [Unreleased]` in
`CHANGELOG.md`, grouped by area (iPhone, Apple Watch, macOS HUD, cloud bridge,
tooling and docs). The script refuses to cut a release when that section is
empty, because an empty section means nobody wrote down what shipped.

### 2. Get CI green on `main`

```bash
gh run list --branch main --limit 5
```

Both workflows have to be green for the commit you are about to tag:

- **Tests** (`ci.yml`), on `ubuntu-latest`, on every push: the Python suites
  (`make test-python` locally) and the web cockpit's typecheck, tests and build
  (`make pod-test` and `make pod-build`).
- **Build macOS & iOS Targets** (`apple.yml`), on `macos-15`, only when Swift
  code, its workflow or the cockpit's Mac shell changed: the Swift logic tests,
  the notch app, the iOS app with its extensions, and the watch app. If the last
  commits touched only docs or the cockpit, the newest run belongs to an older
  commit. Start one for the exact commit with `gh workflow run apple.yml`.

A local green build does not prove the macOS jobs are green: the hosted runners
carry an older Swift toolchain than a current Mac, so type-inference and
concurrency diagnostics that pass locally can still fail there. Always read the
run, never assume it.

### 3. Dry run the bump

```bash
make release VERSION=1.1.0
```

That prints the current version of every location as a table, then a unified
diff of every file it would change, and writes nothing. Read the diff. It is
the whole change.

Two refusals are deliberate:

- **Dirty tree.** The printed diff is only trustworthy when it is the only
  change in the tree. Commit or set your work aside and rerun.
- **Versions already disagree.** The script prints which location is the odd
  one out and stops. Fix the outlier in its own commit and rerun, or, when the
  drift is historical and you mean to pull everything onto the new version at
  once, rerun with `ALLOW_INCONSISTENT=1 make release VERSION=1.1.0`.

The new build number defaults to the highest build found anywhere plus one.
Override it with `BUILD=30` when you need to.

### 4. Apply, commit, tag

```bash
make release VERSION=1.1.0 CONFIRM=1
```

The script writes the files and prints the exact commit, tag, push and
`gh release create` commands, with the release notes carved out of the new
changelog section. It never tags, pushes or publishes on its own.

Tag only a commit whose CI run is green. The tag is `v1.1.0`, the changelog
heading is `1.1.0`.

## Getting the build onto the phone

A tag is not a shipped build. `docs/PHONE_BUILD_DELIVERY.md` covers the three
transports that carry the signed `AntigravityRemote` build to a physical
iPhone, and the release flow lines up with them like this:

1. `make release VERSION=1.1.0 CONFIRM=1`, commit, tag.
2. `make phone-status` to see which transport is live. Tier 1 is the USB cable
   and always works. Tier 2 is Wi-Fi, which needs Xcode's **Connect via
   network** ticked once while wired, and the phone awake and unlocked. Tier 3
   is an over-the-air install over Tailscale HTTPS, the only tier that reaches
   the phone from another network.
3. `make phone-ship` builds Release, pins the `.app` under
   `antigravity-watch/build/phone-pins/<utc>-v<version>-b<build>/`, and installs
   over whichever of tiers 1 and 2 is alive, otherwise waits for the phone.
   `make phone-ota` serves tier 3 from the Mac itself.

Pinning matters at release time specifically. Every session in the checkout
builds into the same DerivedData folder, so a deferred install would otherwise
ship whatever landed there afterwards under the release's build number. The pin
records the version, the build number, the git HEAD and whether the tree was
dirty, which is exactly the receipt you want to be able to show for a tagged
build. Ship from a pin whose `PIN.txt` says `dirty: no` and whose HEAD is the
tagged commit.

The macOS notch app has no equivalent tier list. `make install-mac` copies the built
bundle into `/Applications`. Restarting it is a separate, deliberate step,
because phone-started agent sessions are its child processes.
