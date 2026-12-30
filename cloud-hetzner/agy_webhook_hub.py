#!/usr/bin/env python3
"""Authenticated Webhook & Revenue Ingress Hub for the 24/7 Ubuntu Cloud Stack.

Receives first-party webhooks behind Caddy TLS (`/webhooks/*` -> `127.0.0.1:17440`):
  - POST /webhooks/paddle       (Paddle Billing v2 `Paddle-Signature: ts=...;h1=...`)
  - POST /webhooks/revenuecat   (RevenueCat `Authorization: Bearer ...`)
  - POST /webhooks/appstore     (App Store Server Notifications v2 JWS `signedPayload`)
  - POST /webhooks/sentry       (Sentry error alerts -> 6h dedup + Lifelog fix task)
  - POST /webhooks/github       (GitHub `X-Hub-Signature-256` -> real main CI failure alerts)
  - POST /webhooks/uptime       (Uptime Kuma / Beszel -> outage & recovery alerts only)
  - GET  /webhooks/health       (Loopback health probe)
  - GET  /webhooks/summary      (Bearer-authenticated revenue & incident rollup)

Signal-Only Policy:
  - Routes actionable notifications exclusively to Lifelog (`/api/v1/notify`).
  - Plain ASCII text, <= 380 chars, zero HTML tags, zero em/en-dashes, zero $0 or GREEN spam.
  - A red `workflow_run` only pages when a job really failed. Runs that GitHub
    marks `failure` because the hosted runner pool never handed out a machine
    (jobs end `cancelled` with no runner and no steps) stay silent, so the
    alert keeps meaning "your code is broken".
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import sqlite3
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

WEBHOOK_BIND = os.environ.get("WEBHOOK_HUB_BIND", "127.0.0.1")
WEBHOOK_PORT = int(os.environ.get("WEBHOOK_HUB_PORT", "17440"))
DATA_DIR = Path(os.environ.get("WEBHOOK_HUB_DATA_DIR", "/var/lib/antigravity-cloud/webhooks"))
DB_PATH = DATA_DIR / "events_ledger.sqlite"

LIFELOG_API_URL = os.environ.get("LIFELOG_API_URL", "http://127.0.0.1:17420").rstrip("/")
LIFELOG_AUTH_TOKEN = os.environ.get("LIFELOG_AUTH_TOKEN", "").strip()
BRIDGE_AUTH_TOKEN = os.environ.get("BRIDGE_AUTH_TOKEN", "").strip()
WEBHOOK_INGRESS_TOKEN = os.environ.get("WEBHOOK_INGRESS_TOKEN", "").strip()

PADDLE_WEBHOOK_SECRET = os.environ.get("PADDLE_WEBHOOK_SECRET", "").strip()
REVENUECAT_WEBHOOK_TOKEN = os.environ.get("REVENUECAT_WEBHOOK_TOKEN", "").strip()
GITHUB_WEBHOOK_SECRET = os.environ.get("GITHUB_WEBHOOK_SECRET", "").strip()
SENTRY_CLIENT_SECRET = os.environ.get("SENTRY_CLIENT_SECRET", "").strip()
APPSTORE_WEBHOOK_TOKEN = os.environ.get("APPSTORE_WEBHOOK_TOKEN", "").strip()

# Read-only token used only to resolve the jobs of a red run when the hub has
# not seen that run's `workflow_job` deliveries. Public repos work without it.
GITHUB_API_TOKEN = (
    os.environ.get("GITHUB_API_TOKEN") or os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
).strip()

DEDUP_WINDOW_SEC = 6 * 3600
CI_JOB_RETENTION_SEC = 7 * 24 * 3600
CI_BRANCHES = {"main", "master"}


def sanitize_lifelog_text(text: str, limit: int = 380) -> str:
    """Enforce plain text, zero HTML tags, and zero long dashes."""
    cleaned = re.sub(r"<[^>]+>", "", html.unescape(text or ""))
    for dash in ("\u2014", "\u2013", "\u2015", "\u2012", "\u2212"):
        cleaned = cleaned.replace(dash, ",")
    cleaned = cleaned.replace(" -- ", ", ").replace(" - ", ", ")
    cleaned = re.sub(r"[ \t]+", " ", cleaned)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned).strip()
    if len(cleaned) > limit:
        cleaned = cleaned[: limit - 3].rstrip() + "..."
    return cleaned


class WebhookLedgerStore:
    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=5.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA busy_timeout=3000")
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS webhook_events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    event_uid TEXT NOT NULL UNIQUE,
                    source TEXT NOT NULL,
                    event_type TEXT NOT NULL,
                    amount_cents INTEGER NOT NULL DEFAULT 0,
                    currency TEXT NOT NULL DEFAULT 'USD',
                    product_slug TEXT NOT NULL DEFAULT '',
                    severity TEXT NOT NULL DEFAULT 'info',
                    summary TEXT NOT NULL DEFAULT '',
                    payload_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_webhook_events_source_ts
                    ON webhook_events(source, created_at DESC);

                CREATE TABLE IF NOT EXISTS incident_state (
                    fingerprint TEXT PRIMARY KEY,
                    source TEXT NOT NULL,
                    status TEXT NOT NULL,
                    last_alerted_at REAL NOT NULL,
                    occurrences INTEGER NOT NULL DEFAULT 1,
                    title TEXT NOT NULL DEFAULT ''
                );

                CREATE TABLE IF NOT EXISTS ci_job_outcomes (
                    run_id TEXT NOT NULL,
                    run_attempt INTEGER NOT NULL,
                    job_id TEXT NOT NULL,
                    job_name TEXT NOT NULL DEFAULT '',
                    conclusion TEXT NOT NULL DEFAULT '',
                    runner_name TEXT NOT NULL DEFAULT '',
                    step_count INTEGER NOT NULL DEFAULT 0,
                    failed_steps INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    PRIMARY KEY (run_id, run_attempt, job_id)
                );
                """
            )

    def record_event(
        self,
        *,
        event_uid: str,
        source: str,
        event_type: str,
        amount_cents: int = 0,
        currency: str = "USD",
        product_slug: str = "",
        severity: str = "info",
        summary: str = "",
        payload: dict[str, Any],
    ) -> bool:
        """Returns True if newly inserted, False if duplicate event_uid."""
        now = time.time()
        raw_json = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        with self._connect() as conn:
            cur = conn.execute(
                """
                INSERT OR IGNORE INTO webhook_events
                (event_uid, source, event_type, amount_cents, currency, product_slug, severity, summary, payload_json, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    event_uid,
                    source,
                    event_type,
                    int(amount_cents),
                    (currency or "USD").upper(),
                    product_slug,
                    severity,
                    summary,
                    raw_json,
                    now,
                ),
            )
            return cur.rowcount > 0

    def should_alert_incident(
        self,
        *,
        fingerprint: str,
        source: str,
        new_status: str,
        title: str,
        cooldown_sec: int = DEDUP_WINDOW_SEC,
    ) -> bool:
        """Deduplicates error/outage alerts and only emits recovery ('up') if previously 'down'."""
        now = time.time()
        with self._connect() as conn:
            row = conn.execute(
                "SELECT status, last_alerted_at, occurrences FROM incident_state WHERE fingerprint = ?",
                (fingerprint,),
            ).fetchone()

            if new_status == "up":
                if row is None or row["status"] != "down":
                    return False
                conn.execute(
                    "UPDATE incident_state SET status = 'up', last_alerted_at = ?, title = ? WHERE fingerprint = ?",
                    (now, title, fingerprint),
                )
                return True

            if row is None:
                conn.execute(
                    """
                    INSERT INTO incident_state (fingerprint, source, status, last_alerted_at, occurrences, title)
                    VALUES (?, ?, ?, ?, 1, ?)
                    """,
                    (fingerprint, source, new_status, now, title),
                )
                return True

            occurrences = int(row["occurrences"]) + 1
            status_changed = row["status"] != new_status
            expired = (now - float(row["last_alerted_at"])) >= cooldown_sec
            if status_changed or expired:
                conn.execute(
                    """
                    UPDATE incident_state
                    SET status = ?, last_alerted_at = ?, occurrences = ?, title = ?
                    WHERE fingerprint = ?
                    """,
                    (new_status, now, occurrences, title, fingerprint),
                )
                return True

            conn.execute(
                "UPDATE incident_state SET occurrences = ? WHERE fingerprint = ?",
                (occurrences, fingerprint),
            )
            return False

    def record_ci_job(self, *, run_id: str, run_attempt: int, job: dict[str, Any]) -> None:
        """Remembers one `workflow_job.completed` outcome, keyed by run and attempt.

        A re-run gets a fresh `run_attempt`, so attempt 1 job rows can never be
        mistaken for the outcome of attempt 2.
        """
        now = time.time()
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO ci_job_outcomes
                (run_id, run_attempt, job_id, job_name, conclusion, runner_name, step_count, failed_steps, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(run_id, run_attempt, job_id) DO UPDATE SET
                    job_name = excluded.job_name,
                    conclusion = excluded.conclusion,
                    runner_name = excluded.runner_name,
                    step_count = excluded.step_count,
                    failed_steps = excluded.failed_steps,
                    created_at = excluded.created_at
                """,
                (
                    str(run_id),
                    int(run_attempt),
                    str(job.get("job_id") or ""),
                    str(job.get("name") or ""),
                    str(job.get("conclusion") or ""),
                    str(job.get("runner_name") or ""),
                    int(job.get("step_count") or 0),
                    int(job.get("failed_steps") or 0),
                    now,
                ),
            )
            conn.execute("DELETE FROM ci_job_outcomes WHERE created_at < ?", (now - CI_JOB_RETENTION_SEC,))

    def get_event_payload(self, event_uid: str) -> dict[str, Any] | None:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT payload_json FROM webhook_events WHERE event_uid = ?", (event_uid,)
            ).fetchone()
        if row is None:
            return None
        try:
            parsed = json.loads(row["payload_json"])
        except json.JSONDecodeError:
            return None
        return parsed if isinstance(parsed, dict) else None

    def get_ci_jobs(self, run_id: str, run_attempt: int) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT job_name, conclusion, runner_name, step_count, failed_steps
                FROM ci_job_outcomes
                WHERE run_id = ? AND run_attempt = ?
                ORDER BY job_name
                """,
                (str(run_id), int(run_attempt)),
            ).fetchall()
        return [dict(r) for r in rows]

    def get_summary(self, hours: int = 24) -> dict[str, Any]:
        cutoff = time.time() - (max(1, hours) * 3600)
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT source, event_type, COUNT(*) AS cnt, SUM(amount_cents) AS total_cents, currency
                FROM webhook_events
                WHERE created_at >= ?
                GROUP BY source, event_type, currency
                ORDER BY cnt DESC
                """,
                (cutoff,),
            ).fetchall()
            down_rows = conn.execute(
                "SELECT fingerprint, source, title, last_alerted_at, occurrences FROM incident_state WHERE status = 'down'"
            ).fetchall()
        return {
            "ok": True,
            "windowHours": hours,
            "breakdown": [dict(r) for r in rows],
            "activeOutages": [dict(r) for r in down_rows],
        }


