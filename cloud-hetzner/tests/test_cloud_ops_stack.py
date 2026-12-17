import hashlib
import hmac
import json
import tempfile
import time
import unittest
from pathlib import Path
import sys

CLOUD_DIR = Path(__file__).resolve().parent.parent
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

import agy_webhook_hub as wh
import agy_doc_ocr_worker as ocr


class CloudOpsStackTests(unittest.TestCase):
    def test_lifelog_sanitizer_strips_html_and_long_dashes(self) -> None:
        raw = "<b>Alert</b> — server latency – high -- check <code>api</code>"
        cleaned = wh.sanitize_lifelog_text(raw)
        self.assertNotIn("<b>", cleaned)
        self.assertNotIn("<code>", cleaned)
        self.assertNotIn("\u2014", cleaned)
        self.assertNotIn("\u2013", cleaned)
        self.assertNotIn(" -- ", cleaned)
        self.assertIn("Alert", cleaned)

    def test_paddle_hmac_verification_and_revenue_rollup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = wh.WebhookLedgerStore(Path(tmp) / "events.sqlite")
            notifications = []
            app = wh.WebhookHubApp(
                store=store,
                notify_fn=lambda t, b, c, s: notifications.append((t, b, c, s)) or True,
            )

            secret = "pdl_ntfset_test_secret_123"
            old_secret = wh.PADDLE_WEBHOOK_SECRET
            wh.PADDLE_WEBHOOK_SECRET = secret
            try:
                body = json.dumps(
                    {
                        "notification_id": "ntf_01hxyz",
                        "event_type": "transaction.completed",
                        "data": {
                            "currency_code": "USD",
                            "custom_data": {"app": "vocaai"},
                            "details": {"totals": {"grand_total": "2900"}},
                        },
                    }
                ).encode("utf-8")
                ts = str(int(time.time()))
                sig = hmac.new(secret.encode("utf-8"), ts.encode("utf-8") + b":" + body, hashlib.sha256).hexdigest()

                code, resp = app.handle_paddle(body, {"Paddle-Signature": f"ts={ts};h1={sig}"}, {})
                self.assertEqual(code, 200)
                self.assertTrue(resp["inserted"])
                self.assertEqual(len(notifications), 1)
                self.assertIn("+29.00 USD", notifications[0][1])

                # Duplicate replay must be idempotent and emit zero duplicate Lifelog pushes
                code2, resp2 = app.handle_paddle(body, {"Paddle-Signature": f"ts={ts};h1={sig}"}, {})
                self.assertEqual(code2, 200)
                self.assertFalse(resp2["inserted"])
                self.assertEqual(len(notifications), 1)

                # Tampered signature must fail closed with 401
                bad_code, _ = app.handle_paddle(body, {"Paddle-Signature": f"ts={ts};h1=deadbeef"}, {})
                self.assertEqual(bad_code, 401)

                summary = store.get_summary(hours=24)
                self.assertEqual(summary["breakdown"][0]["total_cents"], 2900)
            finally:
                wh.PADDLE_WEBHOOK_SECRET = old_secret

    def test_uptime_suppresses_green_noise_and_alerts_only_real_outages_and_recovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = wh.WebhookLedgerStore(Path(tmp) / "events.sqlite")
            notifications = []
            app = wh.WebhookHubApp(
                store=store,
                notify_fn=lambda t, b, c, s: notifications.append((t, b, c, s)) or True,
            )
            old_tok = wh.WEBHOOK_INGRESS_TOKEN
            wh.WEBHOOK_INGRESS_TOKEN = "test_ingress_token_abc"
            headers = {"Authorization": "Bearer test_ingress_token_abc"}
            try:
                # 1. Routine UP check when never down -> 0 notifications
                up_body = json.dumps({"monitor": {"name": "vocaai.app"}, "heartbeat": {"status": 1, "msg": "200 OK"}}).encode()
                app.handle_uptime(up_body, headers, {})
                self.assertEqual(len(notifications), 0)

                # 2. Outage DOWN -> 1 critical notification
                down_body = json.dumps({"monitor": {"name": "vocaai.app"}, "heartbeat": {"status": 0, "msg": "502 Bad Gateway"}}).encode()
                app.handle_uptime(down_body, headers, {})
                self.assertEqual(len(notifications), 1)
                self.assertEqual(notifications[0][3], "critical")

                # 3. Repeated DOWN within cooldown -> suppressed
                app.handle_uptime(down_body, headers, {})
                self.assertEqual(len(notifications), 1)

                # 4. Recovery UP after outage -> 1 recovery notification
                app.handle_uptime(up_body, headers, {})
                self.assertEqual(len(notifications), 2)
                self.assertIn("Recovered", notifications[1][0])
            finally:
                wh.WEBHOOK_INGRESS_TOKEN = old_tok

    def test_doc_ocr_metadata_extracts_multilingual_amounts_and_deadlines(self) -> None:
        sample = """
        INVOICE #2026-889
        Total Amount: $1,450.00
        Secondary Fee: 2,500,000 VND
        Valid until: 2027-03-15
        Действителен до: 28.04.2027
        """
        meta = ocr.extract_structured_metadata(sample)
        self.assertIn("1,450.00 USD", meta["amounts"])
        self.assertIn("2,500,000 VND", meta["amounts"])
        self.assertIn("2027-03-15", meta["deadlines"])
        self.assertIn("2027-04-28", meta["deadlines"])

    def test_searxng_and_dagu_configs_obey_platform_ban_guard_laws(self) -> None:
        searx_cfg = (CLOUD_DIR / "searxng" / "settings.yml").read_text(encoding="utf-8")
        self.assertIn("name: instagram", searx_cfg)
        self.assertIn("disabled: true", searx_cfg)

        for dag_path in (CLOUD_DIR / "dags").glob("*.yaml"):
            content = dag_path.read_text(encoding="utf-8")
            self.assertNotIn("loginov.ai", content)
            for forbidden in ("x.com", "twitter.com", "linkedin.com", "instagram.com", "facebook.com", "threads.com"):
                self.assertNotIn(forbidden, content)


if __name__ == "__main__":
    unittest.main()
