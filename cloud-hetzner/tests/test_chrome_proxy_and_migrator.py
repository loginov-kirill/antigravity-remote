#!/usr/bin/env python3
"""
Unit & Anti-Ban Compliance Tests for:
- `chrome_proxy_forwarder.py` (Always-On Fail-Closed Proxy Firewall & Residential ISP Auth Forwarder)
- `mcp_sidecar_migrator.py` (Non-macOS MCPs, Global `platform-ban-guard` Hooks, Sidecars & Cognee Linux Migrator)
- `agy_sidecar_scheduler.py` (All 7 Circuit-Breaker Files, Meta Blast-Radius, Corrupt-JSON Fail-Close & Cutover Fence)
"""

from __future__ import annotations

import asyncio
import base64
import datetime as dt
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, Dict, Tuple

CLOUD_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

from agy_sidecar_scheduler import (  # noqa: E402
    AgySidecarScheduler,
    SidecarDefinition,
    classify_sidecar_platforms,
    cron_matches_datetime,
    load_sidecar_definitions,
)
from chrome_proxy_forwarder import (  # noqa: E402
    FailClosedChromeProxyForwarder,
    is_protected_social_host,
)
from mcp_sidecar_migrator import (  # noqa: E402
    migrate_gemini_config_tree,
    patch_cognee_directory,
)


