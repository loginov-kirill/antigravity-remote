"""Tests for the embedded web dashboard (`agy_bridge_web.py`)."""

import sys
import unittest
from pathlib import Path

CLOUD_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

from agy_bridge_web import render_dashboard_html  # noqa: E402


class BridgeWebDashboardTests(unittest.TestCase):
    def test_design_system_and_dom_ids(self) -> None:
        html = render_dashboard_html({})
        # Dark & Light tokens + dual theme key sync
        for expected in (
            '[data-theme="dark"]',
            '[data-theme="light"]',
            "--sb-bg: #0d1117",
            "--sb-panel: #010409",
            "--sb-surface: #0d1117",
            "--sb-bg: #ffffff",
            "--sb-surface: #ffffff",
            "--sb-surface-elevated: #f6f8fa",
            "--sb-primary-bg:",
            "--sb-primary-fg:",
            "hq_theme",
            "sysarch_theme",
            "JetBrains+Mono",
            "Inter",
            "BRG",
            "Cloud Bridge",
            'placeholder="Message Cloud Agent..."',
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

    def test_page_stands_alone_without_optional_settings(self) -> None:
        html = render_dashboard_html({})
        self.assertNotIn("@@", html)
        self.assertNotIn("__hq_dock.js", html)
        self.assertNotIn("__hq_theme.css", html)
        self.assertNotIn("Return to HQ", html)
        self.assertNotIn("All HQ Boards", html)
        self.assertIn('<a href="/" class="topbar-brand" title="Cloud Bridge">', html)
        self.assertIn("grid-template-columns: repeat(3, minmax(0, 1fr))", html)

    def test_optional_settings_add_links_label_and_dock(self) -> None:
        html = render_dashboard_html(
            {
                "BRIDGE_HQ_URL": "https://hq.example.com",
                "BRIDGE_WEB_LABEL": "bridge.example.com",
                "BRIDGE_DOCK_HOST_SUFFIX": ".example.com",
            }
        )
        self.assertNotIn("@@", html)
        self.assertEqual(html.count('href="https://hq.example.com"'), 4)
        self.assertIn("bridge.example.com</span>", html)
        self.assertIn('hostname.endsWith(".example.com")', html)
        self.assertIn("/__hq_dock.js", html)
        self.assertIn("/__hq_theme.css", html[: html.index("</head>")])
        self.assertIn("grid-template-columns: repeat(4, minmax(0, 1fr))", html)

    def test_settings_are_escaped_and_bad_urls_ignored(self) -> None:
        html = render_dashboard_html(
            {
                "BRIDGE_HQ_URL": "javascript:alert(1)",
                "BRIDGE_WEB_LABEL": "<b>x</b>",
                "BRIDGE_DOCK_HOST_SUFFIX": "</script><script>",
            }
        )
        self.assertNotIn("javascript:alert", html)
        self.assertNotIn("<b>x</b>", html)
        self.assertNotIn("</script><script>", html)


if __name__ == "__main__":
    unittest.main()