def push_lifelog_notification(title: str, body: str, category: str = "ops", severity: str = "info") -> bool:
    clean_title = sanitize_lifelog_text(title, limit=90)
    clean_body = sanitize_lifelog_text(body, limit=340)
    if not clean_title or not clean_body:
        return False
    payload = {
        "title": clean_title,
        "body": clean_body,
        "advisor_key": category,
        "severity": severity,
    }
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        f"{LIFELOG_API_URL}/api/v1/notify",
        data=data,
        method="POST",
        headers={"Content-Type": "application/json; charset=utf-8"},
    )
    tok = LIFELOG_AUTH_TOKEN or BRIDGE_AUTH_TOKEN
    if tok:
        req.add_header("Authorization", f"Bearer {tok}")
    try:
        with urllib.request.urlopen(req, timeout=4.5) as resp:
            return 200 <= resp.status < 300
    except Exception:
        return False


def verify_paddle_signature(raw_body: bytes, header_val: str, secret: str) -> bool:
    """Verifies Paddle Billing v2 `Paddle-Signature: ts=1671552777;h1=<hex>`."""
    if not header_val or not secret:
        return False
    parts: dict[str, list[str]] = {}
    for item in header_val.split(";"):
        if "=" in item:
            k, v = item.strip().split("=", 1)
            parts.setdefault(k, []).append(v)
    ts_list = parts.get("ts") or []
    h1_list = parts.get("h1") or []
    if not ts_list or not h1_list:
        return False
    ts = ts_list[0]
    try:
        if abs(time.time() - int(ts)) > 300:
            return False
    except ValueError:
        return False
    signed_payload = ts.encode("utf-8") + b":" + raw_body
    expected = hmac.new(secret.encode("utf-8"), signed_payload, hashlib.sha256).hexdigest()
    return any(secrets.compare_digest(expected, candidate.lower()) for candidate in h1_list)