class ChromeProxyAndMigratorTestCase(unittest.IsolatedAsyncioTestCase):
    async def test_fail_closed_proxy_firewall_blocks_social_without_residential_proxy(self) -> None:
        # Start a tiny local HTTP server representing a non-social public doc/Flow endpoint
        async def _echo_http(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
            await r.readuntil(b"\r\n\r\n")
            w.write(b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nFLOW_OK")
            await w.drain()
            w.close()

        echo_srv = await asyncio.start_server(_echo_http, "127.0.0.1", 0)
        echo_port = echo_srv.sockets[0].getsockname()[1]

        fwd = FailClosedChromeProxyForwarder(
            bind_host="127.0.0.1",
            port=0,
            upstream_url="",
            host_public_ip="203.0.113.50",
        )
        host, port = await fwd.start(run_initial_probe=False)
        try:
            # 1. Verify `/__proxy_health__` reports unconfigured residential proxy
            r, w = await asyncio.open_connection(host, port)
            w.write(b"GET /__proxy_health__ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
            await w.drain()
            raw_h = await r.read(4096)
            w.close()
            health = json.loads(raw_h.split(b"\r\n\r\n", 1)[1])
            self.assertFalse(health["proxyConfigured"])
            self.assertFalse(health["exitIpVerifiedNonDatacenter"])

            # 2. Every protected social/messaging/marketplace domain MUST fail-close with 403
            for blocked_dom in (
                "x.com",
                "www.instagram.com",
                "threads.com",
                "www.linkedin.com",
                "www.facebook.com",
                "chat.zalo.me",
                "web.whatsapp.com",
                "www.chotot.com",
                "studio.youtube.com",
                "www.reddit.com",
            ):
                self.assertTrue(is_protected_social_host(blocked_dom))
                r2, w2 = await asyncio.open_connection(host, port)
                w2.write(f"CONNECT {blocked_dom}:443 HTTP/1.1\r\nHost: {blocked_dom}:443\r\n\r\n".encode("ascii"))
                await w2.drain()
                resp = await r2.read(2048)
                w2.close()
                self.assertIn(b"403 Forbidden", resp, f"Expected 403 fail-close for {blocked_dom}")

            # 3. Non-social plain HTTP request succeeds
            r3, w3 = await asyncio.open_connection(host, port)
            w3.write(f"GET http://127.0.0.1:{echo_port}/test HTTP/1.1\r\nHost: 127.0.0.1:{echo_port}\r\nConnection: close\r\n\r\n".encode("ascii"))
            await w3.drain()
            resp_ok = await r3.read(2048)
            w3.close()
            self.assertIn(b"200 OK", resp_ok)
            self.assertIn(b"FLOW_OK", resp_ok)
        finally:
            await fwd.stop()
            echo_srv.close()
            await echo_srv.wait_closed()

    async def test_proxy_firewall_authenticated_upstream_and_datacenter_ip_guard(self) -> None:
        # Target mock server
        async def _target_srv(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
            data = await r.read(256)
            if b"PING_TUNNEL" in data:
                w.write(b"PONG_VIA_ISP")
                await w.drain()
            w.close()

        target = await asyncio.start_server(_target_srv, "127.0.0.1", 0)
        target_port = target.sockets[0].getsockname()[1]

        seen_auth_headers: list[str] = []

        # Mock upstream residential HTTP CONNECT proxy requiring Basic Auth `ispuser:isppass`
        async def _upstream_proxy(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
            head = (await r.readuntil(b"\r\n\r\n")).decode("latin-1")
            expected_b64 = base64.b64encode(b"ispuser:isppass").decode("ascii")
            for line in head.split("\r\n"):
                if line.lower().startswith("proxy-authorization:"):
                    seen_auth_headers.append(line.split(":", 1)[1].strip())
            if f"Basic {expected_b64}" not in head:
                w.write(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
                await w.drain()
                w.close()
                return
            w.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await w.drain()
            tr, tw = await asyncio.open_connection("127.0.0.1", target_port)
            chunk = await r.read(256)
            tw.write(chunk)
            await tw.drain()
            reply = await tr.read(256)
            w.write(reply)
            await w.drain()
            tw.close()
            w.close()

        up_srv = await asyncio.start_server(_upstream_proxy, "127.0.0.1", 0)
        up_port = up_srv.sockets[0].getsockname()[1]

        fwd = FailClosedChromeProxyForwarder(
            bind_host="127.0.0.1",
            port=0,
            upstream_url=f"http://ispuser:isppass@127.0.0.1:{up_port}",
            host_public_ip="203.0.113.50",
        )
        host, port = await fwd.start(run_initial_probe=False)
        try:
            # A. Before exit IP is verified non-datacenter, protected social domain MUST fail-close with 503
            fwd.exit_ip_verified_non_datacenter = False
            r1, w1 = await asyncio.open_connection(host, port)
            w1.write(b"CONNECT www.instagram.com:443 HTTP/1.1\r\nHost: www.instagram.com:443\r\n\r\n")
            await w1.drain()
            resp_503 = await r1.read(2048)
            w1.close()
            self.assertIn(b"503 Service Unavailable", resp_503)

            # A2. If host datacenter IP is unknown (`host_public_ip == ""`), refresh_egress_verification() MUST fail-close
            unknown_host_fwd = FailClosedChromeProxyForwarder(
                bind_host="127.0.0.1",
                port=0,
                upstream_url=f"http://user1:secretpass@127.0.0.1:{up_port}",
                host_public_ip="",
            )
            async def _fake_probe(via_upstream: bool) -> str:
                return "84.152.44.19" if via_upstream else ""
            unknown_host_fwd._probe_plain_http_ip = _fake_probe  # type: ignore[method-assign]
            health_unknown = await unknown_host_fwd.refresh_egress_verification()
            self.assertFalse(health_unknown["exitIpVerifiedNonDatacenter"])
            self.assertFalse(unknown_host_fwd._check_domain_allowed("www.instagram.com")[0])
            self.assertIn("Host datacenter public IP unknown", str(health_unknown["lastError"]))

            # B. Once residential exit IP != host datacenter IP is verified, CONNECT tunnels with Basic Auth
            fwd.upstream_healthy = True
            fwd.upstream_exit_ip = "84.152.44.19"
            fwd.exit_ip_verified_non_datacenter = True

            r2, w2 = await asyncio.open_connection(host, port)
            w2.write(b"CONNECT www.instagram.com:443 HTTP/1.1\r\nHost: www.instagram.com:443\r\n\r\n")
            await w2.drain()
            est = await r2.readuntil(b"\r\n\r\n")
            self.assertIn(b"200 Connection Established", est)
            w2.write(b"PING_TUNNEL")
            await w2.drain()
            tunneled = await r2.read(256)
            w2.close()
            self.assertEqual(tunneled, b"PONG_VIA_ISP")
            self.assertTrue(len(seen_auth_headers) >= 1)

            # C. When upstream proxy drops, fail-close with 502 (ZERO direct fallback!)
            up_srv.close()
            await up_srv.wait_closed()
            r3, w3 = await asyncio.open_connection(host, port)
            w3.write(b"CONNECT www.instagram.com:443 HTTP/1.1\r\nHost: www.instagram.com:443\r\n\r\n")
            await w3.drain()
            resp_502 = await r3.read(2048)
            w3.close()
            self.assertIn(b"502 Bad Gateway", resp_502)
        finally:
            await fwd.stop()
            target.close()
            await target.wait_closed()

    def test_mcp_hooks_sidecars_and_cognee_migration(self) -> None:
        with tempfile.TemporaryDirectory(prefix="agy_migrator_test_") as tmp:
            root = Path(tmp)
            src_cfg = root / "mac_gemini_config"
            dst_cfg = root / "linux_gemini_config"
            dst_cli = root / "linux_agy_cli"
            cognee_dir = root / "cognee-memory"

            (src_cfg / "projects").mkdir(parents=True)
            (src_cfg / "sidecars" / "daily-gmail-triage").mkdir(parents=True)
            (src_cfg / "sidecars" / "daily-health-sync").mkdir(parents=True)
            (src_cfg / "sidecars" / "instagram-feed-radar").mkdir(parents=True)
            cognee_dir.mkdir(parents=True)

            mac_home = "/Users/testfounder"
            linux_home = "/home/agy"

            (src_cfg / "mcp_config.json").write_text(
                json.dumps(
                    {
                        "mcpServers": {
                            "google_flow": {"command": f"{mac_home}/Projects/social-media/.venv/bin/flow-mcp", "args": []},
                            "telegram": {
                                "command": f"{mac_home}/Projects/telegram-tdlib-manager/.venv/bin/python",
                                "args": [f"{mac_home}/Projects/telegram-tdlib-manager/mcp_server.py"],
                            },
                            "cognee": {"command": f"{mac_home}/.gemini/antigravity/scratch/cognee-memory/run_mcp.sh", "args": []},
                            "whatsapp": {
                                "command": f"{mac_home}/.local/bin/node",
                                "args": [f"{mac_home}/.gemini/antigravity/scratch/whatsapp-mcp/src/whatsapp_mcp.mjs"],
                            },
                            "hn_reddit": {
                                "command": f"{mac_home}/.local/bin/node",
                                "args": [f"{mac_home}/Projects/social-media/scripts/hn_reddit_mcp.js"],
                            },
                            "lifelog": {"command": "/usr/bin/python3", "args": [f"{mac_home}/Projects/lifelog/mac-daemon/lifelog_mcp.py"]},
                            "day_copilot": {"command": "/usr/bin/python3", "args": [f"{mac_home}/Projects/day-copilot/day_copilot/mcp_server.py"]},
                            "iphone": {
                                "command": f"{mac_home}/.local/bin/node",
                                "args": [f"{mac_home}/.gemini/antigravity/scratch/iphone-mcp/src/iphone_mcp.mjs"],
                                "env": {"DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer"},
                            },
                        }
                    }
                ),
                encoding="utf-8",
            )

            (src_cfg / "hooks.json").write_text(
                json.dumps(
                    {
                        "global-browser-recorder": {
                            "enabled": True,
                            "PreToolUse": [
                                {
                                    "matcher": "browser_.*",
                                    "hooks": [
                                        {
                                            "type": "command",
                                            "command": f"{mac_home}/.local/bin/node {mac_home}/Projects/social-media/browser-recorder/antigravity_hook.mjs PreToolUse",
                                        }
                                    ],
                                }
                            ],
                        }
                    }
                ),
                encoding="utf-8",
            )

            (src_cfg / "projects" / "p1.json").write_text(
                json.dumps({"id": "p1", "name": "lifelog", "projectResources": {"resources": [{"folderUri": f"file://{mac_home}/Projects/lifelog"}]}}),
                encoding="utf-8",
            )

            for sc_name, prompt in (
                ("daily-gmail-triage", f"Triage Gmail in {mac_home}/.gemini/antigravity/scratch/gmail-triage"),
                ("daily-health-sync", "Sync Apple Health XML"),
                ("instagram-feed-radar", f"Scan IG feed in {mac_home}/Projects/social-media"),
            ):
                (src_cfg / "sidecars" / sc_name / "sidecar.json").write_text(
                    json.dumps({"builtin": "schedule", "args": ["CRON_TZ=Asia/Ho_Chi_Minh 0 9 * * *", "agentapi", "new-conversation", "--", prompt]}),
                    encoding="utf-8",
                )

            (cognee_dir / "nightly_sync.sh").write_text(
                f'#!/usr/bin/env bash\nBASE_DIR="{mac_home}/.gemini/antigravity/scratch/cognee-memory"\n'
                'LOG_SIZE=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)\n'
                'export DYLD_FALLBACK_LIBRARY_PATH="$BASE_DIR/.venv/lib/psycopg2/.dylibs"\n',
                encoding="utf-8",
            )

            summary = migrate_gemini_config_tree(
                src_config_dir=src_cfg,
                dst_config_dir=dst_cfg,
                mac_home=mac_home,
                linux_home=linux_home,
                dst_cli_dir=dst_cli,
            )
            patched = patch_cognee_directory(cognee_dir, mac_home=mac_home, linux_home=linux_home)

            self.assertIn("iphone", summary["excluded_mcps"])
            self.assertIn("daily-health-sync", summary["excluded_sidecars"])
            self.assertEqual(patched, ["nightly_sync.sh"])

            out_mcp = json.loads((dst_cfg / "mcp_config.json").read_text(encoding="utf-8"))["mcpServers"]
            self.assertNotIn("iphone", out_mcp)
            self.assertEqual(out_mcp["whatsapp"]["command"], "/usr/bin/node")
            self.assertIn(linux_home, out_mcp["google_flow"]["command"])
            self.assertEqual(
                out_mcp["google_flow"]["env"]["FLOW_CHROME_EXECUTABLE"],
                f"{linux_home}/Projects/antigravity-remote/cloud-hetzner/chrome_failclosed_launcher.sh",
            )
            self.assertEqual(
                out_mcp["hn_reddit"]["env"]["FLOW_CHROME_EXECUTABLE"],
                f"{linux_home}/Projects/antigravity-remote/cloud-hetzner/chrome_failclosed_launcher.sh",
            )
            self.assertEqual(out_mcp["lifelog"]["env"]["LIFELOG_APP_SUPPORT_DIR"], "/var/lib/antigravity-cloud/lifelog")
            self.assertEqual(out_mcp["telegram"]["env"]["TDLIB_RPC_ENABLED"], "1")
            self.assertTrue((dst_cli / "mcp_config.json").is_file())

            out_hooks = json.loads((dst_cfg / "hooks.json").read_text(encoding="utf-8"))
            self.assertIn("platform-ban-guard", out_hooks)
            self.assertTrue(out_hooks["platform-ban-guard"]["enabled"])
            pbg_cmd = out_hooks["platform-ban-guard"]["PreToolUse"][0]["hooks"][0]["command"]
            self.assertEqual(pbg_cmd, f"/usr/bin/node {linux_home}/Projects/social-media/scripts/platform_ban_guard_hook.mjs")

            patched_sh = (cognee_dir / "nightly_sync.sh").read_text(encoding="utf-8")
            self.assertNotIn(mac_home, patched_sh)
            self.assertIn("stat -c%s", patched_sh)
            self.assertNotIn("export DYLD_FALLBACK_LIBRARY_PATH=", patched_sh)

    async def test_sidecar_scheduler_all_7_circuit_breakers_meta_blast_radius_and_cutover_fence(self) -> None:
        # 1. Cron timezone check: 02:00 UTC == 09:00 Asia/Ho_Chi_Minh (+07:00)
        utc_dt = dt.datetime(2026, 12, 17, 2, 0, tzinfo=dt.timezone.utc)
        from zoneinfo import ZoneInfo

        self.assertTrue(cron_matches_datetime("0 9 * * *", utc_dt.astimezone(ZoneInfo("Asia/Ho_Chi_Minh"))))
        self.assertFalse(cron_matches_datetime("0 9 * * *", utc_dt))

        # 2. Classification inspects prompt & permissions even when slug is generic
        is_soc, plats = classify_sidecar_platforms(
            "morning-assistant",
            {"agent_permissions": {"allow": ["mcp(zalo/zalo_scan_inbox)"]}, "args": ["* * * * *", "Check Chotot & WhatsApp"]},
        )
        self.assertTrue(is_soc)
        self.assertEqual(plats, {"zalo", "chotot", "whatsapp"})

        with tempfile.TemporaryDirectory(prefix="agy_sched_test_") as tmp:
            root = Path(tmp)
            cfg_dir = root / "config"
            projects = root / "Projects"
            (cfg_dir / "sidecars" / "daily-gmail-triage").mkdir(parents=True)
            (cfg_dir / "sidecars" / "instagram-feed-radar").mkdir(parents=True)
            (cfg_dir / "sidecars" / "facebook-groups-responder").mkdir(parents=True)
            (cfg_dir / "sidecars" / "twitter-radar").mkdir(parents=True)

            for d in (
                projects / "social-media" / "twitter-x",
                projects / "social-media" / "linkedin",
                projects / "social-media" / "threads",
                projects / "social-media" / "instagram",
                projects / "social-media" / "archive" / "facebook",
                projects / "hcmc-gear-sale" / "config",
            ):
                d.mkdir(parents=True, exist_ok=True)

            (cfg_dir / "sidecars" / "daily-gmail-triage" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=UTC 0 2 * * *", "agentapi", "new-conversation", "--", "Triage Gmail via OAuth"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "instagram-feed-radar" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=UTC 0 2 * * *", "agentapi", "new-conversation", "--", "Scan Instagram feed"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "facebook-groups-responder" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=UTC 0 2 * * *", "agentapi", "new-conversation", "--", "Scan Facebook groups"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "twitter-radar" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=UTC 0 2 * * *", "agentapi", "new-conversation", "--", "Scan Twitter feed"]}),
                encoding="utf-8",
            )

            dispatched_prompts: list[str] = []

            async def _mock_bridge(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                head = await r.readuntil(b"\r\n\r\n")
                clen = 0
                for hl in head.decode("latin-1").split("\r\n"):
                    if hl.lower().startswith("content-length:"):
                        clen = int(hl.split(":", 1)[1].strip())
                body = json.loads((await r.readexactly(clen)).decode("utf-8"))
                dispatched_prompts.append(body["text"])
                resp = json.dumps({"ok": True, "chatId": f"chat-{len(dispatched_prompts)}"}).encode("utf-8")
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" + f"Content-Length: {len(resp)}\r\nConnection: close\r\n\r\n".encode("ascii") + resp)
                await w.drain()
                w.close()

            proxy_state: Dict[str, Any] = {
                "ok": True,
                "proxyConfigured": False,
                "upstreamHealthy": False,
                "exitIpVerifiedNonDatacenter": False,
                "upstreamExitIp": "",
            }

            async def _mock_proxy_health(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                await r.readuntil(b"\r\n\r\n")
                b = json.dumps(proxy_state).encode("utf-8")
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" + f"Content-Length: {len(b)}\r\nConnection: close\r\n\r\n".encode("ascii") + b)
                await w.drain()
                w.close()

            b_srv = await asyncio.start_server(_mock_bridge, "127.0.0.1", 0)
            b_port = b_srv.sockets[0].getsockname()[1]
            p_srv = await asyncio.start_server(_mock_proxy_health, "127.0.0.1", 0)
            p_port = p_srv.sockets[0].getsockname()[1]

            try:
                sched = AgySidecarScheduler(
                    gemini_config_dir=cfg_dir,
                    projects_root=projects,
                    bridge_url=f"http://127.0.0.1:{b_port}",
                    proxy_health_url=f"http://127.0.0.1:{p_port}/__proxy_health__",
                    enable_social_sidecars=False,
                    jitter_fn=lambda lo, hi: 1217,  # 20m 17s deterministic non-round jitter
                )

                # Tick 1: `ENABLE_SOCIAL_SIDECARS=0` -> Gmail OAuth runs, all social sidecars paused!
                evs = await sched.tick_once(utc_dt)
                by_id = {e["sidecarId"]: e["decision"] for e in evs}
                self.assertEqual(by_id["daily-gmail-triage"], "DISPATCHED")
                self.assertEqual(by_id["instagram-feed-radar"], "PAUSED_SOCIAL_SIDECARS_DISABLED")

                # Enable social sidecars WITHOUT verified proxy -> `PAUSED_NO_VERIFIED_RESIDENTIAL_PROXY`
                sched.enable_social_sidecars = True
                defs = {d.sidecar_id: d for d in load_sidecar_definitions(cfg_dir)}
                res_no_proxy = await sched.evaluate_and_dispatch(defs["instagram-feed-radar"])
                self.assertEqual(res_no_proxy["decision"], "PAUSED_NO_VERIFIED_RESIDENTIAL_PROXY")

                # Turn proxy IP green WITHOUT ASN/Org metadata -> MUST STILL FAIL CLOSED (`Law #9`)!
                proxy_state.update(
                    {
                        "proxyConfigured": True,
                        "upstreamHealthy": True,
                        "exitIpVerifiedNonDatacenter": True,
                        "hostPublicIp": "93.184.216.34",
                        "upstreamExitIp": "84.152.44.19",
                    }
                )
                res_missing_asn = await sched.evaluate_and_dispatch(defs["instagram-feed-radar"])
                self.assertEqual(res_missing_asn["decision"], "PAUSED_NO_VERIFIED_RESIDENTIAL_PROXY")

                # Turn proxy green WITH verified non-datacenter residential ISP ASN/Org
                proxy_state.update(
                    {
                        "hostPublicAsn": "AS51167",
                        "upstreamAsn": "AS3320",
                        "upstreamOrg": "Deutsche Telekom AG",
                    }
                )

                for init_guard in (
                    projects / "social-media" / "twitter-x" / "target_creators_and_limits.json",
                    projects / "social-media" / "linkedin" / "target_creators_and_limits.json",
                    projects / "social-media" / "threads" / "target_creators_and_limits.json",
                    projects / "social-media" / "archive" / "facebook" / "fb_automation_guard.json",
                    projects / "hcmc-gear-sale" / "config" / "fb_marketplace_guard.json",
                    projects / "hcmc-gear-sale" / ".platform_circuit_breaker.json",
                ):
                    init_guard.write_text(json.dumps({"maxDailyItems": 5}), encoding="utf-8")

                # Meta Shared Blast-Radius: Blocking `threads` MUST block `instagram-feed-radar`!
                threads_guard = projects / "social-media" / "threads" / "target_creators_and_limits.json"
                threads_guard.write_text(json.dumps({"automationBlocked": True, "automationBlockedReason": "Meta challenge"}), encoding="utf-8")
                res_meta = await sched.evaluate_and_dispatch(defs["instagram-feed-radar"])
                self.assertEqual(res_meta["decision"], "PAUSED_CIRCUIT_BREAKER")
                self.assertIn("threads", res_meta["detail"])

                # Marketplace Blast-Radius: Blocking `fb_marketplace_guard.json` MUST block `facebook-groups-responder`!
                fb_mp_guard = projects / "hcmc-gear-sale" / "config" / "fb_marketplace_guard.json"
                fb_mp_guard.write_text(json.dumps({"blocked": True, "reason": "Marketplace lock"}), encoding="utf-8")
                res_fb = await sched.evaluate_and_dispatch(defs["facebook-groups-responder"])
                self.assertEqual(res_fb["decision"], "PAUSED_CIRCUIT_BREAKER")

                # Corrupt Guard JSON = Fail-Closed!
                tw_guard = projects / "social-media" / "twitter-x" / "target_creators_and_limits.json"
                tw_guard.write_text("{corrupt_partial_write", encoding="utf-8")
                res_corrupt = await sched.evaluate_and_dispatch(defs["twitter-radar"])
                self.assertEqual(res_corrupt["decision"], "PAUSED_CIRCUIT_BREAKER")

                # LinkedIn partial freeze: general sidecar denied, explicit `dm_auto_reply` allowed
                li_guard = projects / "social-media" / "linkedin" / "target_creators_and_limits.json"
                li_guard.write_text(
                    json.dumps({"automationBlocked": True, "allowedOperationsWhileBlocked": ["dm_auto_reply", "scan_dms"]}),
                    encoding="utf-8",
                )
                li_general = SidecarDefinition("li-feed", "0 2 * * *", "UTC", "Scan LinkedIn feed", "p-li", {"linkedin"}, True, "")
                li_dm = SidecarDefinition("li-dm", "0 2 * * *", "UTC", "Check LinkedIn DMs", "p-li", {"linkedin"}, True, "dm_auto_reply")
                self.assertEqual((await sched.evaluate_and_dispatch(li_general))["decision"], "PAUSED_CIRCUIT_BREAKER")
                self.assertEqual((await sched.evaluate_and_dispatch(li_dm))["decision"], "DISPATCHED")

                # Missing required guard file (`threads_guard.unlink()`) MUST ALSO fail-close (`Law #4`)!
                threads_guard.unlink()
                res_missing = await sched.evaluate_and_dispatch(defs["instagram-feed-radar"])
                self.assertEqual(res_missing["decision"], "PAUSED_CIRCUIT_BREAKER")
                self.assertIn("Missing required guard file", res_missing["detail"])

                # When valid unblocked guard file is present, second social sidecar immediately afterward MUST defer due to `20m 17s` anti-wave cooldown!
                threads_guard.write_text(json.dumps({"maxDailyItems": 5}), encoding="utf-8")
                res_stagger = await sched.evaluate_and_dispatch(defs["instagram-feed-radar"])
                self.assertEqual(res_stagger["decision"], "DEFERRED_ANTI_WAVE_STAGGER")
            finally:
                b_srv.close()
                p_srv.close()
                await b_srv.wait_closed()
                await p_srv.wait_closed()


if __name__ == "__main__":
    unittest.main()
