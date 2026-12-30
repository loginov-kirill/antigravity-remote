#!/usr/bin/env python3
"""
Comprehensive Unit & Anti-Ban Compliance Suite (`pytest` & `unittest`) for:
- `unified_cron_cutover.py` (Inventory, Default-Deny 3-Tier Classifier, Organic Jitter, Single-Leader Fence,
  Datacenter-IP & ASN Firewall, Zero-Overlap Cutover/Rollback, Lifelog Push-Only Notifier)
- Cross-module integration with `chrome_proxy_forwarder.py`, `agy_sidecar_scheduler.py`, and `mcp_sidecar_migrator.py`.
"""

from __future__ import annotations

import asyncio
import json
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

CLOUD_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

from agy_sidecar_scheduler import (  # noqa: E402
    AgySidecarScheduler,
    CircuitBreakerAuditor,
    SidecarDefinition,
    SocialWaveMutex,
    load_sidecar_definitions_checked,
)
from chrome_proxy_forwarder import (  # noqa: E402
    EgressMetadata,
    FailClosedChromeProxyForwarder,
    is_datacenter_asn_or_org,
    is_protected_social_host,
)
from mcp_sidecar_migrator import transform_mcp_config  # noqa: E402
from unified_cron_cutover import (  # noqa: E402
    TIER_CLOUD_CRON_SAFE,
    TIER_MAC_HARDWARE_LOCAL,
    TIER_RESIDENTIAL_IP_GUARDED,
    DatacenterIpFirewall,
    LeaderFenceManager,
    LifelogNotifier,
    classify_automation_job,
    cutover_to_cloud,
    discover_full_inventory,
    has_round_interval_or_cron,
    normalize_cron_organic_jitter,
    rollback_to_mac,
    run_guarded_job,
    sanitize_lifelog_plain_text,
    stage_cloud_crontab,
    verify_no_overlap,
)


def _seed_valid_guard_files(projects_root: Path) -> Dict[str, Path]:
    paths = {
        "twitter": projects_root / "social-media" / "twitter-x" / "target_creators_and_limits.json",
        "linkedin": projects_root / "social-media" / "linkedin" / "target_creators_and_limits.json",
        "threads": projects_root / "social-media" / "threads" / "target_creators_and_limits.json",
        "facebook": projects_root / "social-media" / "archive" / "facebook" / "fb_automation_guard.json",
        "fb_marketplace": projects_root / "hcmc-gear-sale" / "config" / "fb_marketplace_guard.json",
        "gear_global": projects_root / "hcmc-gear-sale" / ".platform_circuit_breaker.json",
    }
    for p in paths.values():
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps({"maxDailyQuota": 5}), encoding="utf-8")
    return paths