def verify_github_signature(raw_body: bytes, header_val: str, secret: str) -> bool:
    if not header_val.startswith("sha256=") or not secret:
        return False
    provided = header_val[len("sha256=") :].strip().lower()
    expected = hmac.new(secret.encode("utf-8"), raw_body, hashlib.sha256).hexdigest()
    return secrets.compare_digest(expected, provided)


def normalize_ci_job(job: dict[str, Any]) -> dict[str, Any]:
    """Flattens a GitHub job object or a stored `ci_job_outcomes` row into one shape."""
    steps = job.get("steps")
    if isinstance(steps, list):
        step_count = len(steps)
        failed_steps = sum(
            1
            for s in steps
            if isinstance(s, dict) and str(s.get("conclusion") or "").lower() in {"failure", "timed_out"}
        )
    else:
        step_count = int(job.get("step_count") or 0)
        failed_steps = int(job.get("failed_steps") or 0)
    return {
        "name": str(job.get("name") or job.get("job_name") or "job"),
        "conclusion": str(job.get("conclusion") or "").lower(),
        "runner_name": str(job.get("runner_name") or "").strip(),
        "step_count": step_count,
        "failed_steps": failed_steps,
    }


def ci_job_is_real_failure(job: dict[str, Any]) -> bool:
    """True when this job actually ran something and that something broke."""
    conclusion = job["conclusion"]
    if conclusion == "failure":
        return True
    if job["failed_steps"] > 0:
        return True
    if conclusion == "timed_out" and (job["runner_name"] or job["step_count"] > 0):
        return True
    return False


