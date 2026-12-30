#!/bin/bash
# Register (or re-register) the GitHub webhook that makes a red main build reach
# the phone through the cloud hub at https://agy.solotounicorn.com/webhooks/github.
#
#   --check     print the live hook of every configured repo, change nothing
#   --dry-run   print the exact API calls that --apply would make
#   --apply     create the hook where it is missing, update it where it drifted
#
# The shared HMAC secret is never written into this file. It comes from
# GITHUB_WEBHOOK_SECRET in the environment, or from the macOS vault
# (`agy-vault run --scope <scope>`), and it is handed to `gh` on stdin so it
# never shows up in a process list, a log line, or this script's output.
#
# The same secret has to sit in /etc/antigravity-cloud/cloud.env on the cloud
# server, otherwise the hub falls back to its shared bearer token and GitHub's
# signed deliveries get a 401.

set -uo pipefail

HOOK_URL="${AGY_CI_HOOK_URL:-https://agy.solotounicorn.com/webhooks/github}"
VAULT_SCOPE="${AGY_CI_VAULT_SCOPE:-antigravity-remote}"
VAULT_BIN="${AGY_VAULT_BIN:-$HOME/.local/bin/agy-vault}"
SECRET_KEY="GITHUB_WEBHOOK_SECRET"

# `workflow_job` deliveries let the hub tell a real red build from a run that
# only died because the hosted runner pool never handed out a machine, without
# calling back into the GitHub API on the webhook request path.
HOOK_EVENTS="workflow_run workflow_job"

DEFAULT_REPOS="loginov-kirill/antigravity-remote loginov-kirill/lifelog loginov-kirill/vocaai loginov-kirill/system-design-mastery"

MODE=""
REPOS_ARG=""
# Kept because the parsing loop below consumes "$@", and the vault re-exec
# further down has to hand this script its original arguments again.
ORIGINAL_ARGS=("$@")

log()  { printf '%s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'USAGE'

Options:
  --check              Read-only: print each repo's current hook state.
  --dry-run            Print the exact gh api calls, send nothing.
  --apply              Create or update the hooks.
  --repos "a/b c/d"    Override the repository list (also AGY_CI_ALERT_REPOS).
  --help               This text.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check)   MODE="check" ;;
    --dry-run) MODE="dry-run" ;;
    --apply)   MODE="apply" ;;
    --repos)   shift; REPOS_ARG="${1:-}" ;;
    --help|-h) usage; exit 0 ;;
    *)         die "Unknown argument: $1 (try --help)" ;;
  esac
  shift
done

[ -n "$MODE" ] || { usage; exit 2; }

REPOS="${REPOS_ARG:-${AGY_CI_ALERT_REPOS:-$DEFAULT_REPOS}}"
REPOS="${REPOS//,/ }"
[ -n "${REPOS// /}" ] || die "No repositories configured."

command -v gh >/dev/null 2>&1 || die "The gh CLI is required. brew install gh"
command -v python3 >/dev/null 2>&1 || die "python3 is required."
gh auth status >/dev/null 2>&1 || die "gh is not authenticated. Run: gh auth login"

# ------------------------------------------------------------------- secret
# Pull the secret into this process only. If it is not in the environment, hand
# the whole script to the vault runner, which injects it in RAM and redacts it
# from stdout, then exits with the child's status.
if [ -z "${GITHUB_WEBHOOK_SECRET:-}" ] && [ -z "${AGY_CI_VAULT_REENTRY:-}" ] && [ -x "$VAULT_BIN" ]; then
  if "$VAULT_BIN" check "$VAULT_SCOPE" "$SECRET_KEY" >/dev/null 2>&1; then
    log "Loading $SECRET_KEY from the vault scope '$VAULT_SCOPE'."
    export AGY_CI_VAULT_REENTRY=1
    exec "$VAULT_BIN" run --scope "$VAULT_SCOPE" -- "$0" "${ORIGINAL_ARGS[@]}"
  fi
