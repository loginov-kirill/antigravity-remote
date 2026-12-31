#!/bin/bash
# Cut a release of Agentwhistle in one command, instead of hand-editing
# seven Info.plist files and a pbxproj and hoping they agree.
#
#   ./scripts/agy-release.sh 1.1.0            dry run, prints the full diff
#   CONFIRM=1 ./scripts/agy-release.sh 1.1.0  writes the files
#
# What it touches, and nothing else:
#   antigravity-watch/AntigravityWatch.xcodeproj/project.pbxproj
#       MARKETING_VERSION and CURRENT_PROJECT_VERSION in both project-level
#       build configurations. Every one of the six iOS and watchOS targets
#       inherits from there, which is why the targets have no copies of their
#       own and must not grow any.
#   antigravity-watch/{AntigravityRemote,AntigravityWidgets,AntigravityShare,
#                      AntigravitySafari,AntigravityWatch,
#                      AntigravityWatchWidgets}/Info.plist
#       CFBundleShortVersionString, which is a literal in each file.
#       CFBundleVersion is $(CURRENT_PROJECT_VERSION) and is deliberately left
#       alone: the pbxproj is the single source of the build number.
#   antigravity-hud/Info.plist
#       Both keys are literals. The HUD is built by swiftc from a plain
#       Makefile, so no build setting reaches it.
#   CHANGELOG.md
#       The Unreleased section becomes a dated release section, a fresh empty
#       Unreleased scaffold goes on top, and the compare links are rewritten.
#
# Guard rails, because a half-applied version bump is worse than none:
#   - refuses on a dirty tree, so the diff it prints is the only change
#   - refuses when the existing versions already disagree across targets, and
#     prints the disagreement instead of papering over it. ALLOW_INCONSISTENT=1
#     realigns everything onto the new version on purpose.
#   - refuses when the Unreleased section is empty, since there is nothing to
#     release
#   - never tags, never pushes, never touches GitHub. It prints the commands.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

# The name people read. tests/test_product_name.py keeps it equal to the apps.
PRODUCT_NAME="Agentwhistle"
PBXPROJ="antigravity-watch/AntigravityWatch.xcodeproj/project.pbxproj"
HUD_PLIST="antigravity-hud/Info.plist"
CHANGELOG="CHANGELOG.md"
REPO_URL="https://github.com/loginov-kirill/antigravity-remote"
# What a freshly emptied Unreleased section says, and therefore what still
# counts as "nobody has written down what shipped yet".
UNRELEASED_PLACEHOLDER="Nothing yet."

# Every Info.plist whose CFBundleShortVersionString is a literal and whose
# CFBundleVersion comes from $(CURRENT_PROJECT_VERSION).
XCODE_PLISTS=(
  "antigravity-watch/AntigravityRemote/Info.plist"
  "antigravity-watch/AntigravityWidgets/Info.plist"
  "antigravity-watch/AntigravityShare/Info.plist"
  "antigravity-watch/AntigravitySafari/Info.plist"
  "antigravity-watch/AntigravityWatch/Info.plist"
  "antigravity-watch/AntigravityWatchWidgets/Info.plist"
)

CONFIRM="${CONFIRM:-0}"
ALLOW_INCONSISTENT="${ALLOW_INCONSISTENT:-0}"
VERSION="${1:-${VERSION:-}}"
BUILD="${BUILD:-}"
RELEASE_DATE="${RELEASE_DATE:-$(date -u '+%Y-%m-%d')}"