def ci_job_never_started(job: dict[str, Any]) -> bool:
    """True when the hosted pool never handed this job a machine.

    GitHub reports such a job as `cancelled` (sometimes `timed_out` or `stale`)
    with an empty `runner_name` and zero steps, while the run as a whole lands
    on `failure` about fifteen minutes later.
    """
    if job["conclusion"] not in {"cancelled", "stale", "timed_out", "skipped", ""}:
        return False
    return not job["runner_name"] and job["step_count"] == 0 and job["failed_steps"] == 0


def classify_workflow_run_failure(
    workflow_run: dict[str, Any], jobs: list[dict[str, Any]] | None
) -> tuple[str, str]:
    """Returns ("real" | "infrastructure" | "unknown", human readable reason).

    "unknown" means the hub has no job outcomes for this run attempt yet, so
    the caller has to resolve them out of band before deciding.
    """
    conclusion = str(workflow_run.get("conclusion") or "").lower()
    if conclusion == "startup_failure":
        return "real", "The workflow file failed to start."

    normalized = [normalize_ci_job(j) for j in (jobs or []) if isinstance(j, dict)]
    if not normalized:
        return "unknown", "No job outcomes known for this run attempt."

    broken = [j["name"] for j in normalized if ci_job_is_real_failure(j)]
    if broken:
        return "real", "Failing jobs: " + ", ".join(broken[:3]) + "."

    stranded = [j["name"] for j in normalized if ci_job_never_started(j)]
    if stranded:
        return "infrastructure", "No runner was assigned to " + ", ".join(stranded[:3]) + "."

    return "unknown", "Red run with no job reporting a failure."


def extract_payload_ci_jobs(payload: dict[str, Any]) -> list[dict[str, Any]] | None:
    """Reads a jobs list that the sender embedded in the delivery, if any."""
    workflow_run = payload.get("workflow_run") or {}
    for candidate in (workflow_run.get("jobs"), payload.get("jobs")):
        if isinstance(candidate, list) and candidate:
            return [j for j in candidate if isinstance(j, dict)]
    return None


def fetch_workflow_jobs(jobs_url: str, timeout: float = 6.0) -> list[dict[str, Any]] | None:
    """Fetches the jobs of one run. Returns None when GitHub cannot be reached.

    Never called on the webhook request path: the handler answers 200 first and
    resolves the jobs on a background worker.
    """
    if not jobs_url.startswith("https://api.github.com/"):
        return None
    req = urllib.request.Request(
        f"{jobs_url}?per_page=100",
        method="GET",
        headers={
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "agy-webhook-hub",
        },
    )
    if GITHUB_API_TOKEN:
        req.add_header("Authorization", f"Bearer {GITHUB_API_TOKEN}")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            parsed = json.loads(resp.read().decode("utf-8") or "{}")
    except Exception:
        return None
    jobs = parsed.get("jobs") if isinstance(parsed, dict) else None
    return [j for j in jobs if isinstance(j, dict)] if isinstance(jobs, list) else None


def run_in_background(fn: Any) -> None:
    threading.Thread(target=fn, daemon=True).start()


def ascii_only(text: str) -> str:
    return "".join(ch if 32 <= ord(ch) < 127 or ch == "\n" else " " for ch in text)


def verify_sentry_signature(raw_body: bytes, header_val: str, secret: str) -> bool:
    if not header_val or not secret:
        return False
    expected = hmac.new(secret.encode("utf-8"), raw_body, hashlib.sha256).hexdigest()
    return secrets.compare_digest(expected, header_val.strip().lower())