fi

SECRET_PRESENT="no"
if [ -n "${GITHUB_WEBHOOK_SECRET:-}" ]; then
  SECRET_PRESENT="yes"
fi

if [ "$SECRET_PRESENT" = "no" ] && [ "$MODE" != "check" ]; then
  cat >&2 <<EOF
ERROR: $SECRET_KEY is not set, refusing to touch any webhook.

Give it to this script one of these two ways:

  1. Store it once in the vault, then rerun:
       openssl rand -hex 32 | $VAULT_BIN set $VAULT_SCOPE $SECRET_KEY --stdin
  2. Or export it for this shell only:
       read -rs GITHUB_WEBHOOK_SECRET && export GITHUB_WEBHOOK_SECRET

The very same value has to be in /etc/antigravity-cloud/cloud.env on the cloud
server as $SECRET_KEY, or GitHub's signed deliveries will be rejected.
EOF
  exit 2
fi

# --------------------------------------------------------------------- state

# Prints "hook_id|active|content_type|insecure_ssl|events" for the hook pointing
# at HOOK_URL, or an empty line when the repo has no such hook.
find_hook() {
  local repo="$1" hooks
  hooks="$(gh api "repos/$repo/hooks" --paginate 2>/dev/null)" || return 1
  HOOK_URL="$HOOK_URL" python3 - "$hooks" <<'PY'
import json
import os
import sys

want = os.environ["HOOK_URL"].split("?")[0].rstrip("/")
try:
    hooks = json.loads(sys.argv[1] or "[]")
except json.JSONDecodeError:
    hooks = []
for hook in hooks if isinstance(hooks, list) else []:
    cfg = hook.get("config") or {}
    url = str(cfg.get("url") or "").split("?")[0].rstrip("/")
    if url != want:
        continue
    print(
        "|".join(
            [
                str(hook.get("id") or ""),
                "true" if hook.get("active") else "false",
                str(cfg.get("content_type") or ""),
                str(cfg.get("insecure_ssl") or "0"),
                ",".join(sorted(hook.get("events") or [])),
                "yes" if str(cfg.get("secret") or "") else "no",
            ]
        )
    )
    break
PY
}

# Prints the last delivery of a hook as "status_code result delivered_at".
last_delivery() {
  local repo="$1" hook_id="$2" raw
  raw="$(gh api "repos/$repo/hooks/$hook_id/deliveries?per_page=1" 2>/dev/null)" || return 0
  python3 - "$raw" <<'PY'
import json
import sys

try:
    rows = json.loads(sys.argv[1] or "[]")
except json.JSONDecodeError:
    rows = []
if not rows:
    print("no deliveries yet")
else:
    d = rows[0]
    print(f"{d.get('event')} {d.get('status_code')} {d.get('status')} at {d.get('delivered_at')}")
PY
}

# Builds the hook request body on stdout, reading the secret from the
# environment so it never becomes a command line argument.
#   hook_body real POST      -> the body that actually goes to GitHub, on stdin
#   hook_body redacted PATCH -> the same body with a placeholder, safe to print
hook_body() {
  local secret_mode="$1" method="${2:-POST}"
  HOOK_URL="$HOOK_URL" HOOK_EVENTS="$HOOK_EVENTS" SECRET_MODE="$secret_mode" METHOD="$method" python3 <<'PY'
import json
import os

config = {
    "url": os.environ["HOOK_URL"],
    "content_type": "json",
    "insecure_ssl": "0",
}
if os.environ.get("SECRET_MODE") == "real":
    config["secret"] = os.environ.get("GITHUB_WEBHOOK_SECRET", "")
else:
    config["secret"] = "<from the vault, never printed>"
body = {
    "active": True,
    "events": os.environ["HOOK_EVENTS"].split(),
    "config": config,
}
if os.environ.get("METHOD") == "POST":
    # Only the create endpoint takes a name, and "web" is its only valid value.
    body = {"name": "web", **body}
print(json.dumps(body, separators=(",", ":")))
PY
}