log()  { printf '%s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
rule() { printf -- '---------------------------------------------------------------\n'; }

STAGE=""
cleanup() { [ -n "$STAGE" ] && rm -rf "$STAGE"; }
trap cleanup EXIT

# ------------------------------------------------------------------ plist I/O

# The plists are hand-maintained XML with a fixed four-space shape. PlistBuddy
# would rewrite the whole file and bury the real change in reformatting noise,
# so read and write the one <string> that follows the wanted <key>.
plist_get() {
  local file="$1" key="$2"
  awk -v key="$key" '
    want == 1 {
      if (match($0, /<string>[^<]*<\/string>/)) {
        s = substr($0, RSTART, RLENGTH)
        gsub(/<\/?string>/, "", s)
        print s
        exit
      }
      want = 0
    }
    index($0, "<key>" key "</key>") { want = 1 }
  ' "$file"
}

plist_set() {
  local file="$1" key="$2" value="$3" out="$4"
  awk -v key="$key" -v value="$value" '
    want == 1 {
      sub(/<string>[^<]*<\/string>/, "<string>" value "</string>")
      want = 0
    }
    index($0, "<key>" key "</key>") { want = 1 }
    { print }
  ' "$file" > "$out"
}

# 1.0 and 1.0.0 are the same marketing version. Compare them as such, so the
# consistency guard reports real drift and not a missing trailing zero.
normalize_version() {
  local v="$1" a b c
  IFS=. read -r a b c <<< "$v"
  printf '%s.%s.%s' "${a:-0}" "${b:-0}" "${c:-0}"
}

# --------------------------------------------------------------- preflight

[ -n "$VERSION" ] || die "no version given. Usage: ./scripts/agy-release.sh 1.1.0  (or make release VERSION=1.1.0)"

case "$VERSION" in
  v*) die "drop the leading v: pass 1.1.0, not $VERSION. The tag gets the v." ;;
esac
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
  || die "version must be MAJOR.MINOR.PATCH, got '$VERSION'"

for f in "$PBXPROJ" "$HUD_PLIST" "$CHANGELOG" "${XCODE_PLISTS[@]}"; do
  [ -f "$f" ] || die "missing $f. Run this from a full checkout."
done

if [ -n "$(git status --porcelain)" ]; then
  log "Uncommitted changes in the tree:"
  git status --short >&2
  die "refusing to run on a dirty tree. Commit or set aside your work first, so the diff below is the only thing this script changed."
fi

# ------------------------------------------------------- current version audit

# marketing_<label> and build_<label>, printed as a table and then checked.
audit_labels=()
audit_marketing=()
audit_build=()

record() { audit_labels+=("$1"); audit_marketing+=("$2"); audit_build+=("$3"); }

pbx_marketing="$(grep -E '^[[:space:]]*MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*= *([^;]*);.*/\1/' | sort -u)"
pbx_build="$(grep -E '^[[:space:]]*CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed -E 's/.*= *([^;]*);.*/\1/' | sort -u)"
pbx_marketing_count="$(grep -cE '^[[:space:]]*MARKETING_VERSION = ' "$PBXPROJ")"
pbx_build_count="$(grep -cE '^[[:space:]]*CURRENT_PROJECT_VERSION = ' "$PBXPROJ")"

[ "$pbx_marketing_count" -gt 0 ] || die "no MARKETING_VERSION in $PBXPROJ"
[ "$pbx_build_count" -gt 0 ] || die "no CURRENT_PROJECT_VERSION in $PBXPROJ"
[ "$(printf '%s\n' "$pbx_marketing" | wc -l)" -eq 1 ] \
  || die "$PBXPROJ carries more than one MARKETING_VERSION value: $(printf '%s ' $pbx_marketing)"
[ "$(printf '%s\n' "$pbx_build" | wc -l)" -eq 1 ] \
  || die "$PBXPROJ carries more than one CURRENT_PROJECT_VERSION value: $(printf '%s ' $pbx_build)"

record "xcodeproj (all 5 targets inherit)" "$pbx_marketing" "$pbx_build"

for plist in "${XCODE_PLISTS[@]}"; do
  short="$(plist_get "$plist" CFBundleShortVersionString)"
  bundle="$(plist_get "$plist" CFBundleVersion)"
  [ -n "$short" ] || die "no CFBundleShortVersionString in $plist"
  if [ "$bundle" != '$(CURRENT_PROJECT_VERSION)' ]; then
    die "$plist hardcodes CFBundleVersion as '$bundle'. It must stay \$(CURRENT_PROJECT_VERSION) so the pbxproj owns the build number. Fix that by hand first."
  fi
  record "$(basename "$(dirname "$plist")")/Info.plist" "$short" "inherited"
done

hud_short="$(plist_get "$HUD_PLIST" CFBundleShortVersionString)"
hud_build="$(plist_get "$HUD_PLIST" CFBundleVersion)"
[ -n "$hud_short" ] || die "no CFBundleShortVersionString in $HUD_PLIST"
[ -n "$hud_build" ] || die "no CFBundleVersion in $HUD_PLIST"
record "antigravity-hud/Info.plist" "$hud_short" "$hud_build"