def decode_jws_payload_unverified(jws_token: str) -> dict[str, Any]:
    parts = jws_token.split(".")
    if len(parts) != 3:
        return {}
    b64 = parts[1] + "=" * (-len(parts[1]) % 4)
    try:
        raw = base64.urlsafe_b64decode(b64.encode("ascii"))
        parsed = json.loads(raw.decode("utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def check_shared_bearer(headers: Any, query_params: dict[str, list[str]], extra_secret: str = "") -> bool:
    allowed = [t for t in (extra_secret, WEBHOOK_INGRESS_TOKEN, BRIDGE_AUTH_TOKEN, LIFELOG_AUTH_TOKEN) if t]
    if not allowed:
        return False
    candidates: list[str] = []
    auth = (headers.get("Authorization") or "").strip()
    if auth.lower().startswith("bearer "):
        candidates.append(auth[7:].strip())
    elif auth:
        candidates.append(auth)
    for hname in ("X-Webhook-Token", "X-Bridge-Token"):
        hv = (headers.get(hname) or "").strip()
        if hv:
            candidates.append(hv)
    for qv in query_params.get("token", []):
        if qv.strip():
            candidates.append(qv.strip())
    return any(secrets.compare_digest(c, exp) for c in candidates for exp in allowed)


class WebhookHubApp:
    def __init__(
        self,
        store: WebhookLedgerStore,
        notify_fn: Any = push_lifelog_notification,
        jobs_fetch_fn: Any = fetch_workflow_jobs,
        defer_fn: Any = run_in_background,
    ) -> None:
        self.store = store
        self.notify_fn = notify_fn
        self.jobs_fetch_fn = jobs_fetch_fn
        self.defer_fn = defer_fn

    def handle_paddle(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        sig = headers.get("Paddle-Signature") or ""
        if PADDLE_WEBHOOK_SECRET:
            if not verify_paddle_signature(raw_body, sig, PADDLE_WEBHOOK_SECRET):
                return 401, {"ok": False, "error": "Invalid Paddle-Signature"}
        elif not check_shared_bearer(headers, query):
            return 401, {"ok": False, "error": "Paddle secret or ingress token required"}

        payload = json.loads(raw_body.decode("utf-8") or "{}")
        event_id = str(payload.get("notification_id") or payload.get("event_id") or hashlib.sha256(raw_body).hexdigest()[:24])
        event_type = str(payload.get("event_type") or "paddle.unknown")
        data = payload.get("data") or {}
        totals = (data.get("details") or {}).get("totals") or {}
        amount_cents = int(totals.get("grand_total") or totals.get("total") or 0)
        currency = str(data.get("currency_code") or "USD").upper()
        custom = data.get("custom_data") or {}
        product_slug = str(custom.get("app") or custom.get("product") or "paddle")

        summary = f"Paddle {event_type}: {amount_cents / 100.0:.2f} {currency} ({product_slug})"
        inserted = self.store.record_event(
            event_uid=f"paddle:{event_id}",
            source="paddle",
            event_type=event_type,
            amount_cents=amount_cents,
            currency=currency,
            product_slug=product_slug,
            summary=summary,
            payload=payload,
        )
        if inserted and (amount_cents > 0 or "canceled" in event_type or "adjustment" in event_type):
            if amount_cents > 0:
                msg = f"{event_type} on {product_slug}: +{amount_cents / 100.0:.2f} {currency}"
            else:
                msg = f"{event_type} on {product_slug}"
            self.notify_fn("Revenue Update (Paddle)", msg, "finance", "info")
        return 200, {"ok": True, "inserted": inserted}

    def handle_revenuecat(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        if REVENUECAT_WEBHOOK_TOKEN:
            if not check_shared_bearer(headers, query, extra_secret=REVENUECAT_WEBHOOK_TOKEN):
                return 401, {"ok": False, "error": "Invalid RevenueCat webhook token"}
        elif not check_shared_bearer(headers, query):
            return 401, {"ok": False, "error": "RevenueCat ingress token required"}

        payload = json.loads(raw_body.decode("utf-8") or "{}")
        ev = payload.get("event") or payload
        event_id = str(ev.get("id") or hashlib.sha256(raw_body).hexdigest()[:24])
        event_type = str(ev.get("type") or "RC_UNKNOWN")
        price = float(ev.get("price_in_purchased_currency") or ev.get("price") or 0.0)
        currency = str(ev.get("currency") or "USD").upper()
        amount_cents = int(round(price * 100))
        product_id = str(ev.get("product_id") or ev.get("app_id") or "ios-app")

        summary = f"RevenueCat {event_type}: {price:.2f} {currency} ({product_id})"
        inserted = self.store.record_event(
            event_uid=f"rc:{event_id}",
            source="revenuecat",
            event_type=event_type,
            amount_cents=amount_cents,
            currency=currency,
            product_slug=product_id,
            summary=summary,
            payload=payload,
        )
        notable = event_type in {"INITIAL_PURCHASE", "RENEWAL", "BILLING_ISSUE", "REFUND", "UNCANCELLATION"}
        if inserted and notable and (amount_cents != 0 or event_type == "BILLING_ISSUE"):
            self.notify_fn(
                "App Subscription (RevenueCat)",
                f"{event_type} ({product_id}): {price:.2f} {currency}",
                "finance",
                "warning" if event_type in {"BILLING_ISSUE", "REFUND"} else "info",
            )
        return 200, {"ok": True, "inserted": inserted}

    def handle_appstore(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        if not check_shared_bearer(headers, query, extra_secret=APPSTORE_WEBHOOK_TOKEN):
            return 401, {"ok": False, "error": "Unauthorized App Store webhook"}
        payload = json.loads(raw_body.decode("utf-8") or "{}")
        decoded = decode_jws_payload_unverified(str(payload.get("signedPayload") or "")) if "signedPayload" in payload else payload
        notif_uuid = str(decoded.get("notificationUUID") or hashlib.sha256(raw_body).hexdigest()[:24])
        ntype = str(decoded.get("notificationType") or "ASSN_EVENT")
        subtype = str(decoded.get("subtype") or "")
        label = f"{ntype}:{subtype}" if subtype else ntype
        inserted = self.store.record_event(
            event_uid=f"asc:{notif_uuid}",
            source="appstore",
            event_type=label,
            summary=f"App Store {label}",
            payload=decoded or payload,
        )
        if inserted and ntype in {"SUBSCRIBED", "DID_FAIL_TO_RENEW", "REFUND", "REVOKE"}:
            self.notify_fn("App Store Event", f"{label} received", "finance", "info")
        return 200, {"ok": True, "inserted": inserted}

    def handle_sentry(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        sig = headers.get("Sentry-Hook-Signature") or ""
        if SENTRY_CLIENT_SECRET and sig:
            if not verify_sentry_signature(raw_body, sig, SENTRY_CLIENT_SECRET):
                return 401, {"ok": False, "error": "Invalid Sentry-Hook-Signature"}
        elif not check_shared_bearer(headers, query, extra_secret=SENTRY_CLIENT_SECRET):
            return 401, {"ok": False, "error": "Unauthorized Sentry webhook"}

        payload = json.loads(raw_body.decode("utf-8") or "{}")
        data = payload.get("data") or {}
        issue = data.get("issue") or data.get("error") or payload
        issue_id = str(issue.get("id") or issue.get("event_id") or hashlib.sha256(raw_body).hexdigest()[:20])
        title = str(issue.get("title") or payload.get("message") or "Production error")
        project = str((issue.get("project") or {}).get("slug") or payload.get("project_slug") or "app")
        level = str(issue.get("level") or "error").lower()

        inserted = self.store.record_event(
            event_uid=f"sentry:{issue_id}:{int(time.time() // 60)}",
            source="sentry",
            event_type=f"issue.{level}",
            product_slug=project,
            severity="critical" if level == "fatal" else "warning",
            summary=f"[{project}] {title}",
            payload=payload,
        )
        fp = f"sentry:{project}:{hashlib.sha256(title.encode('utf-8')).hexdigest()[:16]}"
        if level in {"fatal", "error"} and self.store.should_alert_incident(
            fingerprint=fp, source="sentry", new_status="down", title=title
        ):
            self.notify_fn(
                f"Sentry {level.upper()} ({project})",
                f"{title}. Ready to inspect stacktrace and patch.",
                "ops",
                "critical" if level == "fatal" else "warning",
            )
        return 200, {"ok": True, "inserted": inserted}

    def handle_github(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        sig = headers.get("X-Hub-Signature-256") or ""
        if GITHUB_WEBHOOK_SECRET:
            if not verify_github_signature(raw_body, sig, GITHUB_WEBHOOK_SECRET):
                return 401, {"ok": False, "error": "Invalid X-Hub-Signature-256"}
        elif not check_shared_bearer(headers, query):
            return 401, {"ok": False, "error": "Unauthorized GitHub webhook"}

        gh_event = (headers.get("X-GitHub-Event") or "push").lower()
        delivery_id = headers.get("X-GitHub-Delivery") or hashlib.sha256(raw_body).hexdigest()[:24]
        payload = json.loads(raw_body.decode("utf-8") or "{}")
        repo = str((payload.get("repository") or {}).get("name") or "repo")

        inserted = self.store.record_event(
            event_uid=f"gh:{delivery_id}",
            source="github",
            event_type=gh_event,
            product_slug=repo,
            summary=f"GitHub {gh_event} on {repo}",
            payload=payload,
        )
        verdict = ""
        if gh_event == "workflow_job":
            self.remember_workflow_job(payload, repo)
        elif gh_event == "workflow_run":
            verdict = self.process_workflow_run(payload, repo)
        resp: dict[str, Any] = {"ok": True, "inserted": inserted}
        if verdict:
            resp["ci"] = verdict
        return 200, resp

    def remember_workflow_job(self, payload: dict[str, Any], repo: str) -> None:
        """Stores a finished job outcome so the later `workflow_run` needs no API call."""
        job = payload.get("workflow_job") or {}
        run_id = str(job.get("run_id") or "")
        if not run_id or str(job.get("status") or "").lower() != "completed":
            return
        attempt = int(job.get("run_attempt") or 1)
        flat = normalize_ci_job(job)
        flat["job_id"] = str(job.get("id") or flat["name"])
        self.store.record_ci_job(run_id=run_id, run_attempt=attempt, job=flat)

        if not ci_job_is_real_failure(flat):
            return
        # Deliveries can overtake each other. If the run was already judged an
        # infrastructure failure and a genuinely failing job only shows up now,
        # page on this delivery instead of staying silent for good.
        silenced = self.store.get_event_payload(f"gh_ci_silent:{repo}:{run_id}:{attempt}")
        if silenced:
            self.alert_ci_failure(silenced, repo, f"Failing jobs: {flat['name']}.")

    def process_workflow_run(self, payload: dict[str, Any], repo: str) -> str:
        """Decides whether a finished run is worth a push. Returns the verdict."""
        wf = payload.get("workflow_run") or {}
        status = str(wf.get("status") or "completed").lower()
        if status != "completed":
            return "pending"
        branch = str(wf.get("head_branch") or "")
        if branch not in CI_BRANCHES:
            return "ignored_branch"

        conclusion = str(wf.get("conclusion") or "").lower()
        wf_name = str(wf.get("name") or "CI")
        fingerprint = f"gh_ci:{repo}:{branch}:{wf_name}"

        if conclusion == "success":
            if self.store.should_alert_incident(
                fingerprint=fingerprint, source="github", new_status="up", title=wf_name
            ):
                self.notify_fn(f"CI Recovered ({repo})", f"Workflow {wf_name} is green on {branch}.", "ops", "info")
                return "recovered"
            return "quiet_success"

        if conclusion not in {"failure", "startup_failure", "timed_out"}:
            return "ignored_conclusion"

        run_id = str(wf.get("id") or "")
        attempt = int(wf.get("run_attempt") or 1)
        jobs = extract_payload_ci_jobs(payload) or self.store.get_ci_jobs(run_id, attempt) or None
        verdict, reason = classify_workflow_run_failure(wf, jobs)

        if verdict == "real":
            self.alert_ci_failure(payload, repo, reason)
            return "real"
        if verdict == "infrastructure":
            self.remember_silenced_run(payload, repo, reason)
            return "infrastructure"

        # Nothing conclusive in the delivery. Answer the webhook now and resolve
        # the jobs on a worker, so GitHub never waits on api.github.com.
        jobs_url = str(wf.get("jobs_url") or "")
        self.defer_fn(lambda: self.resolve_ci_failure(payload, repo, jobs_url))
        return "deferred"

    def resolve_ci_failure(self, payload: dict[str, Any], repo: str, jobs_url: str) -> str:
        """Background step: ask GitHub for the jobs, then decide once."""
        wf = payload.get("workflow_run") or {}
        try:
            jobs = self.jobs_fetch_fn(jobs_url) if jobs_url else None
        except Exception:
            jobs = None
        if jobs is None:
            self.alert_ci_failure(payload, repo, "Job outcomes unavailable, open the run to see why.")
            return "real"
        verdict, reason = classify_workflow_run_failure(wf, jobs)
        if verdict == "infrastructure":
            self.remember_silenced_run(payload, repo, reason)
            return "infrastructure"
        self.alert_ci_failure(payload, repo, reason)
        return "real"

    def remember_silenced_run(self, payload: dict[str, Any], repo: str, reason: str) -> None:
        """Keeps a silenced run around so a late failing job can still page."""
        wf = payload.get("workflow_run") or {}
        run_id = str(wf.get("id") or "")
        attempt = int(wf.get("run_attempt") or 1)
        self.store.record_event(
            event_uid=f"gh_ci_silent:{repo}:{run_id}:{attempt}",
            source="github",
            event_type="ci_infrastructure_failure",
            product_slug=repo,
            severity="info",
            summary=f"Silenced infrastructure failure for {repo} run {run_id}: {reason}",
            payload=payload,
        )

    def alert_ci_failure(self, payload: dict[str, Any], repo: str, reason: str) -> bool:
        """One push per run attempt, then one push per workflow per cooldown."""
        wf = payload.get("workflow_run") or {}
        branch = str(wf.get("head_branch") or "main")
        wf_name = str(wf.get("name") or "CI")
        run_id = str(wf.get("id") or "")
        attempt = int(wf.get("run_attempt") or 1)
        fingerprint = f"gh_ci:{repo}:{branch}:{wf_name}"

        if not self.store.record_event(
            event_uid=f"gh_ci_alert:{repo}:{run_id}:{attempt}",
            source="github",
            event_type="ci_failure_alert",
            product_slug=repo,
            severity="warning",
            summary=f"CI failure alert for {repo} run {run_id} attempt {attempt}",
            payload={"run_id": run_id, "attempt": attempt, "reason": reason},
        ):
            return False
        if not self.store.should_alert_incident(
            fingerprint=fingerprint, source="github", new_status="down", title=wf_name
        ):
            return False

        attempt_note = f" Attempt {attempt}." if attempt > 1 else ""
        url = str(wf.get("html_url") or "")
        body = ascii_only(f"Workflow {wf_name} failed on {branch}.{attempt_note} {reason} {url}".strip())
        self.notify_fn(f"CI Failed ({repo})", body, "ops", "warning")
        return True

    def handle_uptime(self, raw_body: bytes, headers: Any, query: dict[str, list[str]]) -> tuple[int, dict[str, Any]]:
        if not check_shared_bearer(headers, query):
            return 401, {"ok": False, "error": "Unauthorized uptime webhook"}
        payload = json.loads(raw_body.decode("utf-8") or "{}")
        heartbeat = payload.get("heartbeat") or {}
        monitor = payload.get("monitor") or {}
        name = str(monitor.get("name") or payload.get("title") or payload.get("service") or "Service")
        raw_status = heartbeat.get("status")
        msg = str(heartbeat.get("msg") or payload.get("msg") or payload.get("message") or "").strip()

        # Uptime Kuma: status 0 = DOWN, 1 = UP. Generic/Beszel: check status/state strings.
        state_str = str(payload.get("status") or payload.get("state") or "").lower()
        is_down = (raw_status == 0) or state_str in {"down", "critical", "alert", "firing", "error"}
        is_up = (raw_status == 1) or state_str in {"up", "resolved", "ok", "normal"}

        fp = f"uptime:{name.lower()}"
        event_uid = f"uptime:{fp}:{int(time.time())}:{raw_status}"
        self.store.record_event(
            event_uid=event_uid,
            source="uptime",
            event_type="down" if is_down else ("up" if is_up else "notice"),
            product_slug=name,
            severity="critical" if is_down else "info",
            summary=f"{name}: {msg or state_str}",
            payload=payload,
        )
        if is_down and self.store.should_alert_incident(
            fingerprint=fp, source="uptime", new_status="down", title=name, cooldown_sec=1800
        ):
            detail = f"{name} is unreachable ({msg})." if msg else f"{name} is unreachable."
            self.notify_fn(f"Outage: {name}", detail, "ops", "critical")
        elif is_up and self.store.should_alert_incident(
            fingerprint=fp, source="uptime", new_status="up", title=name
        ):
            self.notify_fn(f"Recovered: {name}", f"{name} is back online.", "ops", "info")
        return 200, {"ok": True}


def make_handler(app: WebhookHubApp) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            return

        def _send_json(self, code: int, obj: dict[str, Any]) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/") or "/"
            query = parse_qs(parsed.query)
            if path in {"/health", "/webhooks/health"}:
                self._send_json(200, {"ok": True, "service": "agy-webhook-hub"})
                return
            if path in {"/summary", "/webhooks/summary"}:
                if not check_shared_bearer(self.headers, query):
                    self._send_json(401, {"ok": False, "error": "Unauthorized"})
                    return
                hours = int((query.get("hours") or ["24"])[0])
                self._send_json(200, app.store.get_summary(hours=hours))
                return
            self._send_json(404, {"ok": False, "error": "Not found"})

        def do_POST(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/")
            if path.startswith("/webhooks/"):
                route = path[len("/webhooks/") :]
            else:
                route = path.lstrip("/")
            query = parse_qs(parsed.query)
            length = int(self.headers.get("Content-Length") or "0")
            if length > 4 * 1024 * 1024:
                self._send_json(413, {"ok": False, "error": "Payload too large"})
                return
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            try:
                if route == "paddle":
                    code, resp = app.handle_paddle(raw_body, self.headers, query)
                elif route == "revenuecat":
                    code, resp = app.handle_revenuecat(raw_body, self.headers, query)
                elif route == "appstore":
                    code, resp = app.handle_appstore(raw_body, self.headers, query)
                elif route == "sentry":
                    code, resp = app.handle_sentry(raw_body, self.headers, query)
                elif route == "github":
                    code, resp = app.handle_github(raw_body, self.headers, query)
                elif route in {"uptime", "kuma", "beszel"}:
                    code, resp = app.handle_uptime(raw_body, self.headers, query)
                else:
                    code, resp = 404, {"ok": False, "error": f"Unknown webhook route: {route}"}
            except json.JSONDecodeError:
                code, resp = 400, {"ok": False, "error": "Malformed JSON body"}
            except Exception as exc:
                code, resp = 500, {"ok": False, "error": f"Internal error: {type(exc).__name__}"}
            self._send_json(code, resp)

    return Handler


def main() -> None:
    store = WebhookLedgerStore(DB_PATH)
    app = WebhookHubApp(store=store)
    server = ThreadingHTTPServer((WEBHOOK_BIND, WEBHOOK_PORT), make_handler(app))
    print(f"[agy-webhook-hub] listening on http://{WEBHOOK_BIND}:{WEBHOOK_PORT} (db={DB_PATH})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
