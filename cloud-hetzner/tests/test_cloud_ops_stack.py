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
from agy_bridge_web import MOBILE_WEB_DASHBOARD_HTML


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

    def test_bridge_web_dashboard_and_hq_dock_design_system(self) -> None:
        html = MOBILE_WEB_DASHBOARD_HTML
        # Dark & Light SystemBlocks tokens + dual theme key sync
        for expected in (
            '[data-theme="dark"]',
            '[data-theme="light"]',
            "--sb-bg: #0d0e11",
            "--sb-panel: #14161b",
            "--sb-surface: #181b21",
            "--sb-bg: #f7f7f5",
            "--sb-surface: #ffffff",
            "--sb-surface-elevated: #f5f6f8",
            "--sb-primary-bg:",
            "--sb-primary-fg:",
            "hq_theme",
            "sysarch_theme",
            "JetBrains+Mono",
            "Inter",
            "BRG",
            "Cloud Bridge",
            "bridge.hq.solotounicorn.com",
            "https://hq.solotounicorn.com",
            'placeholder="Message Cloud Agent..."',
            "/__hq_dock.js",
        ):
            self.assertIn(expected, html)

        # Forbidden legacy neon glow / provider-coupled copy
        self.assertNotIn("0 0 8px", html)
        self.assertNotIn("linear-gradient", html)
        self.assertNotIn("radial-gradient", html)
        self.assertNotIn("Message Antigravity on Hetzner...", html)

        # 100% required DOM IDs preserved
        required_ids = (
            "hostTitle",
            "connDot",
            "connLbl",
            "tab-active",
            "tab-projects",
            "labelBar",
            "content",
            "detail",
            "dProj",
            "dTitle",
            "stopBtn",
            "msgList",
            "promptBox",
            "newModal",
            "newProjSelect",
            "newCmdSelect",
            "newPromptBox",
        )
        for dom_id in required_ids:
            self.assertIn(f'id="{dom_id}"', html)

        # Theme-aware Shadow DOM HQ dock
        dock_js = (CLOUD_DIR / "hq-hub" / "dock.js").read_text(encoding="utf-8")
        for token in (
            "#181b21",
            "#111317",
            "#f3f4f6",
            "#ffffff",
            "#f1f2f5",
            "#111318",
            "MutationObserver",
            "attributeFilter",
            "data-theme",
            "hq_theme",
            "sysarch_theme",
            "addEventListener('storage'",
        ):
            self.assertIn(token, dock_js)

    def test_bootstrap_rerun_keeps_ssh_private_and_caddy_survives_reboot(self) -> None:
        bootstrap = (CLOUD_DIR / "bootstrap_hetzner_ubuntu.sh").read_text(encoding="utf-8")
        addons = (CLOUD_DIR / "deploy_cloud_ops_addons.sh").read_text(encoding="utf-8")

        # Public port 22 may only be opened on the branch where Tailscale is not up yet.
        self.assertEqual(bootstrap.count("ufw allow 22"), 1)
        tailscale_check = bootstrap.index("addr show dev tailscale0")
        open_ssh = bootstrap.index("ufw allow 22/tcp")
        firewall_on = bootstrap.index("ufw --force enable")
        self.assertLess(bootstrap.index("ufw --force reset"), tailscale_check)
        self.assertLess(tailscale_check, open_ssh)
        self.assertLess(open_ssh, firewall_on)
        guarded = bootstrap[tailscale_check:open_ssh]
        self.assertIn("ufw allow in on tailscale0", guarded)
        self.assertIn("else", guarded)

        # Caddy binds the Tailscale address, so it must order after tailscaled and retry.
        drop_in = bootstrap[bootstrap.index("caddy.service.d/10-tailscale-order.conf"):]
        drop_in = drop_in[: drop_in.index("systemctl daemon-reload")]
        for directive in (
            "After=tailscaled.service",
            "Wants=tailscaled.service",
            "StartLimitIntervalSec=0",
            "Restart=on-failure",
        ):
            self.assertIn(directive, drop_in)

        # The lockdown helper closes port 22 first, then makes OpenSSH key-only,
        # and only reloads sshd after the config test passes.
        lockdown = addons[addons.index("cloud-tailscale-lockdown <<'TSLOCK'"):]
        lockdown = lockdown[: lockdown.index("\nTSLOCK\n")]
        close_port = lockdown.index("ufw delete allow 22/tcp")
        harden = lockdown.index("sshd_config.d/00-agy-hardening.conf")
        self.assertLess(close_port, harden)
        for directive in (
            "PasswordAuthentication no",
            "KbdInteractiveAuthentication no",
            "PermitRootLogin prohibit-password",
        ):
            self.assertIn(directive, lockdown)
        self.assertLess(lockdown.index("if sshd -t; then"), lockdown.index("systemctl reload ssh"))


if __name__ == "__main__":
    unittest.main()
