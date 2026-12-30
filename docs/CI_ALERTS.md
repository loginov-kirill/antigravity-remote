# CI Alerts: a Red Main Build on the Phone in Seconds

A broken build on `main` used to sit unnoticed until somebody opened the
Actions tab. This path takes GitHub's own `workflow_run` delivery, decides
whether the red is real, and pushes one short line to the Lifelog iOS and Watch
app. Infrastructure noise, meaning runs that GitHub marks `failure` only
because the hosted macOS pool never handed out a machine, never reaches the
phone.

## The path end to end

```
GitHub Actions
  |  workflow_job.completed   (one delivery per job, with runner and steps)
  |  workflow_run.completed   (one delivery per run, with the verdict)
  v
repo webhook  https://agy.solotounicorn.com/webhooks/github
  |  X-Hub-Signature-256 over the raw body, HMAC SHA256
  v
Caddy on the cloud server, TLS, proxies /webhooks/* to 127.0.0.1:17440
  v
agy-webhook-hub.service  (cloud-hetzner/agy_webhook_hub.py)
  |  verify signature -> record delivery -> classify -> dedup
  v
Lifelog cloud daemon  POST /api/v1/notify
  v
iPhone and Apple Watch
```

Three files own this:

- `cloud-hetzner/agy_webhook_hub.py`: the `/webhooks/github` handler, the
  real-versus-infrastructure classifier, and the dedup ledger.
- `scripts/agy-ci-alerts.sh`: creates and inspects the repo side webhooks.
- `cloud-hetzner/deploy_cloud_ops_addons.sh`: installs the hub file and
  restarts the unit. There is no separate deploy step for the handler.

## Telling a real red build from a stranded runner

A hosted runner outage looks exactly like a build break from the outside: the
run ends `failure` roughly fifteen minutes after it started. The difference is
visible one level down, in the jobs:

| Signal | Real failure | Runner never acquired |
| --- | --- | --- |
| run `conclusion` | `failure` | `failure` |
| job `conclusion` | `failure` | `cancelled` (sometimes `timed_out`, `stale`) |
| job `runner_name` | `GitHub Actions 1000002671` | empty |
| job `steps` | present, one of them `failure` | empty list |
| annotation | the compiler or test output | "The job was not acquired by Runner of type hosted even after multiple attempts" |

So the rule is: a job counts as a real failure when it concluded `failure`, or
any of its steps concluded `failure` or `timed_out`, or it timed out while it
actually held a runner. A job counts as stranded when it never held a runner
and never ran a step. A red run with at least one real failure pages. A red run
with no real failure and at least one stranded job stays silent.

`startup_failure` always pages: the workflow file itself did not parse, which
is a code problem with no jobs at all.

### Where the job outcomes come from

The `workflow_run` payload does not carry job conclusions, so the hub gets them
in one of three ways, in this order:

1. **Embedded in the delivery.** If the sender put a `jobs` array inside
   `workflow_run` (the replay harness does this), the hub uses it directly.
2. **From earlier `workflow_job` deliveries.** The webhook subscribes to
   `workflow_job` as well. Each completed job is stored in the
   `ci_job_outcomes` table keyed by `(run_id, run_attempt, job_id)`, which is
   why a re-run (a fresh `run_attempt`) can never be judged on the previous
   attempt's jobs. This is the normal path and it costs zero network calls.
3. **One background fetch.** If the hub has no job rows for that run attempt,
   it answers GitHub with `200 {"ci": "deferred"}` immediately and resolves
   `workflow_run.jobs_url` on a daemon thread. The webhook response never waits
   on `api.github.com`. If that fetch fails, the hub pages anyway: losing a
   real red build is worse than one noisy push.

Private repositories need a read-only token in `GITHUB_API_TOKEN` (or
`GH_TOKEN`) inside `/etc/antigravity-cloud/cloud.env` for step 3. Public
repositories work without one.

Webhook deliveries can overtake each other, so a silenced run is remembered
under `gh_ci_silent:<repo>:<run_id>:<attempt>`. If a `workflow_job` delivery
reporting a genuine failure lands after the run was already judged
infrastructure, that delivery pages on the spot. Silence is never final while a
failing job can still show up.

### Dedup and recovery

- One push per `(repo, run_id, run_attempt)`, enforced by a unique row in
  `webhook_events`. A GitHub redelivery of the same run is silent.
- One push per `(repo, branch, workflow)` per 6 hours, enforced by
  `incident_state`. Five failing pushes in a row produce one notification.
- A green run pages only if that workflow is currently marked down, so the
  "CI Recovered" line arrives once and routine green runs stay quiet.
- An infrastructure failure never marks the workflow down, so the green run
  after it cannot produce a fake recovery.

The response body of every `workflow_run` delivery carries the verdict:
`real`, `infrastructure`, `deferred`, `recovered`, `quiet_success`,
`ignored_branch`, `ignored_conclusion` or `pending`. The verdict is the fastest
way to see what the hub thought of a delivery.

### Notification shape

The hub's signal only policy applies: plain ASCII, 380 characters across title
and body, no HTML, no em or en dashes, no green spam.

```
CI Failed (antigravity-remote)
Workflow Build macOS & iOS Targets failed on main. Failing jobs: macOS HUD &
Bridge (Swift). https://github.com/loginov-kirill/antigravity-remote/actions/runs/52605927451
```

## Registering the webhooks

The repo side is not automatic. `gh api repos/<repo>/hooks` returned an empty
list for every repository until this script ran, which is why the handler sat
dead for weeks.