log ""
log "Current versions in the tree"
rule >&2
printf '  %-38s %-10s %s\n' "LOCATION" "VERSION" "BUILD" >&2
for i in "${!audit_labels[@]}"; do
  printf '  %-38s %-10s %s\n' "${audit_labels[$i]}" "${audit_marketing[$i]}" "${audit_build[$i]}" >&2
done
rule >&2

# Consistency check. Kept as a newline-joined string and a scalar counter rather
# than an array, because bash 3.2 on stock macOS trips over an empty array under
# `set -u`.
problems=""
problem_count=0
note_problem() { problems="${problems}  - $1"$'\n'; problem_count=$((problem_count + 1)); }

canon_marketing="$(normalize_version "$pbx_marketing")"
for i in "${!audit_labels[@]}"; do
  got="$(normalize_version "${audit_marketing[$i]}")"
  if [ "$got" != "$canon_marketing" ]; then
    note_problem "${audit_labels[$i]} is at version ${audit_marketing[$i]}, the Xcode project is at $pbx_marketing"
  fi
done
if [ "$hud_build" != "$pbx_build" ]; then
  note_problem "antigravity-hud/Info.plist is at build $hud_build, the Xcode project is at build $pbx_build"
fi

if [ "$problem_count" -gt 0 ]; then
  log "The versions already disagree across targets:"
  printf '%s' "$problems" >&2
  log ""
  if [ "$ALLOW_INCONSISTENT" != "1" ]; then
    log "A release bump on top of this would silently hide the drift instead of fixing it."
    log "Either correct the odd one out by hand and rerun, or rerun with"
    log "  ALLOW_INCONSISTENT=1 ./scripts/agy-release.sh $VERSION"
    log "to pull every location onto $VERSION on purpose."
    exit 1
  fi
  log "ALLOW_INCONSISTENT=1: realigning every location onto $VERSION."
  log ""
  RERUN_PREFIX="ALLOW_INCONSISTENT=1 "
fi
RERUN_PREFIX="${RERUN_PREFIX:-}"

# ----------------------------------------------------------- new build number

if [ -z "$BUILD" ]; then
  highest="$pbx_build"
  printf '%s' "$hud_build" | grep -Eq '^[0-9]+$' && [ "$hud_build" -gt "$highest" ] 2>/dev/null && highest="$hud_build"
  printf '%s' "$highest" | grep -Eq '^[0-9]+$' \
    || die "cannot derive the next build number from '$highest'. Pass BUILD=<n> explicitly."
  BUILD=$((highest + 1))
fi
printf '%s' "$BUILD" | grep -Eq '^[0-9]+$' || die "BUILD must be a whole number, got '$BUILD'"

log "Releasing version $VERSION, build $BUILD, dated $RELEASE_DATE"
log ""

# ---------------------------------------------------------------- changelog

grep -q '^## \[Unreleased\]' "$CHANGELOG" || die "$CHANGELOG has no '## [Unreleased]' heading to promote."

# Blank lines and the placeholder this script itself leaves behind after a
# release both count as empty. Without the placeholder clause the very next
# release would happily ship a section reading only "Nothing yet."
unreleased_body="$(awk '
  /^## \[Unreleased\]/ { inside = 1; next }
  /^## / && inside { exit }
  inside { print }
' "$CHANGELOG" | sed -e '/^[[:space:]]*$/d' -e "/^$UNRELEASED_PLACEHOLDER\$/d")"

if [ -z "$unreleased_body" ]; then
  die "the Unreleased section in $CHANGELOG is empty. Write what shipped before cutting $VERSION."
fi

previous_version="$(grep -oE '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' "$CHANGELOG" | head -1 | tr -d '#[] ')"

# ------------------------------------------------------------------- staging

STAGE="$(mktemp -d -t agyrelease)" || die "cannot create a staging directory"

stage_file() {
  local rel="$1"
  mkdir -p "$STAGE/$(dirname "$rel")"
  printf '%s' "$STAGE/$rel"
}

# pbxproj: both project-level configurations, in place, nothing else.
pbx_out="$(stage_file "$PBXPROJ")"
sed -E \
  -e "s/^([[:space:]]*MARKETING_VERSION = )[^;]*;/\1${VERSION};/" \
  -e "s/^([[:space:]]*CURRENT_PROJECT_VERSION = )[^;]*;/\1${BUILD};/" \
  "$PBXPROJ" > "$pbx_out"