needs_update() {
  local state="$1"
  local active content_type insecure events
  active="$(printf '%s' "$state" | cut -d'|' -f2)"
  content_type="$(printf '%s' "$state" | cut -d'|' -f3)"
  insecure="$(printf '%s' "$state" | cut -d'|' -f4)"
  events="$(printf '%s' "$state" | cut -d'|' -f5)"
  local want_events
  want_events="$(printf '%s\n' $HOOK_EVENTS | sort | paste -sd, -)"
  [ "$active" = "true" ] || return 0
  [ "$content_type" = "json" ] || return 0
  [ "$insecure" = "0" ] || return 0
  [ "$events" = "$want_events" ] || return 0
  return 1
}

# ---------------------------------------------------------------------- main

printf 'Hook URL   : %s\n' "$HOOK_URL"
printf 'Events     : %s\n' "$HOOK_EVENTS"
printf 'Secret     : %s\n' "$([ "$SECRET_PRESENT" = yes ] && echo 'loaded (value never printed)' || echo 'MISSING, --check only')"
printf 'Mode       : %s\n\n' "$MODE"

EXIT=0
for repo in $REPOS; do
  printf '== %s\n' "$repo"
  if ! state="$(find_hook "$repo")"; then
    printf '   unreachable: cannot list hooks (no access or no network)\n'
    EXIT=1
    continue
  fi

  if [ -z "$state" ]; then
    printf '   hook       : MISSING\n'
    case "$MODE" in
      check)
        printf '   action     : rerun with --apply to create it\n'
        ;;
      dry-run)
        printf '   action     : gh api repos/%s/hooks --method POST --input -\n' "$repo"
        printf '   body       : %s\n' "$(hook_body redacted POST)"
        ;;
      apply)
        if hook_body real POST | gh api "repos/$repo/hooks" --method POST --input - >/dev/null 2>&1; then
          printf '   action     : created\n'
        else
          printf '   action     : FAILED to create (admin rights on the repo required)\n'
          EXIT=1
        fi
        ;;
    esac
    continue
  fi

  hook_id="$(printf '%s' "$state" | cut -d'|' -f1)"
  printf '   hook       : id=%s active=%s content_type=%s insecure_ssl=%s\n' \
    "$hook_id" \
    "$(printf '%s' "$state" | cut -d'|' -f2)" \
    "$(printf '%s' "$state" | cut -d'|' -f3)" \
    "$(printf '%s' "$state" | cut -d'|' -f4)"
  printf '   events     : %s\n' "$(printf '%s' "$state" | cut -d'|' -f5)"
  printf '   secret set : %s\n' "$(printf '%s' "$state" | cut -d'|' -f6)"
  printf '   last deliv : %s\n' "$(last_delivery "$repo" "$hook_id")"

  if needs_update "$state"; then
    drift="yes"
  else
    drift="no"
  fi
  printf '   drift      : %s\n' "$drift"

  case "$MODE" in
    check)
      [ "$drift" = "no" ] || printf '   action     : rerun with --apply to fix the drift\n'
      ;;
    dry-run)
      printf '   action     : gh api repos/%s/hooks/%s --method PATCH --input -\n' "$repo" "$hook_id"
      printf '   body       : %s\n' "$(hook_body redacted PATCH)"
      ;;
    apply)
      if hook_body real PATCH | gh api "repos/$repo/hooks/$hook_id" --method PATCH --input - >/dev/null 2>&1; then
        printf '   action     : updated, secret reapplied\n'
      else
        printf '   action     : FAILED to update\n'
        EXIT=1
      fi
      ;;
  esac
done

if [ "$MODE" = "apply" ]; then
  printf '\nPush any commit to main, then rerun with --check: "last deliv" should show\n'
  printf 'workflow_run 200 OK. A 401 there means the server env file is missing the\n'
  printf 'same %s value.\n' "$SECRET_KEY"
fi

exit "$EXIT"