```bash
./scripts/agy-ci-alerts.sh --check     # live state of every configured hook
./scripts/agy-ci-alerts.sh --dry-run   # the exact API calls, nothing sent
./scripts/agy-ci-alerts.sh --apply     # create what is missing, fix what drifted
```

- The repository list defaults to the four repos that run Actions. Override it
  with `--repos "owner/a owner/b"` or `AGY_CI_ALERT_REPOS`.
- The shared secret comes from `GITHUB_WEBHOOK_SECRET` in the environment, or
  from the vault scope `antigravity-remote`, which the script loads by
  re-executing itself under `agy-vault run`. It is handed to `gh` on stdin, so
  it never appears in a process list or in the output. `--apply` and
  `--dry-run` refuse to run without it. `--check` still works, since it only
  reads.
- Running `--apply` twice is safe. An existing hook is patched in place, which
  also re-applies the secret, so a rotation is just another `--apply`.

## Verifying a real delivery

1. **Hook and last delivery:**
   ```bash
   ./scripts/agy-ci-alerts.sh --check
   ```
   `last deliv` should read `workflow_run 200 OK at <timestamp>`. A `401` there
   means the server does not have the same `GITHUB_WEBHOOK_SECRET`. A `000` or
   a timeout means Caddy or the unit is down.

2. **The hub is up:**
   ```bash
   curl -s https://agy.solotounicorn.com/webhooks/health
   ssh agy-cloud 'systemctl is-active agy-webhook-hub'
   ```

3. **What the hub recorded:** the authenticated rollup lists GitHub deliveries
   per event type for the window.
   ```bash
   curl -s -H "Authorization: Bearer <ingress token>" \
     'https://agy.solotounicorn.com/webhooks/summary?hours=24'
   ```

4. **Redeliver instead of breaking the build on purpose.** The GitHub webhook
   page has a Recent Deliveries tab with a Redeliver button for every past
   delivery, and the same works from the CLI:
   ```bash
   gh api repos/loginov-kirill/antigravity-remote/hooks/<hook_id>/deliveries
   gh api --method POST repos/loginov-kirill/antigravity-remote/hooks/<hook_id>/deliveries/<id>/attempts
   ```

## Testing with a replayed payload

No network and no server needed. The handler is a plain function, so a replay
is a unit test:

```bash
python3 -m unittest discover -s cloud-hetzner/tests -p "test_github_ci_alerts.py" -v
```

`cloud-hetzner/tests/test_github_ci_alerts.py` carries the payload builders
(`workflow_run_payload`, `workflow_job_payload`) and the three job shapes taken
from real runs: `BROKEN_MAC_JOB`, `STRANDED_MAC_JOB`, `GREEN_IOS_JOB`. To replay
a payload of your own against the classifier:

```python
import agy_webhook_hub as wh

store = wh.WebhookLedgerStore(Path("/tmp/replay.sqlite"))
pushes = []
app = wh.WebhookHubApp(
    store=store,
    notify_fn=lambda t, b, c, s: pushes.append((t, b)) or True,
    jobs_fetch_fn=lambda url, timeout=6.0: None,  # never touch GitHub
    defer_fn=lambda fn: fn(),                     # run the worker inline
)
code, resp = app.handle_github(raw_body, {"X-GitHub-Event": "workflow_run", ...}, {})
print(resp["ci"], pushes)
```

To replay a genuine delivery captured from GitHub, copy its JSON body out of the
Recent Deliveries tab and feed it to `handle_github` the same way. With a real
`GITHUB_WEBHOOK_SECRET` configured, sign it first:

```python
sig = hmac.new(secret.encode(), raw_body, hashlib.sha256).hexdigest()
headers = {"X-GitHub-Event": "workflow_run", "X-Hub-Signature-256": f"sha256={sig}"}
```

Against the live server the same replay is a curl, which is the only way to
test the Caddy and TLS hops as well:

```bash
curl -s -X POST https://agy.solotounicorn.com/webhooks/github \
  -H 'X-GitHub-Event: workflow_run' \
  -H 'X-GitHub-Delivery: manual-replay-1' \
  -H "X-Hub-Signature-256: sha256=$SIG" \
  -H 'Content-Type: application/json' \
  --data-binary @payload.json
```

A replay is safe to repeat: the delivery id and the run attempt are both
deduplicated, so the second curl answers `200` and pushes nothing.

## Server side configuration

The secret lives in `/etc/antigravity-cloud/cloud.env`, which the unit reads as
an `EnvironmentFile`. Until `GITHUB_WEBHOOK_SECRET` is set there, the handler
falls back to the shared ingress bearer token in the query string, which GitHub
cannot send. So an unsigned path works for manual curl tests only, and the real
hooks need the secret on both ends.

```bash
# on the cloud server, with the same value the script used
printf 'GITHUB_WEBHOOK_SECRET=%s\n' "$SECRET" >> /etc/antigravity-cloud/cloud.env
systemctl restart agy-webhook-hub
```

Deploying a change to the handler is the normal addon deploy, which copies the
file into `/opt/agy-cloud-ops/` and restarts the unit:

```bash
rsync -az cloud-hetzner/ agy-cloud:/root/cloud-hetzner/
ssh agy-cloud 'bash /root/cloud-hetzner/deploy_cloud_ops_addons.sh'
```

The `ci_job_outcomes` table is created on start with `CREATE TABLE IF NOT
EXISTS`, so the existing ledger at
`/var/lib/antigravity-cloud/webhooks/events_ledger.sqlite` needs no migration.
Job rows older than seven days are pruned on every write.