class UnifiedCronCutoverTestCase(unittest.IsolatedAsyncioTestCase):
    def test_three_tier_classifier_allowlist_vk_tiktok_and_default_deny(self) -> None:
        # 1. Explicit verified OAuth/API/DB/RAG jobs -> `cloud_cron_safe`
        for jid, cmd in (
            ("daily-gmail-triage", "Triage Gmail via google_workspace OAuth"),
            ("vocaai-daily-diagnostics", "python vocaai_diagnostics.py --days 7"),
            ("com.solotounicorn.stores-monetization-digest", "stores-digest --notify-lifelog"),
            ("com.solotounicorn.day-copilot", "/usr/bin/python3 -m day_copilot daemon"),
            ("personal-cfo-cron-sync", "python3 cfo_cli.py cron-sync"),
        ):
            rec = classify_automation_job(jid, "antigravity_sidecar", "0 9 * * *", "Asia/Ho_Chi_Minh", cmd, True)
            self.assertEqual(rec.tier, TIER_CLOUD_CRON_SAFE, f"Expected cloud_cron_safe for {jid}")
            self.assertEqual(rec.execution_plane, "cloud_direct")

        # 2. Personal social / messaging / marketplace / VK / TikTok / ATS web sessions -> `residential_ip_guarded`
        for jid, cmd, expected_plat in (
            ("twitter-radar", "node scripts/twitter.js scan-feed", "twitter"),
            ("linkedin-dm", "node scripts/linkedin.js dm-auto-reply", "linkedin"),
            ("ig-radar", "node scripts/ig_autopilot.js scan-feed", "instagram"),
            ("threads-wave", "node scripts/threads.js scan-unanswered", "threads"),
            ("fb-groups", "node scripts/facebook.js scan-groups", "facebook"),
            ("vk-inbox-watcher", "Call mcp(vk/vk_list_chats) and vk_status", "vk"),
            ("reddit-scout", "node scripts/hn_reddit_mcp.js", "reddit"),
            ("yt-responder", "Check studio.youtube.com comments", "youtube"),
            ("tiktok-trends", "Scan tiktok.com creator feed", "tiktok"),
            ("gear-buyer", "node scripts/gear_inbox.mjs scan-zalo scan-chotot", "zalo"),
            ("ats-job-apply", "Check greenhouse.io and workday listings", "job_boards"),
        ):
            rec = classify_automation_job(jid, "antigravity_sidecar", "15 14 * * *", "Asia/Ho_Chi_Minh", cmd, True)
            self.assertEqual(rec.tier, TIER_RESIDENTIAL_IP_GUARDED, f"Expected residential_ip_guarded for {jid}")
            self.assertIn(expected_plat, rec.platforms)
            self.assertEqual(rec.execution_plane, "residential_egress_only")

        # 3. Allowlist Override Safety: if an allowlisted job touches a social surface, force `residential_ip_guarded`!
        poisoned = classify_automation_job(
            "daily-gmail-triage",
            "antigravity_sidecar",
            "0 9 * * *",
            "Asia/Ho_Chi_Minh",
            "Triage Gmail and run node scripts/linkedin.js status",
            True,
        )
        self.assertEqual(poisoned.tier, TIER_RESIDENTIAL_IP_GUARDED)
        self.assertIn("linkedin", poisoned.platforms)

        # 4. Default-Deny (`Defect 9D`): completely unknown/unrecognized job MUST classify as `residential_ip_guarded`
        unknown = classify_automation_job(
            "com.solotounicorn.mystery-custom-agent",
            "macos_launchagent",
            "17 11 * * *",
            "Asia/Ho_Chi_Minh",
            "/usr/local/bin/mystery-runner --run",
            True,
        )
        self.assertEqual(unknown.tier, TIER_RESIDENTIAL_IP_GUARDED)
        self.assertIn("unrecognized_default_guarded", unknown.platforms)

        # 4b. `agy_sidecar_scheduler.classify_sidecar_platforms` MUST ALSO enforce default-deny & match `vk_` / `ig_` (`Finding #1`)
        from agy_sidecar_scheduler import classify_sidecar_platforms

        is_soc_vk, vk_plats = classify_sidecar_platforms(
            "custom-inbox-agent",
            {"agent_permissions": {"access_grants": ["mcp(vk/vk_list_chats)"]}, "args": ["* * * * *", "check vk_status"]},
        )
        self.assertTrue(is_soc_vk)
        self.assertIn("vk", vk_plats)

        is_soc_ig, ig_plats = classify_sidecar_platforms(
            "custom-media-agent",
            {"args": ["* * * * *", "run ig_autopilot status"]},
        )
        self.assertTrue(is_soc_ig)
        self.assertIn("instagram", ig_plats)

        is_soc_unknown_sc, _ = classify_sidecar_platforms(
            "brand-new-unknown-sidecar",
            {"args": ["* * * * *", "run mysterious task"]},
        )
        self.assertTrue(is_soc_unknown_sc, "Unrecognized sidecar on Cloud MUST default-deny to is_social=True!")

        is_soc_gmail_sc, _ = classify_sidecar_platforms(
            "daily-gmail-triage",
            {"args": ["* * * * *", "triage gmail via google_workspace"]},
        )
        self.assertFalse(is_soc_gmail_sc)

        # 4c. Round cron detection & organic normalization catches `0,23` mixed comma lists and `*/5` / `*/10` steps (`Finding #4`)
        for round_expr in ("0,23 * * * *", "15,37 * * * *", "*/5 * * * *", "*/10 * * * *", "*/30 * * * *"):
            self.assertTrue(has_round_interval_or_cron(round_expr), f"Expected {round_expr} to be flagged round")
            norm_expr, norm_sec = normalize_cron_organic_jitter("test-job", round_expr)
            self.assertFalse(has_round_interval_or_cron(norm_expr), f"Expected {norm_expr} to have zero round minutes")
            self.assertNotEqual(norm_sec % 30, 0)

        # 5. Strictly local macOS hardware/UI/audio/USB daemons -> `mac_hardware_local` (`pause_on_mac_cutover=False`)
        for mac_id, mac_cmd in (
            ("com.solotounicorn.AntigravityHUD", "/Applications/AntigravityHUD.app/Contents/MacOS/AntigravityHUD"),
            ("com.solotounicorn.browser-recorder-tray", "BrowserRecorderTray"),
            ("com.solotounicorn.iphone-bridge", "iphone-mcp/src/mac_bridge_server.py"),
            ("com.ollama.serve", "/Applications/Ollama.app/Contents/Resources/ollama serve"),
            ("com.solotounicorn.lifelog-daemon", "lifelog/mac-daemon/lifelog_daemon.py"),
            # The Cognee rebuild and its snapshot push depend on Mac-only source material.
            ("com.solotounicorn.cognee-nightly-sync", "/bin/bash cognee-memory/nightly_sync.sh"),
            ("com.solotounicorn.cognee-cloud-snapshot", "/usr/bin/python3 cognee_snapshot.py push"),
        ):
            rec = classify_automation_job(mac_id, "macos_launchagent", "keepalive", "Asia/Ho_Chi_Minh", mac_cmd, True)
            self.assertEqual(rec.tier, TIER_MAC_HARDWARE_LOCAL)
            self.assertFalse(rec.pause_on_mac_cutover)

    def test_inventory_discovery_organic_jitter_and_telegram_flag_scrubbing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="agy_inv_test_") as tmp:
            root = Path(tmp)
            cfg_dir = root / "gemini_config"
            agy_dir = root / "antigravity"
            la_dir = root / "LaunchAgents"
            (cfg_dir / "sidecars" / "daily-gmail-triage").mkdir(parents=True)
            (cfg_dir / "sidecars" / "daily-health-sync").mkdir(parents=True)
            (cfg_dir / "sidecars_disabled" / "twitter-feed-radar").mkdir(parents=True)
            (agy_dir / "sidecar_data" / "android-cli-plugin").mkdir(parents=True)
            la_dir.mkdir(parents=True)

            # `daily-health-sync` is in `sidecars/` on disk, but disabled in `config.json` -> must report `enabled_on_mac=False`
            (cfg_dir / "config.json").write_text(
                json.dumps(
                    {
                        "sidecars": {
                            "android-cli-plugin/device-hub": {"projectId": "ui-1"},
                            "daily-gmail-triage": {"enabled": True, "projectId": "proj-gmail"},
                            "daily-health-sync": {"enabled": False, "projectId": "proj-health"},
                        }
                    }
                ),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "daily-gmail-triage" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=Asia/Ho_Chi_Minh 0 9 * * *", "agentapi", "--", "Gmail OAuth triage"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "daily-health-sync" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=Asia/Ho_Chi_Minh 0 9 * * *", "agentapi", "--", "python3 hevy_api.py"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars_disabled" / "twitter-feed-radar" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["CRON_TZ=Asia/Ho_Chi_Minh 30 13 * * *", "agentapi", "--", "Scan twitter.js"]}),
                encoding="utf-8",
            )

            # LaunchAgents: 1 cloud_cron_safe (`:30` round), 1 residential with legacy `--notify-telegram`, 1 mac_hardware_local
            (la_dir / "com.solotounicorn.stores-monetization-digest.plist").write_bytes(
                plistlib.dumps(
                    {
                        "Label": "com.solotounicorn.stores-monetization-digest",
                        "ProgramArguments": ["/Users/mac/Projects/stores/.venv/bin/stores-digest", "--notify-lifelog"],
                        "StartCalendarInterval": {"Hour": 8, "Minute": 30},
                    }
                )
            )
            (la_dir / "com.solotounicorn.linkedin-dm-cron.plist").write_bytes(
                plistlib.dumps(
                    {
                        "Label": "com.solotounicorn.linkedin-dm-cron",
                        "ProgramArguments": ["/Users/mac/.local/bin/node", "/Users/mac/Projects/social-media/scripts/linkedin.js", "dm-auto-reply", "--notify-telegram"],
                        "StartCalendarInterval": [{"Hour": 11, "Minute": 0}, {"Hour": 16, "Minute": 0}],
                    }
                )
            )
            (la_dir / "com.solotounicorn.AntigravityHUD.plist").write_bytes(
                plistlib.dumps(
                    {
                        "Label": "com.solotounicorn.AntigravityHUD",
                        "ProgramArguments": ["/Applications/AntigravityHUD.app/Contents/MacOS/AntigravityHUD"],
                        "KeepAlive": {"SuccessfulExit": False},
                    }
                )
            )

            crontab_sample = "CRON_TZ=Asia/Ho_Chi_Minh\n*/30 * * * * /Users/mac/Projects/personal-cfo/.venv/bin/python /Users/mac/Projects/personal-cfo/cfo_cli.py cron-sync --telegram\n"

            inv = discover_full_inventory(
                gemini_config_dir=cfg_dir,
                antigravity_dir=agy_dir,
                launch_agents_dir=la_dir,
                bridge_url="",
                crontab_text=crontab_sample,
                loaded_launchctl_labels={
                    "com.solotounicorn.stores-monetization-digest",
                    "com.solotounicorn.linkedin-dm-cron",
                    "com.solotounicorn.AntigravityHUD",
                },
            )
            by_id = {r.job_id: r for r in inv}
            self.assertNotIn("android-cli-plugin", by_id)
            self.assertTrue(by_id["daily-gmail-triage"].enabled_on_mac)
            self.assertFalse(by_id["daily-health-sync"].enabled_on_mac)
            self.assertFalse(by_id["twitter-feed-radar"].enabled_on_mac)
            self.assertTrue(by_id["com.solotounicorn.linkedin-dm-cron"].has_legacy_telegram_flag)

            staged = stage_cloud_crontab(
                inventory=inv,
                mac_home="/Users/mac",
                linux_home="/home/agy",
                enable_residential_social=False,
            )
            cron_txt = staged["crontab_text"]
            self.assertNotIn("--notify-telegram", cron_txt)
            self.assertNotIn(" --telegram", cron_txt)
            self.assertIn("--notify-lifelog", cron_txt)

            # Verify zero staged jobs have `:00`, `:15`, `:30`, `:45` or `*/30` round schedules, and zero `:00`/`:30` second jitter
            for entry in staged["staged_entries"]:
                self.assertFalse(
                    has_round_interval_or_cron(entry["organic_cron"]),
                    f"Found banned round cron '{entry['organic_cron']}' on {entry['job_id']}",
                )
                self.assertNotEqual(entry["jitter_sec"] % 30, 0)
                if entry["tier"] == TIER_RESIDENTIAL_IP_GUARDED:
                    self.assertFalse(entry["active_in_cloud"])

            # Verify migrator injects `FLOW_CHROME_EXECUTABLE` into `vk`, `tiktok`, and `chotot` MCPs (`Defect 9A`)
            migrated_mcp = transform_mcp_config(
                {
                    "mcpServers": {
                        "vk": {"command": "/Users/mac/.local/bin/node", "args": ["/Users/mac/vk_mcp.js"]},
                        "tiktok": {"command": "/Users/mac/.local/bin/node", "args": ["/Users/mac/tiktok_mcp.js"]},
                        "chotot": {"command": "/Users/mac/.local/bin/node", "args": ["/Users/mac/chotot_mcp.js"]},
                    }
                },
                mac_home="/Users/mac",
                linux_home="/home/agy",
            )["mcpServers"]
            for mcp_name in ("vk", "tiktok", "chotot"):
                self.assertEqual(
                    migrated_mcp[mcp_name]["env"]["FLOW_CHROME_EXECUTABLE"],
                    "/home/agy/Projects/antigravity-remote/cloud-hetzner/chrome_failclosed_launcher.sh",
                )

    async def test_datacenter_ip_and_asn_firewall_blocks_contabo_hetzner_vpn_and_mac_tunnel_vpn(self) -> None:
        # 1. Protected social domain matcher covers VK, FB shortlinks, LinkedIn shortlinks, Cho Tot VN, and ATS job portals
        for dom in (
            "vk.com",
            "api.vk.com",
            "vk.ru",
            "vkvideo.ru",
            "userapi.com",
            "fb.com",
            "lnkd.in",
            "chotot.vn",
            "www.glassdoor.com",
            "indeed.com",
            "wellfound.com",
            "boards.greenhouse.io",
        ):
            self.assertTrue(is_protected_social_host(dom), f"Expected {dom} to be protected")

        # 2. ASN / Org classifier blocks Contabo, Hetzner, Netcup, AWS, Cloudflare WARP, M247 VPN, and empty metadata
        self.assertTrue(is_datacenter_asn_or_org("AS51167", "Contabo GmbH")[0])
        self.assertTrue(is_datacenter_asn_or_org("AS24940", "Hetzner Online GmbH")[0])
        self.assertTrue(is_datacenter_asn_or_org("AS197540", "netcup GmbH")[0])
        self.assertTrue(is_datacenter_asn_or_org("AS9009", "M247 Europe SRL")[0])
        self.assertTrue(is_datacenter_asn_or_org("AS13335", "Cloudflare, Inc.")[0])
        self.assertTrue(is_datacenter_asn_or_org("", "")[0])  # Empty metadata = fail-closed!
        self.assertFalse(is_datacenter_asn_or_org("AS7552", "Viettel Group")[0])
        self.assertFalse(is_datacenter_asn_or_org("AS45899", "VNPT Corp")[0])

        # 3. `FailClosedChromeProxyForwarder.refresh_egress_verification()` fail-closed ASN matrix
        fwd = FailClosedChromeProxyForwarder(
            bind_host="127.0.0.1",
            port=0,
            upstream_url="socks5://u:p@127.0.0.1:1080",
            host_public_ip="93.184.216.34",
            host_public_asn="AS51167",
            host_public_org="Contabo GmbH",
        )

        # Case A: Upstream exits via another datacenter (Hetzner AS24940) -> MUST FAIL CLOSED
        async def _probe_hetzner(via_upstream: bool) -> EgressMetadata:
            return EgressMetadata("88.198.10.20", "AS24940", "Hetzner Online GmbH") if via_upstream else EgressMetadata("93.184.216.34", "AS51167", "Contabo GmbH")

        fwd._probe_egress_metadata = _probe_hetzner  # type: ignore[method-assign]
        h_dc = await fwd.refresh_egress_verification()
        self.assertFalse(h_dc["exitIpVerifiedNonDatacenter"])
        self.assertTrue(h_dc["isDatacenterExit"])
        self.assertFalse(fwd._check_domain_allowed("vk.com")[0])

        # Case B: Upstream exits via obscure provider sharing same ASN as host VPS -> MUST FAIL CLOSED
        async def _probe_same_asn(via_upstream: bool) -> EgressMetadata:
            return EgressMetadata("93.184.216.35", "AS51167", "Regional Transit") if via_upstream else EgressMetadata("93.184.216.34", "AS51167", "Contabo GmbH")

        fwd._probe_egress_metadata = _probe_same_asn  # type: ignore[method-assign]
        h_same = await fwd.refresh_egress_verification()
        self.assertFalse(h_same["exitIpVerifiedNonDatacenter"])
        self.assertIn("matches host datacenter ASN", str(h_same["lastError"]))

        # Case C: ASN lookup timed out / empty org -> MUST FAIL CLOSED (`Defect 9B`)
        async def _probe_no_asn(via_upstream: bool) -> EgressMetadata:
            return EgressMetadata("113.161.42.19", "", "") if via_upstream else EgressMetadata("93.184.216.34", "AS51167", "Contabo GmbH")

        fwd._probe_egress_metadata = _probe_no_asn  # type: ignore[method-assign]
        h_empty = await fwd.refresh_egress_verification()
        self.assertFalse(h_empty["exitIpVerifiedNonDatacenter"])
        self.assertIn("ASN/Org metadata missing", str(h_empty["lastError"]))

        # Case D: Genuine residential ISP (`AS7552 Viettel Group`) -> PASSES
        async def _probe_viettel(via_upstream: bool) -> EgressMetadata:
            return EgressMetadata("113.161.42.19", "AS7552", "Viettel Group") if via_upstream else EgressMetadata("93.184.216.34", "AS51167", "Contabo GmbH")

        fwd._probe_egress_metadata = _probe_viettel  # type: ignore[method-assign]
        h_ok = await fwd.refresh_egress_verification()
        self.assertTrue(h_ok["exitIpVerifiedNonDatacenter"])
        self.assertFalse(h_ok["isDatacenterExit"])
        self.assertTrue(fwd._check_domain_allowed("vk.com")[0])

        # 4. `DatacenterIpFirewall` also blocks Mac residential tunnel when Mac has a commercial VPN on (`Defect 9C`)!
        proxy_payload: Dict[str, Any] = {"ok": True, "proxyConfigured": False, "upstreamHealthy": False, "exitIpVerifiedNonDatacenter": False}
        mac_tunnel_payload: Dict[str, Any] = {
            "ok": True,
            "proxyConfigured": True,
            "upstreamHealthy": True,
            "exitIpVerifiedNonDatacenter": True,
            "isDatacenterExit": False,
            "hostPublicIp": "93.184.216.34",
            "hostPublicAsn": "AS51167",
            "upstreamExitIp": "185.156.46.12",
            "upstreamAsn": "AS9009",
            "upstreamOrg": "M247 Europe SRL",
        }

        async def _serve_json(payload_ref: Dict[str, Any], r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
            await r.readuntil(b"\r\n\r\n")
            b = json.dumps(payload_ref).encode("utf-8")
            w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" + f"Content-Length: {len(b)}\r\nConnection: close\r\n\r\n".encode("ascii") + b)
            await w.drain()
            w.close()

        s_proxy = await asyncio.start_server(lambda r, w: _serve_json(proxy_payload, r, w), "127.0.0.1", 0)
        s_tun = await asyncio.start_server(lambda r, w: _serve_json(mac_tunnel_payload, r, w), "127.0.0.1", 0)
        p_port = s_proxy.sockets[0].getsockname()[1]
        t_port = s_tun.sockets[0].getsockname()[1]
        try:
            fw = DatacenterIpFirewall(
                proxy_health_url=f"http://127.0.0.1:{p_port}/__proxy_health__",
                residential_tunnel_health_url=f"http://127.0.0.1:{t_port}/__proxy_health__",
            )
            allowed_vpn, reason_vpn, _ = await asyncio.to_thread(fw.verify_residential_egress)
            self.assertFalse(allowed_vpn)
            self.assertIn("AS9009", reason_vpn)

            # Turn off commercial VPN on Mac tunnel -> residential VNPT ISP (`AS45899`) -> ALLOWED
            mac_tunnel_payload["upstreamExitIp"] = "14.161.22.88"
            mac_tunnel_payload["upstreamAsn"] = "AS45899"
            mac_tunnel_payload["upstreamOrg"] = "VNPT Corp"
            allowed_isp, reason_isp, _ = await asyncio.to_thread(fw.verify_residential_egress)
            self.assertTrue(allowed_isp)
            self.assertIn("AS45899", reason_isp)
        finally:
            s_proxy.close()
            s_tun.close()
            await s_proxy.wait_closed()
            await s_tun.wait_closed()

    async def test_corrupt_config_fail_close_and_cross_process_social_wave_mutex(self) -> None:
        with tempfile.TemporaryDirectory(prefix="agy_mutex_test_") as tmp:
            root = Path(tmp)
            cfg_dir = root / "config"
            proj_dir = root / "Projects"
            lock_dir = cfg_dir / ".locks"
            (cfg_dir / "sidecars" / "instagram-feed-radar").mkdir(parents=True)
            _seed_valid_guard_files(proj_dir)

            (cfg_dir / "sidecars" / "instagram-feed-radar" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["* * * * *", "agentapi", "--", "Scan instagram"]}),
                encoding="utf-8",
            )

            # 1. Corrupt `config.json` MUST fail-close (`Defect 4B`)
            (cfg_dir / "config.json").write_text("{broken_json", encoding="utf-8")
            defs_corrupt, err_corrupt = load_sidecar_definitions_checked(cfg_dir)
            self.assertEqual(defs_corrupt, [])
            self.assertIn("Corrupt", err_corrupt)

            # 2. Valid `config.json` with `enabled: false` suppresses sidecar even when `sidecars/<id>/sidecar.json` exists
            (cfg_dir / "config.json").write_text(
                json.dumps({"sidecars": {"instagram-feed-radar": {"enabled": False, "projectId": "p-ig"}}}),
                encoding="utf-8",
            )
            defs_disabled, err_ok = load_sidecar_definitions_checked(cfg_dir)
            self.assertEqual(err_ok, "")
            self.assertEqual(defs_disabled, [])

            # 3. Cross-process `SocialWaveMutex` shared between `AgySidecarScheduler` and `run_guarded_job` (`Defect 5A`)
            (cfg_dir / "config.json").write_text(
                json.dumps({"sidecars": {"instagram-feed-radar": {"enabled": True, "projectId": "p-ig"}}}),
                encoding="utf-8",
            )
            fence_mgr = LeaderFenceManager(cfg_dir / "cron_leader_fence.json")
            fence_mgr.write_fence_atomic(
                active_runner="cloud",
                cloud_host="agy@93.184.216.34",
                extra={"residential_social_cutover": True},
            )

            proxy_green = {
                "ok": True,
                "proxyConfigured": True,
                "upstreamHealthy": True,
                "exitIpVerifiedNonDatacenter": True,
                "isDatacenterExit": False,
                "hostPublicIp": "93.184.216.34",
                "hostPublicAsn": "AS51167",
                "upstreamExitIp": "113.161.42.19",
                "upstreamAsn": "AS7552",
                "upstreamOrg": "Viettel Group",
            }

            async def _ok_json(payload: Dict[str, Any], r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                head = await r.readuntil(b"\r\n\r\n")
                for hl in head.decode("latin-1").split("\r\n"):
                    if hl.lower().startswith("content-length:"):
                        await r.readexactly(int(hl.split(":", 1)[1].strip()))
                b = json.dumps(payload).encode("utf-8")
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" + f"Content-Length: {len(b)}\r\nConnection: close\r\n\r\n".encode("ascii") + b)
                await w.drain()
                w.close()

            b_srv = await asyncio.start_server(lambda r, w: _ok_json({"ok": True, "chatId": "c-1"}, r, w), "127.0.0.1", 0)
            p_srv = await asyncio.start_server(lambda r, w: _ok_json(proxy_green, r, w), "127.0.0.1", 0)
            b_port = b_srv.sockets[0].getsockname()[1]
            p_port = p_srv.sockets[0].getsockname()[1]
            try:
                sched = AgySidecarScheduler(
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    bridge_url=f"http://127.0.0.1:{b_port}",
                    proxy_health_url=f"http://127.0.0.1:{p_port}/__proxy_health__",
                    enable_social_sidecars=True,
                    require_leader_fence=True,
                    social_lock_dir=lock_dir,
                    jitter_fn=lambda lo, hi: 1319,  # 21m 59s non-round
                )
                sc = load_sidecar_definitions_checked(cfg_dir)[0][0]
                ev1 = await sched.evaluate_and_dispatch(sc)
                self.assertEqual(ev1["decision"], "DISPATCHED")

                # Immediately run `run_guarded_job` for another social job sharing `lock_dir`:
                # MUST defer (`DEFERRED_ANTI_WAVE_STAGGER`) due to persisted `social_cooldown_state.json`!
                fw = DatacenterIpFirewall(proxy_health_url=f"http://127.0.0.1:{p_port}/__proxy_health__")
                res_cron = await asyncio.to_thread(
                    run_guarded_job,
                    job_id="com.solotounicorn.linkedin-dm-cron",
                    tier=TIER_RESIDENTIAL_IP_GUARDED,
                    command=["/usr/bin/true"],
                    runner_role="cloud",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=lock_dir,
                    projects_root=proj_dir,
                    enable_social_env=True,
                    firewall=fw,
                    sleep_fn=lambda _s: None,
                )
                self.assertEqual(res_cron["decision"], "DEFERRED_ANTI_WAVE_STAGGER")

                # Corrupt `social_cooldown_state.json` MUST ALSO fail-close (`DEFERRED_ANTI_WAVE_STAGGER`)
                (lock_dir / "social_cooldown_state.json").write_text("{corrupt", encoding="utf-8")
                res_corrupt_cd = await asyncio.to_thread(
                    run_guarded_job,
                    job_id="com.solotounicorn.linkedin-dm-cron",
                    tier=TIER_RESIDENTIAL_IP_GUARDED,
                    command=["/usr/bin/true"],
                    runner_role="cloud",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=lock_dir,
                    projects_root=proj_dir,
                    enable_social_env=True,
                    firewall=fw,
                    sleep_fn=lambda _s: None,
                )
                self.assertEqual(res_corrupt_cd["decision"], "DEFERRED_ANTI_WAVE_STAGGER")
                self.assertIn("fail-closed", res_corrupt_cd["detail"])
            finally:
                b_srv.close()
                p_srv.close()
                await b_srv.wait_closed()
                await p_srv.wait_closed()

    async def test_zero_overlap_cutover_cloud_preflight_rollback_and_lifelog_push(self) -> None:
        with tempfile.TemporaryDirectory(prefix="agy_cutover_test_") as tmp:
            root = Path(tmp)
            cfg_dir = root / "config"
            proj_dir = root / "Projects"
            la_dir = root / "LaunchAgents"
            (cfg_dir / "sidecars" / "daily-gmail-triage").mkdir(parents=True)
            (cfg_dir / "sidecars" / "instagram-feed-radar").mkdir(parents=True)
            la_dir.mkdir(parents=True)
            _seed_valid_guard_files(proj_dir)

            (cfg_dir / "config.json").write_text(
                json.dumps(
                    {
                        "sidecars": {
                            "daily-gmail-triage": {"enabled": True, "projectId": "p-gmail"},
                            "instagram-feed-radar": {"enabled": True, "projectId": "p-ig"},
                        }
                    }
                ),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "daily-gmail-triage" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["0 9 * * *", "agentapi", "--", "Gmail OAuth"]}),
                encoding="utf-8",
            )
            (cfg_dir / "sidecars" / "instagram-feed-radar" / "sidecar.json").write_text(
                json.dumps({"builtin": "schedule", "args": ["20 17 * * *", "agentapi", "--", "Scan Instagram"]}),
                encoding="utf-8",
            )

            digest_plist = la_dir / "com.solotounicorn.stores-monetization-digest.plist"
            hud_plist = la_dir / "com.solotounicorn.AntigravityHUD.plist"
            digest_plist.write_bytes(
                plistlib.dumps(
                    {
                        "Label": "com.solotounicorn.stores-monetization-digest",
                        "ProgramArguments": ["/usr/local/bin/stores-digest", "--notify-lifelog"],
                        "StartCalendarInterval": {"Hour": 8, "Minute": 30},
                    }
                )
            )
            hud_plist.write_bytes(
                plistlib.dumps(
                    {
                        "Label": "com.solotounicorn.AntigravityHUD",
                        "ProgramArguments": ["/Applications/AntigravityHUD.app/Contents/MacOS/AntigravityHUD"],
                        "KeepAlive": True,
                    }
                )
            )

            # Capture Lifelog `/api/v1/notify` payloads on loopback
            lifelog_notifications: List[Dict[str, Any]] = []
            lifelog_headers: List[str] = []

            async def _mock_lifelog(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                head = (await r.readuntil(b"\r\n\r\n")).decode("latin-1")
                clen = 0
                for hl in head.split("\r\n"):
                    if hl.lower().startswith("content-length:"):
                        clen = int(hl.split(":", 1)[1].strip())
                    if hl.lower().startswith("authorization:"):
                        lifelog_headers.append(hl.split(":", 1)[1].strip())
                body = json.loads((await r.readexactly(clen)).decode("utf-8"))
                lifelog_notifications.append(body)
                resp = json.dumps({"ok": True}).encode("utf-8")
                w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" + f"Content-Length: {len(resp)}\r\nConnection: close\r\n\r\n".encode("ascii") + resp)
                await w.drain()
                w.close()

            ll_srv = await asyncio.start_server(_mock_lifelog, "127.0.0.1", 0)
            ll_port = ll_srv.sockets[0].getsockname()[1]
            tok_file = root / "lifelog_token.txt"
            tok_file.write_text("secret_lifelog_tok_123\n", encoding="utf-8")
            notifier = LifelogNotifier(api_url=f"http://127.0.0.1:{ll_port}", token_paths=[tok_file])

            mac_crontab_box = ["17 4 * * * /usr/bin/python3 /Users/mac/cfo_cli.py cron-sync\n"]
            launchctl_calls: List[List[str]] = []
            remote_state_history: List[Tuple[str, Dict[str, Any], Optional[str]]] = []

            try:
                # A. Cloud `run_guarded_job` MUST fail-close when `cron_leader_fence.json` does not exist yet!
                res_missing_fence = run_guarded_job(
                    job_id="daily-gmail-triage",
                    tier=TIER_CLOUD_CRON_SAFE,
                    command=["/usr/bin/true"],
                    runner_role="cloud",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=cfg_dir / ".locks",
                    projects_root=proj_dir,
                    sleep_fn=lambda _s: None,
                )
                self.assertEqual(res_missing_fence["decision"], "SKIPPED_NOT_ACTIVE_LEADER")

                # B. Without `--apply`, `cutover_to_cloud` makes ZERO disk mutations (`dry_run`)
                dry = cutover_to_cloud(
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    launch_agents_dir=la_dir,
                    apply_changes=False,
                    cloud_host="agy@93.184.216.34",
                    crontab_getter=lambda: mac_crontab_box[0],
                )
                self.assertTrue(dry["ok"])
                self.assertEqual(dry["mode"], "dry_run")
                self.assertTrue(digest_plist.is_file())
                self.assertTrue((cfg_dir / "sidecars" / "daily-gmail-triage").is_dir())

                # C. With `--apply` while Contabo is STILL BOOTING / UNREACHABLE -> ABORTS BEFORE TOUCHING MAC!
                aborted = cutover_to_cloud(
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    launch_agents_dir=la_dir,
                    apply_changes=True,
                    cloud_host="agy@93.184.216.34",
                    cloud_probe_fn=lambda _h, _k: (False, "Connection timed out during Contabo provisioning"),
                    crontab_getter=lambda: mac_crontab_box[0],
                )
                self.assertFalse(aborted["ok"])
                self.assertEqual(aborted["mode"], "aborted_cloud_unreachable")
                self.assertTrue(digest_plist.is_file())
                self.assertTrue((cfg_dir / "sidecars" / "daily-gmail-triage").is_dir())
                self.assertFalse((cfg_dir / "cron_leader_fence.json").exists())

                # D. Once Cloud is healthy, `--apply` pauses Mac FIRST, verifies zero overlap, then promotes Cloud!
                def _push_remote(
                    host: str,
                    _key: str,
                    fence_obj: Dict[str, Any],
                    cron_txt: Optional[str],
                    _proj_root: Path,
                ) -> Tuple[bool, str]:
                    # Verify Mac jobs are ALREADY paused on disk BEFORE Cloud receives `active_runner == "cloud"` (`Defect 5B`)!
                    if fence_obj.get("active_runner") == "cloud":
                        self.assertFalse(digest_plist.exists(), "Mac LaunchAgent must be unloaded BEFORE Cloud promotion!")
                        self.assertFalse((cfg_dir / "sidecars" / "daily-gmail-triage").exists(), "Mac sidecar must be paused BEFORE Cloud promotion!")
                    remote_state_history.append((host, dict(fence_obj), cron_txt))
                    return (True, "ok")

                applied = await asyncio.to_thread(
                    cutover_to_cloud,
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    launch_agents_dir=la_dir,
                    apply_changes=True,
                    cloud_host="agy@93.184.216.34",
                    cloud_probe_fn=lambda _h, _k: (True, "Bridge healthy"),
                    remote_push_fn=_push_remote,
                    launchctl_runner=lambda cmd: (launchctl_calls.append(cmd) or 0),
                    crontab_getter=lambda: mac_crontab_box[0],
                    crontab_setter=lambda txt: mac_crontab_box.__setitem__(0, txt),
                    notifier=notifier,
                )
                self.assertTrue(applied["ok"], str(applied))
                self.assertEqual(applied["leader_fence"]["active_runner"], "cloud")
                self.assertIn("daily-gmail-triage", applied["paused_sidecars"])
                self.assertIn("com.solotounicorn.stores-monetization-digest", applied["paused_launchagents"])
                # `AntigravityHUD` (`mac_hardware_local`) MUST remain untouched on Mac!
                self.assertTrue(hud_plist.is_file())
                # Residential social sidecar (`instagram-feed-radar`) stays untouched on Mac until residential cutover requested
                self.assertTrue((cfg_dir / "sidecars" / "instagram-feed-radar").is_dir())
                self.assertIn("PAUSED_BY_CLOUD_CUTOVER", mac_crontab_box[0])

                # E. Verify zero overlap RIGHT AFTER Phase-1 cutover (`residential_social_cutover == False`, `Finding #2`)!
                post_inv = discover_full_inventory(
                    gemini_config_dir=cfg_dir,
                    launch_agents_dir=la_dir,
                    bridge_url="",
                    crontab_text=mac_crontab_box[0],
                )
                post_staged = stage_cloud_crontab(post_inv, enable_residential_social=False)
                post_cutover_overlap = verify_no_overlap(
                    inventory=post_inv,
                    local_fence_path=cfg_dir / "cron_leader_fence.json",
                    remote_fence=remote_state_history[-1][1],
                    staged_crontab_entries=post_staged["staged_entries"],
                )
                self.assertTrue(post_cutover_overlap["ok"], f"Phase-1 verify_no_overlap must succeed: {post_cutover_overlap}")
                self.assertFalse(post_cutover_overlap["residential_social_cutover"])

                # Even if `ENABLE_SOCIAL_SIDECARS=1` is toggled on Cloud during Phase-1 (`residential_social_cutover=False`),
                # Cloud MUST block `residential_ip_guarded` jobs (`SKIPPED_NOT_ACTIVE_LEADER`) so Mac+Cloud never double-fire!
                res_cloud_social_blocked = run_guarded_job(
                    job_id="instagram-feed-radar",
                    tier=TIER_RESIDENTIAL_IP_GUARDED,
                    command=["/usr/bin/true"],
                    runner_role="cloud",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=cfg_dir / ".locks",
                    projects_root=proj_dir,
                    enable_social_env=True,
                    sleep_fn=lambda _s: None,
                )
                self.assertEqual(res_cloud_social_blocked["decision"], "SKIPPED_NOT_ACTIVE_LEADER")
                self.assertIn("residential_social_cutover=false", res_cloud_social_blocked["detail"])

                # Also verify `--enable-residential-social` cutover pre-flight aborts if remote Cloud proxy is unverified!
                aborted_social = cutover_to_cloud(
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    launch_agents_dir=la_dir,
                    apply_changes=True,
                    enable_residential_social=True,
                    cloud_host="agy@93.184.216.34",
                    cloud_probe_fn=lambda _h, _k: (True, "Bridge healthy"),
                    cloud_proxy_probe_fn=lambda _h, _k: (False, "CHROME_PROXY_SERVER is empty"),
                    crontab_getter=lambda: mac_crontab_box[0],
                )
                self.assertFalse(aborted_social["ok"])
                self.assertEqual(aborted_social["mode"], "aborted_residential_proxy_unverified")
                self.assertTrue((cfg_dir / "sidecars" / "instagram-feed-radar").is_dir())
                # Cloud `run_guarded_job` NOW executes `cloud_cron_safe` jobs and skips Mac role!
                res_cloud_exec = run_guarded_job(
                    job_id="daily-gmail-triage",
                    tier=TIER_CLOUD_CRON_SAFE,
                    command=["/usr/bin/true"],
                    runner_role="cloud",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=cfg_dir / ".locks",
                    projects_root=proj_dir,
                    jitter_sec=17,
                    sleep_fn=lambda _s: None,
                )
                self.assertTrue(res_cloud_exec["ok"])
                self.assertEqual(res_cloud_exec["decision"], "EXECUTED")

                res_mac_blocked = run_guarded_job(
                    job_id="daily-gmail-triage",
                    tier=TIER_CLOUD_CRON_SAFE,
                    command=["/usr/bin/true"],
                    runner_role="mac",
                    fence_file=cfg_dir / "cron_leader_fence.json",
                    lock_dir=cfg_dir / ".locks",
                    projects_root=proj_dir,
                    sleep_fn=lambda _s: None,
                )
                self.assertEqual(res_mac_blocked["decision"], "SKIPPED_NOT_ACTIVE_LEADER")

                # F. Reverse Rollback (`rollback_to_mac --apply`): fences Cloud FIRST, then restores Mac identically!
                def _push_rollback(
                    host: str,
                    _key: str,
                    fence_obj: Dict[str, Any],
                    cron_txt: Optional[str],
                    _proj_root: Path,
                ) -> Tuple[bool, str]:
                    # At the moment Cloud is fenced back to `mac`, Mac schedules must NOT yet be re-enabled (`Defect 5B`)!
                    self.assertEqual(fence_obj.get("active_runner"), "mac")
                    self.assertFalse(digest_plist.exists(), "Cloud must be fenced BEFORE restoring Mac LaunchAgents!")
                    remote_state_history.append((host, dict(fence_obj), cron_txt))
                    return (True, "fenced cloud")

                rb = await asyncio.to_thread(
                    rollback_to_mac,
                    gemini_config_dir=cfg_dir,
                    projects_root=proj_dir,
                    apply_changes=True,
                    remote_push_fn=_push_rollback,
                    launchctl_runner=lambda cmd: (launchctl_calls.append(cmd) or 0),
                    crontab_setter=lambda txt: mac_crontab_box.__setitem__(0, txt),
                    notifier=notifier,
                )
                self.assertTrue(rb["ok"], str(rb))
                self.assertEqual(rb["leader_fence"]["active_runner"], "mac")
                self.assertTrue(digest_plist.is_file())
                self.assertTrue((cfg_dir / "sidecars" / "daily-gmail-triage" / "sidecar.json").is_file())
                self.assertNotIn("PAUSED_BY_CLOUD_CUTOVER", mac_crontab_box[0])

                # G. Verify `verify_no_overlap` passes cleanly after rollback and catches split-brain if simulated
                clean_inv = discover_full_inventory(
                    gemini_config_dir=cfg_dir,
                    launch_agents_dir=la_dir,
                    bridge_url="",
                    crontab_text=mac_crontab_box[0],
                )
                staged_clean = stage_cloud_crontab(clean_inv)
                rep_ok = verify_no_overlap(
                    inventory=clean_inv,
                    local_fence_path=cfg_dir / "cron_leader_fence.json",
                    remote_fence=remote_state_history[-1][1],
                    staged_crontab_entries=staged_clean["staged_entries"],
                )
                self.assertTrue(rep_ok["ok"], str(rep_ok))

                rep_split = verify_no_overlap(
                    inventory=clean_inv,
                    local_fence_path=cfg_dir / "cron_leader_fence.json",
                    remote_fence={"active_runner": "cloud", "lease_token": "rogue_tok"},
                )
                self.assertFalse(rep_split["ok"])
                self.assertTrue(any("SPLIT-BRAIN" in v for v in rep_split["violations"]))

                # H. Verify Lifelog push notifications carried Bearer token and zero HTML / zero long dashes
                self.assertEqual(len(lifelog_notifications), 2)
                self.assertEqual(lifelog_headers[0], "Bearer secret_lifelog_tok_123")
                for note in lifelog_notifications:
                    for banned in ("\u2014", "\u2013", "--", "<b>", "</b>"):
                        self.assertNotIn(banned, note["text"])
                self.assertEqual(sanitize_lifelog_plain_text("<b>Alert</b> — test – dash"), "Alert, test, dash")
            finally:
                ll_srv.close()
                await ll_srv.wait_closed()


if __name__ == "__main__":
    unittest.main()