for plist in "${XCODE_PLISTS[@]}"; do
  out="$(stage_file "$plist")"
  plist_set "$plist" CFBundleShortVersionString "$VERSION" "$out"
done

hud_out="$(stage_file "$HUD_PLIST")"
hud_tmp="$STAGE/hud.step1"
plist_set "$HUD_PLIST" CFBundleShortVersionString "$VERSION" "$hud_tmp"
plist_set "$hud_tmp" CFBundleVersion "$BUILD" "$hud_out"
rm -f "$hud_tmp"

# CHANGELOG: promote Unreleased into a dated section, leave a fresh scaffold,
# rewrite the compare links at the bottom.
changelog_out="$(stage_file "$CHANGELOG")"
awk -v version="$VERSION" -v date="$RELEASE_DATE" -v prev="$previous_version" \
    -v url="$REPO_URL" -v placeholder="$UNRELEASED_PLACEHOLDER" '
  /^## \[Unreleased\]/ {
    print "## [Unreleased]"
    print ""
    print placeholder
    print ""
    print "## [" version "] - " date
    promoted = 1
    next
  }
  /^\[Unreleased\]:/ {
    print "[Unreleased]: " url "/compare/v" version "...HEAD"
    print "[" version "]: " url "/compare/v" prev "...v" version
    next
  }
  { print }
' "$CHANGELOG" > "$changelog_out"

grep -q "^## \[$VERSION\] - $RELEASE_DATE" "$changelog_out" \
  || die "could not promote the Unreleased section. Check the $CHANGELOG headings."
grep -q "^\[Unreleased\]: $REPO_URL/compare/v$VERSION\.\.\.HEAD" "$changelog_out" \
  || die "could not rewrite the [Unreleased] compare link. Check the link block at the bottom of $CHANGELOG."

# ---------------------------------------------------------------------- diff

changed=""
changed_count=0
log "Files this release would change"
rule >&2
for rel in "$PBXPROJ" "${XCODE_PLISTS[@]}" "$HUD_PLIST" "$CHANGELOG"; do
  if ! diff -q "$rel" "$STAGE/$rel" >/dev/null 2>&1; then
    changed="${changed}${rel}"$'\n'
    changed_count=$((changed_count + 1))
    diff -u --label "a/$rel" --label "b/$rel" "$rel" "$STAGE/$rel"
  fi
done
rule >&2

if [ "$changed_count" -eq 0 ]; then
  die "nothing to change. The tree is already at $VERSION build $BUILD."
fi

log ""
log "$changed_count file(s) would change."

# --------------------------------------------------------------------- apply

if [ "$CONFIRM" != "1" ]; then
  log ""
  log "Dry run. Nothing was written."
  log "Rerun with CONFIRM=1 to apply:"
  log "  ${RERUN_PREFIX}CONFIRM=1 ./scripts/agy-release.sh $VERSION"
  exit 0
fi

printf '%s' "$changed" | while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  cp "$STAGE/$rel" "$rel" || exit 1
  log "wrote $rel"
done || die "failed to write one of the version files. The tree is now half-bumped: run 'git checkout --' on the files above and start over."

log ""
log "Version $VERSION build $BUILD is applied to the working tree, uncommitted."
log ""
log "Next, in order:"
rule >&2
cat >&2 <<EOF
  1. Make sure CI is green on main before tagging. A tag that points at a red
     commit is a release people cannot build.
       gh run list --branch main --limit 5

  2. Review and commit the bump.
       git add $PBXPROJ ${XCODE_PLISTS[*]} $HUD_PLIST $CHANGELOG
       git commit -m "chore(release): $VERSION (build $BUILD)"

  3. Tag and push.
       git tag -a v$VERSION -m "$PRODUCT_NAME $VERSION"
       git push origin main
       git push origin v$VERSION

  4. Publish the GitHub release from the changelog section.
       awk '/^## \[$VERSION\]/{f=1;next} /^## /{f=0} f' CHANGELOG.md > /tmp/agy-release-notes.md
       gh release create v$VERSION --title "$PRODUCT_NAME $VERSION" --notes-file /tmp/agy-release-notes.md
EOF
rule >&2
