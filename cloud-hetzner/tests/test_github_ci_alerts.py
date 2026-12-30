"""Covers the GitHub CI path of the webhook hub: a red build has to reach the
phone, while a run that only failed because the hosted runner pool never handed
out a machine has to stay silent."""

import hashlib
import hmac
import json
import tempfile
import unittest
from pathlib import Path
import sys

CLOUD_DIR = Path(__file__).resolve().parent.parent
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

import agy_webhook_hub as wh


REPO = "antigravity-remote"
RUN_ID = 52605927451
JOBS_URL = f"https://api.github.com/repos/loginov-kirill/{REPO}/actions/runs/{RUN_ID}/jobs"


def workflow_run_payload(
    *,
    conclusion: str = "failure",
    branch: str = "main",
    attempt: int = 1,
    run_id: int = RUN_ID,
    status: str = "completed",
    jobs: list | None = None,
) -> dict:
    run: dict = {
        "id": run_id,
        "name": "Build macOS & iOS Targets",
        "head_branch": branch,
        "head_sha": "32aeb6e1c0ffee0000000000000000000000beef",
        "run_number": 412,
        "run_attempt": attempt,
        "event": "push",
        "status": status,
        "conclusion": conclusion,
        "jobs_url": JOBS_URL,
        "html_url": f"https://github.com/loginov-kirill/{REPO}/actions/runs/{run_id}",
    }
    if jobs is not None:
        run["jobs"] = jobs
    return {
        "action": "completed",
        "workflow_run": run,
        "repository": {"name": REPO, "full_name": f"loginov-kirill/{REPO}"},
    }


def workflow_job_payload(
    *,
    name: str,
    conclusion: str,
    runner_name: str = "",
    steps: list | None = None,
    attempt: int = 1,
    job_id: int = 1,
    run_id: int = RUN_ID,
    status: str = "completed",
) -> dict:
    return {
        "action": "completed",
        "workflow_job": {
            "id": job_id,
            "run_id": run_id,
            "run_attempt": attempt,
            "name": name,
            "status": status,
            "conclusion": conclusion,
            "runner_name": runner_name,
            "labels": ["macos-15"],
            "steps": steps if steps is not None else [],
        },
        "repository": {"name": REPO, "full_name": f"loginov-kirill/{REPO}"},
    }


# The real shape of the stranded job: cancelled, no runner, zero steps.
STRANDED_MAC_JOB = {"name": "macOS HUD & Bridge (Swift)", "conclusion": "cancelled", "runner_name": "", "steps": []}
GREEN_IOS_JOB = {
    "name": "iOS App, Widgets & Share Extension",
    "conclusion": "success",
    "runner_name": "GitHub Actions 1000002671",
    "steps": [
        {"name": "Set up job", "conclusion": "success"},
        {"name": "Run actions/checkout@v4", "conclusion": "success"},
        {"name": "Typecheck & Build", "conclusion": "success"},
        {"name": "Complete job", "conclusion": "success"},
    ],
}
BROKEN_MAC_JOB = {
    "name": "macOS HUD & Bridge (Swift)",
    "conclusion": "failure",
    "runner_name": "GitHub Actions 1000002671",
    "steps": [
        {"name": "Set up job", "conclusion": "success"},
        {"name": "Build AntigravityHUD (Swift)", "conclusion": "failure"},
        {"name": "Complete job", "conclusion": "success"},
    ],
}


class GitHubCIAlertTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = wh.WebhookLedgerStore(Path(self._tmp.name) / "events.sqlite")
        self.notifications: list[tuple] = []
        self.fetch_calls: list[str] = []
        self.fetched_jobs: list | None = None
        self.app = wh.WebhookHubApp(
            store=self.store,
            notify_fn=lambda t, b, c, s: self.notifications.append((t, b, c, s)) or True,
            jobs_fetch_fn=self._fake_fetch,
            defer_fn=lambda fn: fn(),  # run the background step inline for determinism
        )
        self._old_secret = wh.GITHUB_WEBHOOK_SECRET
        self._old_token = wh.WEBHOOK_INGRESS_TOKEN
        wh.GITHUB_WEBHOOK_SECRET = ""
        wh.WEBHOOK_INGRESS_TOKEN = "test_ingress_token_abc"
        self.addCleanup(self._restore)

    def _restore(self) -> None:
        wh.GITHUB_WEBHOOK_SECRET = self._old_secret
        wh.WEBHOOK_INGRESS_TOKEN = self._old_token

    def _fake_fetch(self, jobs_url: str, timeout: float = 6.0) -> list | None:
        self.fetch_calls.append(jobs_url)
        return self.fetched_jobs

    def _post(self, payload: dict, event: str = "workflow_run", delivery: str = "d-1"):
        body = json.dumps(payload).encode("utf-8")
        headers = {
            "X-GitHub-Event": event,
            "X-GitHub-Delivery": delivery,
            "Authorization": "Bearer test_ingress_token_abc",
        }
        return self.app.handle_github(body, headers, {})

    # ------------------------------------------------------------- real failure

    def test_real_failure_pages_with_the_failing_job_name(self) -> None:
        code, resp = self._post(workflow_run_payload(jobs=[BROKEN_MAC_JOB, GREEN_IOS_JOB]))
        self.assertEqual(code, 200)
        self.assertEqual(resp["ci"], "real")
        self.assertEqual(len(self.notifications), 1)
        title, body, category, severity = self.notifications[0]
        self.assertIn("CI Failed", title)
        self.assertIn(REPO, title)
        self.assertIn("macOS HUD & Bridge (Swift)", body)
        self.assertIn("failed on main", body)
        self.assertEqual(category, "ops")
        self.assertEqual(severity, "warning")
        # No network call: the delivery already carried the job outcomes.
        self.assertEqual(self.fetch_calls, [])

    def test_real_failure_learned_from_workflow_job_deliveries_needs_no_api_call(self) -> None:
        self._post(
            workflow_job_payload(
                name="macOS HUD & Bridge (Swift)",
                conclusion="failure",
                runner_name="GitHub Actions 1000002671",
                steps=[{"name": "Build AntigravityHUD (Swift)", "conclusion": "failure"}],
                job_id=11,
            ),
            event="workflow_job",
            delivery="job-11",
        )
        self.assertEqual(len(self.notifications), 0)  # a job delivery alone never pages

        code, resp = self._post(workflow_run_payload(), delivery="run-1")
        self.assertEqual(code, 200)
        self.assertEqual(resp["ci"], "real")
        self.assertEqual(self.fetch_calls, [])
        self.assertEqual(len(self.notifications), 1)

    def test_startup_failure_pages_even_without_any_job(self) -> None:
        _, resp = self._post(workflow_run_payload(conclusion="startup_failure"))
        self.assertEqual(resp["ci"], "real")
        self.assertEqual(len(self.notifications), 1)
        self.assertIn("workflow file", self.notifications[0][1])

    def test_unreachable_api_still_pages_rather_than_losing_a_red_build(self) -> None:
        self.fetched_jobs = None
        _, resp = self._post(workflow_run_payload())
        self.assertEqual(resp["ci"], "deferred")
        self.assertEqual(self.fetch_calls, [JOBS_URL])
        self.assertEqual(len(self.notifications), 1)
        self.assertIn("unavailable", self.notifications[0][1])

    # ---------------------------------------------------- infrastructure failure

    def test_runner_never_acquired_stays_silent(self) -> None:
        code, resp = self._post(workflow_run_payload(jobs=[STRANDED_MAC_JOB, GREEN_IOS_JOB]))
        self.assertEqual(code, 200)
        self.assertEqual(resp["ci"], "infrastructure")
        self.assertEqual(self.notifications, [])

    def test_whole_run_stranded_on_both_jobs_stays_silent(self) -> None:
        _, resp = self._post(
            workflow_run_payload(
                jobs=[
                    STRANDED_MAC_JOB,
                    {"name": "iOS App, Widgets & Share Extension", "conclusion": "cancelled", "runner_name": "", "steps": []},
                ]
            )
        )
        self.assertEqual(resp["ci"], "infrastructure")
        self.assertEqual(self.notifications, [])

    def test_infrastructure_failure_resolved_through_the_api_stays_silent(self) -> None:
        self.fetched_jobs = [STRANDED_MAC_JOB, GREEN_IOS_JOB]
        _, resp = self._post(workflow_run_payload())
        self.assertEqual(resp["ci"], "deferred")
        self.assertEqual(self.fetch_calls, [JOBS_URL])
        self.assertEqual(self.notifications, [])

    def test_silent_infrastructure_run_does_not_fake_a_recovery_later(self) -> None:
        self._post(workflow_run_payload(jobs=[STRANDED_MAC_JOB, GREEN_IOS_JOB]), delivery="infra-1")
        self.assertEqual(self.notifications, [])
        _, resp = self._post(workflow_run_payload(conclusion="success", run_id=RUN_ID + 1), delivery="green-1")
        self.assertEqual(resp["ci"], "quiet_success")
        self.assertEqual(self.notifications, [])

    def test_a_failing_job_arriving_after_the_run_still_pages(self) -> None:
        # The run is judged infrastructure on the jobs known so far.
        _, resp = self._post(workflow_run_payload(jobs=[STRANDED_MAC_JOB]), delivery="late-run")
        self.assertEqual(resp["ci"], "infrastructure")
        self.assertEqual(self.notifications, [])

        # The delivery for the job that really broke lands a moment later.
        self._post(
            workflow_job_payload(
                name="iOS App, Widgets & Share Extension",
                conclusion="failure",
                runner_name="GitHub Actions 1000002672",
                steps=[{"name": "Typecheck & Build", "conclusion": "failure"}],
                job_id=31,
            ),
            event="workflow_job",
            delivery="late-job",
        )
        self.assertEqual(len(self.notifications), 1)
        self.assertIn("iOS App, Widgets & Share Extension", self.notifications[0][1])

        # A second late job on the same run attempt does not page twice.
        self._post(
            workflow_job_payload(
                name="macOS HUD & Bridge (Swift)",
                conclusion="failure",
                runner_name="GitHub Actions 1000002671",
                steps=[{"name": "Build", "conclusion": "failure"}],
                job_id=32,
            ),
            event="workflow_job",
            delivery="late-job-2",
        )
        self.assertEqual(len(self.notifications), 1)

    def test_a_re_run_attempt_does_not_reuse_the_previous_attempt_jobs(self) -> None:
        self._post(
            workflow_job_payload(name="macOS HUD & Bridge (Swift)", conclusion="cancelled", job_id=21),
            event="workflow_job",
            delivery="job-21",
        )
        _, resp = self._post(workflow_run_payload(attempt=1), delivery="run-a1")
        self.assertEqual(resp["ci"], "infrastructure")

        # Attempt 2 has no stored jobs of its own, so it must resolve them live.
        self.fetched_jobs = [BROKEN_MAC_JOB, GREEN_IOS_JOB]
        _, resp2 = self._post(workflow_run_payload(attempt=2), delivery="run-a2")
        self.assertEqual(resp2["ci"], "deferred")
        self.assertEqual(self.fetch_calls, [JOBS_URL])
        self.assertEqual(len(self.notifications), 1)
        self.assertIn("Attempt 2", self.notifications[0][1])

    # ---------------------------------------------------------------- recovery

    def test_recovery_alert_only_after_a_real_failure(self) -> None:
        green = workflow_run_payload(conclusion="success", run_id=RUN_ID - 1)
        _, resp = self._post(green, delivery="green-0")
        self.assertEqual(resp["ci"], "quiet_success")
        self.assertEqual(self.notifications, [])

        self._post(workflow_run_payload(jobs=[BROKEN_MAC_JOB]), delivery="red-1")
        self.assertEqual(len(self.notifications), 1)

        _, resp2 = self._post(workflow_run_payload(conclusion="success", run_id=RUN_ID + 5), delivery="green-1")
        self.assertEqual(resp2["ci"], "recovered")
        self.assertEqual(len(self.notifications), 2)
        self.assertIn("CI Recovered", self.notifications[1][0])
        self.assertIn("green on main", self.notifications[1][1])

        # A second green run is not news.
        _, resp3 = self._post(workflow_run_payload(conclusion="success", run_id=RUN_ID + 6), delivery="green-2")
        self.assertEqual(resp3["ci"], "quiet_success")
        self.assertEqual(len(self.notifications), 2)

    # ------------------------------------------------------------ deduplication

    def test_duplicate_deliveries_and_repeat_failures_push_once(self) -> None:
        payload = workflow_run_payload(jobs=[BROKEN_MAC_JOB])
        self._post(payload, delivery="dup-1")
        self._post(payload, delivery="dup-1")
        self._post(payload, delivery="dup-2")
        self.assertEqual(len(self.notifications), 1)

        # A different run of the same workflow inside the cooldown stays quiet.
        self._post(workflow_run_payload(run_id=RUN_ID + 9, jobs=[BROKEN_MAC_JOB]), delivery="dup-3")
        self.assertEqual(len(self.notifications), 1)

    def test_feature_branch_and_queued_runs_are_ignored(self) -> None:
        _, resp = self._post(workflow_run_payload(branch="worktree-agent-x", jobs=[BROKEN_MAC_JOB]), delivery="b-1")
        self.assertEqual(resp["ci"], "ignored_branch")
        _, resp2 = self._post(workflow_run_payload(status="in_progress", conclusion=""), delivery="b-2")
        self.assertEqual(resp2["ci"], "pending")
        _, resp3 = self._post(workflow_run_payload(conclusion="cancelled"), delivery="b-3")
        self.assertEqual(resp3["ci"], "ignored_conclusion")
        self.assertEqual(self.notifications, [])

    # -------------------------------------------------------------------- auth

    def test_hmac_signature_is_required_once_the_secret_is_configured(self) -> None:
        secret = "test_gh_webhook_secret_123"
        wh.GITHUB_WEBHOOK_SECRET = secret
        body = json.dumps(workflow_run_payload(jobs=[BROKEN_MAC_JOB])).encode("utf-8")
        digest = hmac.new(secret.encode("utf-8"), body, hashlib.sha256).hexdigest()

        bad, _ = self.app.handle_github(body, {"X-GitHub-Event": "workflow_run", "X-Hub-Signature-256": "sha256=dead"}, {})
        self.assertEqual(bad, 401)
        self.assertEqual(self.notifications, [])

        # A valid bearer token must not bypass a configured HMAC secret.
        bypass, _ = self.app.handle_github(
            body, {"X-GitHub-Event": "workflow_run", "Authorization": "Bearer test_ingress_token_abc"}, {}
        )
        self.assertEqual(bypass, 401)

        good, resp = self.app.handle_github(
            body,
            {"X-GitHub-Event": "workflow_run", "X-GitHub-Delivery": "sig-1", "X-Hub-Signature-256": f"sha256={digest}"},
            {},
        )
        self.assertEqual(good, 200)
        self.assertEqual(resp["ci"], "real")
        self.assertEqual(len(self.notifications), 1)

    def test_bearer_fallback_guards_the_route_while_no_secret_is_set(self) -> None:
        body = json.dumps(workflow_run_payload(jobs=[BROKEN_MAC_JOB])).encode("utf-8")
        anon, _ = self.app.handle_github(body, {"X-GitHub-Event": "workflow_run"}, {})
        self.assertEqual(anon, 401)
        wrong, _ = self.app.handle_github(body, {"X-GitHub-Event": "workflow_run", "Authorization": "Bearer nope"}, {})
        self.assertEqual(wrong, 401)
        self.assertEqual(self.notifications, [])

        ok, _ = self.app.handle_github(
            body, {"X-GitHub-Event": "workflow_run", "X-GitHub-Delivery": "q-1"}, {"token": ["test_ingress_token_abc"]}
        )
        self.assertEqual(ok, 200)
        self.assertEqual(len(self.notifications), 1)

    # ------------------------------------------------------------ signal policy

    def test_failure_push_obeys_the_signal_only_policy(self) -> None:
        self._post(workflow_run_payload(jobs=[BROKEN_MAC_JOB, GREEN_IOS_JOB]))
        title, body, _, _ = self.notifications[0]
        for text in (wh.sanitize_lifelog_text(title, limit=90), wh.sanitize_lifelog_text(body, limit=340)):
            self.assertLessEqual(len(text), 340)
            self.assertTrue(text.isascii(), text)
            self.assertNotIn("<", text)
            for codepoint in (0x2014, 0x2013, 0x2015, 0x2012, 0x2212):  # em, en, bar, figure, minus
                self.assertNotIn(chr(codepoint), text)
        self.assertLessEqual(len(title) + len(body), 380)

    def test_classifier_unit_cases(self) -> None:
        run = {"conclusion": "failure"}
        self.assertEqual(classify(run, [STRANDED_MAC_JOB])[0], "infrastructure")
        self.assertEqual(classify(run, [BROKEN_MAC_JOB])[0], "real")
        self.assertEqual(classify(run, None)[0], "unknown")
        self.assertEqual(classify(run, [])[0], "unknown")
        # A job that timed out on a real machine is a real failure.
        timed_out = {"name": "slow", "conclusion": "timed_out", "runner_name": "GitHub Actions 1", "steps": [{"name": "build", "conclusion": "failure"}]}
        self.assertEqual(classify(run, [timed_out])[0], "real")
        # The same conclusion with no machine behind it is the pool, not the code.
        self.assertEqual(classify(run, [{"name": "slow", "conclusion": "timed_out", "runner_name": "", "steps": []}])[0], "infrastructure")


def classify(run: dict, jobs: list | None):
    return wh.classify_workflow_run_failure(run, jobs)


if __name__ == "__main__":
    unittest.main()
