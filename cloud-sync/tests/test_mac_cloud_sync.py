#!/usr/bin/env python3
"""
Automated Verification Suite for MacBook <-> 24/7 Cloud Runtime Partitioning & Agent Sync
(`cloud-sync/tests/test_mac_cloud_sync.py`).

Covers:
1. Two-contour classification (`mac_local` vs `cloud_24x7`) with default-deny fail-closed routing.
2. Hard blocklist preventing `tdlib_data`, `td.binlog`, browser cookie profiles, dotfile session
   dumps, `CREDENTIALS.local.md`, symlinks (`--no-links`), and SSH `:9222` port forwarding.
3. Telegram TDLib `406 AUTH_KEY_DUPLICATED` fingerprint collision guard + authenticated loopback
   `127.0.0.1:17431` HTTP-to-Unix-socket RPC gateway (`secrets.compare_digest`, method allowlist,
   human-approval gate, and `0`-retry `FLOOD_WAIT` / `406` fail-closed circuit breaker).
4. `< 20,000`-byte `GEMINI.md` & `AGENTS.md` size guard before and after path rewriting.
5. `hooks.json`, `mcp_config.json`, and `sidecars` contour migration (`platform-ban-guard` active
   on `PreToolUse` on both contours; `mac_local` sidecars disabled on Cloud while preserving
   `projectId`; organic non-round cron jitter with `>= 11m` social and `>= 23m` Meta spacing).
6. 8-file fail-closed circuit-breaker OR-merge (including `vk` + Meta `threads <-> instagram` and
   `facebook <-> fb_marketplace <-> gear_global` blast radius + scoped `--kirill-confirmed-unlock`)
   and out-of-band `tg_join_guard.json` union.
7. Bidirectional read-only WAL SQLite `lifelog.sqlite` LWW merge, terminal-status monotonicity,
   cross-host semantic task deduplication, and single-owner execution claim leases.
"""

from __future__ import annotations

import json
import os
import socket
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

CLOUD_SYNC_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_SYNC_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_SYNC_DIR))

from mac_cloud_sync import (  # noqa: E402
    execute_staged_or_local_sync,
    format_lifelog_alert_text,
)
from runtime_contour_policy import (  # noqa: E402
    CONTOUR_CLOUD_24X7,
    CONTOUR_MAC_LOCAL,
    EIGHT_CIRCUIT_BREAKER_SPECS,
    MAX_RULE_FILE_BYTES,
    PolicyViolationError,
    assert_cloud_draft_only,
    assert_no_cdp_port_forwarding,
    assert_safe_sync_path,
    build_contour_hooks_config,
    build_contour_mcp_config,
    build_rsync_exclude_args,
    classify_mcp_server,
    classify_workload,
    enforce_cloud_social_browser_lock,
    jitter_cron_schedule,
    merge_circuit_breaker_guards,
    merge_tg_join_guard_files,
    sync_gemini_config_tree,
    validate_rule_file_size,
)
from task_state_dedup import (  # noqa: E402
    BASE_AGENT_TASKS_DDL,
    TaskExecutionLeaseStore,
    reconcile_lifelog_databases,
    update_leader_fence,
    verify_leader_fence_state,
)
from tdlib_rpc_gateway import (  # noqa: E402
    TDLibSessionCollisionError,
    call_tdlib_http_gateway,
    compute_local_tdlib_key_fingerprint,
    create_tdlib_http_gateway_server,
    verify_tdlib_isolation,
)


class RuntimeContourAndFirewallTests(unittest.TestCase):
    def test_two_contour_mcp_and_workload_classification(self) -> None:
        # Mandatory MacBook local items (:9222 socials, Xcode/iPhone WDA, CoreAudio tap, WalkAndTalk)
        for mac_mcp in ("iphone", "twitter", "linkedin", "instagram", "threads", "facebook", "vk", "whatsapp", "zalo"):
            self.assertEqual(classify_mcp_server(mac_mcp), CONTOUR_MAC_LOCAL)

        # Verified 24/7 Cloud API/OAuth/RAG MCPs
        for cloud_mcp in ("cognee", "google_workspace", "lifelog", "day_copilot", "sentry", "stores_monetization", "telegram"):
            self.assertEqual(classify_mcp_server(cloud_mcp), CONTOUR_CLOUD_24X7)

        # Unknown MCP fails closed to mac_local
        self.assertEqual(classify_mcp_server("mystery_browser_plugin"), CONTOUR_MAC_LOCAL)

        c1, _ = classify_workload("twitter-morning-replies", "node scripts/twitter.js scan-unanswered")
        self.assertEqual(c1, CONTOUR_MAC_LOCAL)

        c2, _ = classify_workload("ios-release-deploy", "xcodebuild -scheme AntigravityRemote -configuration Release")
        self.assertEqual(c2, CONTOUR_MAC_LOCAL)

        c3, _ = classify_workload("lifelog-voice-capture", "swift mac_audio_tap.swift")
        self.assertEqual(c3, CONTOUR_MAC_LOCAL)

        # The index rebuild needs Mac-only source material, even when the cloud_24x7 tag is forced.
        c4, r4 = classify_workload("cognee-nightly-sync", "/home/agy/.gemini/antigravity/scratch/cognee-memory/nightly_sync.sh")
        self.assertEqual((c4, r4), (CONTOUR_MAC_LOCAL, "mac_source_bound_index_build"))
        c4b, _ = classify_workload("nightly-memory", "python3 cognee_snapshot.py push", target_project="cognee")
        self.assertEqual(c4b, CONTOUR_MAC_LOCAL)

        c5, _ = classify_workload("vocaai-daily-diagnostics", "python3 vocaai_diagnostics.py")
        self.assertEqual(c5, CONTOUR_CLOUD_24X7)

        # Explicit cloud_24x7 tag is overridden back to mac_local if prompt touches :9222 / socials
        c6, _ = classify_workload(
            "sneaky-job",
            "connect http://127.0.0.1:9222 and scrape linkedin",
            explicit_contour=CONTOUR_CLOUD_24X7,
        )
        self.assertEqual(c6, CONTOUR_MAC_LOCAL)

        # Unknown arbitrary job defaults fail-closed to mac_local
        c7, _ = classify_workload("unclassified-custom-job", "python3 custom_task.py")
        self.assertEqual(c7, CONTOUR_MAC_LOCAL)

    def test_cloud_social_browser_lock_and_cdp_port_forward_ban(self) -> None:
        enforce_cloud_social_browser_lock(current_system="Linux", env={"CLOUD_ALLOW_SOCIAL_BROWSER_MCPS": "0"})
        with self.assertRaises(PolicyViolationError):
            enforce_cloud_social_browser_lock(current_system="Linux", env={"CLOUD_ALLOW_SOCIAL_BROWSER_MCPS": "1"})

        with self.assertRaises(PolicyViolationError):
            assert_no_cdp_port_forwarding("ssh -L 9222:127.0.0.1:9222 agy@example.internal")
        with self.assertRaises(PolicyViolationError):
            assert_no_cdp_port_forwarding(["ssh", "-R", "127.0.0.1:9222:127.0.0.1:9222", "agy@example.internal"])

        assert_cloud_draft_only({"status": "pending_review", "approved": 0})
        with self.assertRaises(PolicyViolationError):
            assert_cloud_draft_only({"status": "scheduled", "approved": 1})

    def test_forbidden_sync_paths_block_tdlib_cookies_dotfiles_symlinks_and_opsec(self) -> None:
        forbidden_samples = [
            "Projects/telegram-tdlib-manager/tdlib_data/database/td.binlog",
            "Projects/telegram-tdlib-manager/tdlib_data",
            "Projects/social-media/.linkedin_session_state.json",
            "Projects/social-media/.facebook_session_state.json",
            "Projects/social-media/.vk_session_backup.json",
            "Projects/social-media/.instagram_browser_session/Default/Preferences",
            "Projects/social-media/.instagram_browser_session",
            "Projects/hcmc-gear-sale/.fb_guard_runtime.local.json",
            ".config/google-flow-chrome/Default/Cookies",
            ".config/agent-chrome/Local State",
            "Projects/whatsapp/.wwebjs_auth/session",
            "Projects/search-job/CREDENTIALS.local.md",
            "Projects/bot/userbot.session",
        ]
        for sample in forbidden_samples:
            with self.assertRaises(PolicyViolationError, msg=f"Expected forbidden: {sample}"):
                assert_safe_sync_path(sample, check_fs_symlink=False)

        rsync_flags = build_rsync_exclude_args()
        self.assertIn("--no-links", rsync_flags)
        self.assertIn("tdlib_data", rsync_flags)
        self.assertIn(".*session_state*.json", rsync_flags)

        with tempfile.TemporaryDirectory() as tmp:
            real_f = Path(tmp) / "real.txt"
            real_f.write_text("ok", encoding="utf-8")
            sym_f = Path(tmp) / "link.txt"
            os.symlink(real_f, sym_f)
            with self.assertRaises(PolicyViolationError):
                assert_safe_sync_path(sym_f, check_fs_symlink=True)

    def test_rule_file_hard_20kb_cap(self) -> None:
        validate_rule_file_size("GEMINI.md", b"a" * (MAX_RULE_FILE_BYTES - 1))
        with self.assertRaises(PolicyViolationError):
            validate_rule_file_size("GEMINI.md", b"a" * MAX_RULE_FILE_BYTES)
        with self.assertRaises(PolicyViolationError):
            validate_rule_file_size("AGENTS.md", b"a" * (MAX_RULE_FILE_BYTES + 500))

    def test_organic_jitter_and_shared_identity_spacing(self) -> None:
        occupied: dict[str, list[tuple[int, set[str]]]] = {}
        s_threads, sec1 = jitter_cron_schedule("threads-engage", "0 */2 * * *", occupied, {"threads"})
        s_ig, sec2 = jitter_cron_schedule("instagram-engage", "0 */2 * * *", occupied, {"instagram"})
        s_tw, sec3 = jitter_cron_schedule("twitter-engage", "15 */2 * * *", occupied, {"twitter"})

        for sched, sec in ((s_threads, sec1), (s_ig, sec2), (s_tw, sec3)):
            mins = [int(x) for x in sched.split()[0].split(",")]
            for m in mins:
                self.assertNotEqual(m % 5, 0, f"Expected non-round minute in {sched}")
            self.assertNotEqual(sec % 5, 0)

        t_first = int(s_threads.split()[0].split(",")[0])
        ig_first = int(s_ig.split()[0].split(",")[0])
        dist_meta = min(abs(t_first - ig_first), 60 - abs(t_first - ig_first))
        self.assertGreaterEqual(dist_meta, 23)


class TDLibIsolationAndGatewayTests(unittest.TestCase):
    def test_tdlib_406_fingerprint_collision_detected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mac_td = Path(tmp) / "mac_tdlib" / "database"
            cloud_td = Path(tmp) / "cloud_tdlib" / "database"
            mac_td.mkdir(parents=True)
            cloud_td.mkdir(parents=True)

            shared_key_bytes = b"TDLIB_BINLOG_HEADER_SAME_AUTH_KEY_MATERIAL_1234567890"
            (mac_td / "td.binlog").write_bytes(shared_key_bytes)
            (cloud_td / "td.binlog").write_bytes(shared_key_bytes)

            fp_mac = compute_local_tdlib_key_fingerprint(mac_td.parent)
            fp_cloud = compute_local_tdlib_key_fingerprint(cloud_td.parent)

            with self.assertRaises(TDLibSessionCollisionError):
                verify_tdlib_isolation(fp_mac, fp_cloud)

            # Distinct QR session key passes cleanly
            (cloud_td / "td.binlog").write_bytes(b"TDLIB_BINLOG_DISTINCT_CLOUD_QR_SESSION_KEY_999999")
            fp_cloud_distinct = compute_local_tdlib_key_fingerprint(cloud_td.parent)
            res = verify_tdlib_isolation(fp_mac, fp_cloud_distinct)
            self.assertTrue(res["ok"])

    def test_tdlib_loopback_http_gateway_auth_allowlist_and_flood_breaker(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            guard_path = Path(tmp) / "tg_join_guard.json"
            guard_path.write_text(
                json.dumps({"automationBlocked": False, "blockedUntilEpoch": 0, "joinTimestamps": []}),
                encoding="utf-8",
            )
            fake_sock = Path(tmp) / "rpc.sock"
            alerts: list[tuple[str, str]] = []
            token = "test_gateway_secret_token_123456"

            # Refuses non-loopback bind
            with self.assertRaises(PolicyViolationError):
                create_tdlib_http_gateway_server(
                    auth_token=token,
                    unix_socket_path=fake_sock,
                    bind_host="0.0.0.0",
                    bind_port=0,
                )

            def fake_invoker(_sp: Path, method: str, kwargs: dict) -> dict:
                if method == "get_unread_digest":
                    return {"unread_chats": 2}
                if method == "save_draft":
                    return {"draft_saved": True, "chat_id": kwargs.get("chat_id")}
                if method == "send_message":
                    return {"sent": True}
                if method == "join_chat_safe":
                    raise RuntimeError("TDLibError: 420 FLOOD_WAIT_312")
                return {"ok": True}

            srv = create_tdlib_http_gateway_server(
                auth_token=token,
                unix_socket_path=fake_sock,
                bind_host="127.0.0.1",
                bind_port=0,
                tg_join_guard_path=guard_path,
                rpc_invoker=fake_invoker,
                lifelog_notify_fn=lambda t, b: alerts.append((t, b)),
            )
            port = srv.server_address[1]
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base_url = f"http://127.0.0.1:{port}"
            try:
                # 1. Bad token -> 401
                with self.assertRaises(RuntimeError) as ctx401:
                    call_tdlib_http_gateway(base_url, "wrong_token_0000000000", "get_unread_digest")
                self.assertIn("401", str(ctx401.exception))

                # 2. Safe read & draft methods succeed
                digest = call_tdlib_http_gateway(base_url, token, "get_unread_digest")
                self.assertEqual(digest["unread_chats"], 2)
                draft = call_tdlib_http_gateway(base_url, token, "save_draft", {"chat_id": 42, "text": "hi"})
                self.assertTrue(draft["draft_saved"])

                # 3. Unapproved send_message blocked with 403 [HUMAN_APPROVAL_REQUIRED]
                with self.assertRaises(RuntimeError) as ctx403:
                    call_tdlib_http_gateway(base_url, token, "send_message", {"chat_id": 42, "text": "hi"})
                self.assertIn("403", str(ctx403.exception))

                # 4. Explicit kirill_approved=True permits send_message
                sent = call_tdlib_http_gateway(
                    base_url, token, "send_message", {"chat_id": 42, "text": "hi"}, kirill_approved=True
                )
                self.assertTrue(sent["sent"])

                # 5. Disallowed raw_tdlib_query rejected
                with self.assertRaises(RuntimeError) as ctx_raw:
                    call_tdlib_http_gateway(base_url, token, "raw_tdlib_query", {"method": "destroy"})
                self.assertIn("403", str(ctx_raw.exception))

                # 6. FLOOD_WAIT immediately trips tg_join_guard.json fail-closed (0 retries) & alerts Lifelog
                with self.assertRaises(RuntimeError) as ctx_flood:
                    call_tdlib_http_gateway(base_url, token, "join_chat_safe", {"chat_id": -1001})
                self.assertIn("423", str(ctx_flood.exception))
                persisted_guard = json.loads(guard_path.read_text(encoding="utf-8"))
                self.assertTrue(persisted_guard["automationBlocked"])
                self.assertEqual(len(alerts), 1)
            finally:
                srv.shutdown()
                srv.server_close()


class CircuitBreakerAndConfigSyncTests(unittest.TestCase):
    def test_eight_guard_or_merge_blast_radius_schema_preservation_and_scoped_unlock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mac_root = Path(tmp) / "mac"
            cloud_root = Path(tmp) / "cloud"

            # Seed real production guard schemas (intentionally omitting instagram/target_creators_and_limits.json
            # and seeding .platform_circuit_breaker.json as {} to verify zero false-positive freezes)
            for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
                if spec.platform_key == "instagram":
                    continue
                for root in (mac_root, cloud_root):
                    p = root / spec.relative_path
                    p.parent.mkdir(parents=True, exist_ok=True)
                    if spec.is_platform_map_schema:
                        p.write_text("{}\n", encoding="utf-8")
                    elif spec.platform_key == "linkedin":
                        p.write_text(
                            json.dumps(
                                {
                                    "automationBlocked": True,
                                    "automationBlockedBy": "kirill",
                                    "automationBlockedReason": "Manual freeze except incoming DMs",
                                    "allowedOperationsWhileBlocked": ["dm_auto_reply", "scan_dms", "reply_dm"],
                                    "dailyHardLimits": {"maxFollowsPerDay": 0, "maxUnfollowsPerDay": 0},
                                    "targetCreators": ["@alice"],
                                }
                            ),
                            encoding="utf-8",
                        )
                    else:
                        base: dict = {"automationBlocked": False}
                        if spec.is_limits_schema:
                            base["targetCreators"] = ["@alice"]
                            base["dailyHardLimits"] = {"maxFollowsPerDay": 0, "maxUnfollowsPerDay": 0}
                            base["allowedOperationsWhileBlocked"] = ["read"]
                        elif spec.platform_key == "fb_marketplace":
                            base["hardLimits"] = {"maxLiveScansPerDay": 16}
                            base["deliveryMode"] = "draft_only"
                        p.write_text(json.dumps(base), encoding="utf-8")

            # 1. Initial sync with unblocked Threads + empty {} .platform_circuit_breaker.json:
            #    - Must NOT false-freeze threads, instagram, facebook, fb_marketplace, or gear_global
            #    - Must preserve LinkedIn's human-curated DM allowlist!
            clean_merge = merge_circuit_breaker_guards(mac_root, cloud_root)
            self.assertFalse(clean_merge["threads"]["automationBlocked"])
            self.assertFalse(clean_merge["instagram"]["automationBlocked"])
            self.assertFalse(clean_merge["facebook"]["automationBlocked"])
            self.assertFalse(clean_merge["fb_marketplace"]["automationBlocked"])
            self.assertFalse(clean_merge["gear_global"]["automationBlocked"])
            self.assertTrue(clean_merge["linkedin"]["automationBlocked"])

            m_li = json.loads(
                (mac_root / "Projects/social-media/linkedin/target_creators_and_limits.json").read_text(encoding="utf-8")
            )
            self.assertEqual(
                m_li["allowedOperationsWhileBlocked"],
                ["dm_auto_reply", "scan_dms", "reply_dm"],
            )

            # 2. Now trip Threads on Cloud -> propagates across Instagram + Facebook + FB Marketplace + Gear Global!
            c_threads = cloud_root / "Projects/social-media/threads/target_creators_and_limits.json"
            t_obj = json.loads(c_threads.read_text(encoding="utf-8"))
            t_obj["automationBlocked"] = True
            t_obj["automationBlockedBy"] = "challenge_circuit_breaker"
            t_obj["automationBlockedReason"] = "checkpoint_challenge_detected"
            c_threads.write_text(json.dumps(t_obj), encoding="utf-8")

            merged = merge_circuit_breaker_guards(mac_root, cloud_root)
            self.assertTrue(merged["threads"]["automationBlocked"])
            self.assertTrue(merged["instagram"]["automationBlocked"])
            self.assertTrue(merged["facebook"]["automationBlocked"])
            self.assertTrue(merged["fb_marketplace"]["automationBlocked"])
            self.assertTrue(merged["gear_global"]["automationBlocked"])
            self.assertFalse(merged["twitter"]["automationBlocked"])
            self.assertFalse(merged["vk"]["automationBlocked"])

            # Verify .platform_circuit_breaker.json received nested cb["facebook"]["automationBlocked"] == True
            cb_disk = json.loads(
                (mac_root / "Projects/hcmc-gear-sale/.platform_circuit_breaker.json").read_text(encoding="utf-8")
            )
            self.assertTrue(cb_disk["facebook"]["automationBlocked"])

            # Verify newly frozen threads cleared allowedOperationsWhileBlocked to [] while preserving targetCreators
            m_th = json.loads(
                (mac_root / "Projects/social-media/threads/target_creators_and_limits.json").read_text(encoding="utf-8")
            )
            self.assertEqual(m_th["targetCreators"], ["@alice"])
            self.assertEqual(m_th["dailyHardLimits"]["maxFollowsPerDay"], 0)
            self.assertEqual(m_th["allowedOperationsWhileBlocked"], [])

            # Scoped unlock requires both --unlock-platform and --unlock-reason
            with self.assertRaises(PolicyViolationError):
                merge_circuit_breaker_guards(
                    mac_root, cloud_root, kirill_confirmed_unlock=True, unlock_platforms={"threads"}, unlock_reason=""
                )

            # Unlocking threads + instagram clears them while leaving facebook/marketplace frozen until unlocked
            unlocked = merge_circuit_breaker_guards(
                mac_root,
                cloud_root,
                kirill_confirmed_unlock=True,
                unlock_platforms={"threads", "instagram"},
                unlock_reason="Verified clean account status manually on residential Mac",
            )
            self.assertFalse(unlocked["threads"]["automationBlocked"])
            self.assertFalse(unlocked["instagram"]["automationBlocked"])
            self.assertTrue(unlocked["facebook"]["automationBlocked"])
            self.assertTrue(unlocked["fb_marketplace"]["automationBlocked"])

    def test_out_of_band_tg_join_guard_merge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            m_guard = Path(tmp) / "mac_tdlib" / "tg_join_guard.json"
            c_guard = Path(tmp) / "cloud_tdlib" / "tg_join_guard.json"
            m_guard.parent.mkdir(parents=True)
            c_guard.parent.mkdir(parents=True)
            m_guard.write_text(
                json.dumps({"automationBlocked": False, "blockedUntilEpoch": 100, "joinTimestamps": [10.5, 20.5]}),
                encoding="utf-8",
            )
            c_guard.write_text(
                json.dumps({"automationBlocked": True, "blockedUntilEpoch": 500, "joinTimestamps": [20.5, 30.5]}),
                encoding="utf-8",
            )
            merged = merge_tg_join_guard_files(m_guard, c_guard)
            self.assertTrue(merged["automationBlocked"])
            self.assertEqual(merged["blockedUntilEpoch"], 500)
            self.assertEqual(merged["joinTimestamps"], [10.5, 20.5, 30.5])


class TaskDedupAndEndToEndSyncTests(unittest.TestCase):
    def _seed_lifelog_db(self, db_path: Path, rows: list[dict]) -> None:
        db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(db_path))
        try:
            conn.execute("PRAGMA journal_mode = WAL")
            conn.executescript(BASE_AGENT_TASKS_DDL)
            cols = [
                "id",
                "title",
                "details",
                "status",
                "priority",
                "category",
                "target_agent",
                "target_project",
                "source_quote",
                "source_day_key",
                "source_start_time",
                "execution_result",
                "push_required",
                "dedupe_fingerprint",
                "created_at",
                "updated_at",
                "decided_at",
                "completed_at",
            ]
            sql = f"INSERT INTO agent_tasks ({','.join(cols)}) VALUES ({','.join('?' for _ in cols)})"
            with conn:
                for r in rows:
                    conn.execute(sql, [r.get(c) for c in cols])
        finally:
            conn.close()

    def test_bidirectional_lifelog_lww_monotonicity_and_semantic_dedup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mac_db = Path(tmp) / "mac" / "lifelog.sqlite"
            cloud_db = Path(tmp) / "cloud" / "lifelog.sqlite"

            # Task 1: Same ID, completed on Cloud while still 'approved' on Mac -> completed MUST win
            # Task 2a (Mac) & Task 2b (Cloud): Duplicate spoken task with different UUIDs -> collapsed into 1!
            # Task 3: Created only on Cloud while Mac slept -> synced back to Mac!
            self._seed_lifelog_db(
                mac_db,
                [
                    {
                        "id": "task-1",
                        "title": "Run nightly GSC audit",
                        "details": "",
                        "status": "approved",
                        "priority": "normal",
                        "category": "operations",
                        "target_agent": "orchestrator",
                        "target_project": "cognee",
                        "source_quote": "",
                        "source_day_key": "2026-12-17",
                        "source_start_time": "08:00:00",
                        "execution_result": "",
                        "push_required": 1,
                        "dedupe_fingerprint": "fp-1",
                        "created_at": 1000.0,
                        "updated_at": 1100.0,
                        "decided_at": 1050.0,
                        "completed_at": None,
                    },
                    {
                        "id": "dup-mac-uuid",
                        "title": "Check RevenueCat webhook latency in stores monetization",
                        "details": "From Mac voice tap",
                        "status": "pending_approval",
                        "priority": "high",
                        "category": "engineering",
                        "target_agent": "orchestrator",
                        "target_project": "stores-monetization-mcp",
                        "source_quote": "",
                        "source_day_key": "2026-12-17",
                        "source_start_time": "09:10:00",
                        "execution_result": "",
                        "push_required": 1,
                        "dedupe_fingerprint": "",
                        "created_at": 2000.0,
                        "updated_at": 2000.0,
                        "decided_at": None,
                        "completed_at": None,
                    },
                ],
            )
            self._seed_lifelog_db(
                cloud_db,
                [
                    {
                        "id": "task-1",
                        "title": "Run nightly GSC audit",
                        "details": "",
                        "status": "completed",
                        "priority": "normal",
                        "category": "operations",
                        "target_agent": "orchestrator",
                        "target_project": "cognee",
                        "source_quote": "",
                        "source_day_key": "2026-12-17",
                        "source_start_time": "08:00:00",
                        "execution_result": "Indexed 42 queries",
                        "push_required": 0,
                        "dedupe_fingerprint": "fp-1",
                        "created_at": 1000.0,
                        "updated_at": 1250.0,
                        "decided_at": 1050.0,
                        "completed_at": 1250.0,
                    },
                    {
                        "id": "dup-cloud-uuid",
                        "title": "Check RevenueCat webhook latency in stores-monetization!",
                        "details": "From Cloud transcript sync",
                        "status": "pending_approval",
                        "priority": "high",
                        "category": "engineering",
                        "target_agent": "orchestrator",
                        "target_project": "stores-monetization-mcp",
                        "source_quote": "",
                        "source_day_key": "2026-12-17",
                        "source_start_time": "09:10:05",
                        "execution_result": "",
                        "push_required": 1,
                        "dedupe_fingerprint": "",
                        "created_at": 2005.0,
                        "updated_at": 2005.0,
                        "decided_at": None,
                        "completed_at": None,
                    },
                    {
                        "id": "cloud-only-3",
                        "title": "Summarize morning Sentry errors",
                        "details": "",
                        "status": "pending_approval",
                        "priority": "normal",
                        "category": "engineering",
                        "target_agent": "orchestrator",
                        "target_project": "eng-live-mcp",
                        "source_quote": "",
                        "source_day_key": "2026-12-17",
                        "source_start_time": "09:20:00",
                        "execution_result": "",
                        "push_required": 1,
                        "dedupe_fingerprint": "fp-3",
                        "created_at": 3000.0,
                        "updated_at": 3000.0,
                        "decided_at": None,
                        "completed_at": None,
                    },
                ],
            )

            summary = reconcile_lifelog_databases(
                mac_db,
                cloud_db,
                dedup_ledger_path=Path(tmp) / "dedup_ledger.json",
            )
            self.assertEqual(summary["duplicates_collapsed"], 1)
            self.assertEqual(summary["new_to_mac"], 2)

            conn = sqlite3.connect(str(mac_db))
            conn.row_factory = sqlite3.Row
            try:
                rows = {r["id"]: dict(r) for r in conn.execute("SELECT * FROM agent_tasks")}
            finally:
                conn.close()

            self.assertEqual(rows["task-1"]["status"], "completed")
            self.assertEqual(rows["task-1"]["execution_result"], "Indexed 42 queries")
            self.assertIn("cloud-only-3", rows)
            # Canonical duplicate stays pending_approval; shadow duplicate is dismissed with push_required=0
            self.assertEqual(rows["dup-mac-uuid"]["status"], "pending_approval")
            self.assertEqual(rows["dup-cloud-uuid"]["status"], "dismissed")
            self.assertEqual(rows["dup-cloud-uuid"]["push_required"], 0)

    def test_single_owner_task_lease_and_contour_affinity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = TaskExecutionLeaseStore(Path(tmp) / "leases.json")

            # Cloud cannot claim a mac_local browser/Xcode task
            denied = store.claim_workload(
                "social-reply-wave",
                claiming_contour=CONTOUR_CLOUD_24X7,
                owner_host="cloud-ubuntu",
                command_or_prompt="node scripts/twitter.js scan-unanswered",
            )
            self.assertFalse(denied.acquired)
            self.assertIn("contour_mismatch", denied.reason)

            # Cloud claims a cloud_24x7 task; Mac cannot double-claim while lease is active or completed
            c_claim = store.claim_workload(
                "daily-gmail-triage",
                claiming_contour=CONTOUR_CLOUD_24X7,
                owner_host="cloud-ubuntu",
                command_or_prompt="node gmail_triage_logger.mjs",
                idempotency_key="gmail-2026-12-17",
            )
            self.assertTrue(c_claim.acquired)

            m_dup = store.claim_workload(
                "daily-gmail-triage",
                claiming_contour=CONTOUR_MAC_LOCAL,
                owner_host="macbook-pro",
                command_or_prompt="node gmail_triage_logger.mjs",
                idempotency_key="gmail-2026-12-17",
            )
            self.assertFalse(m_dup.acquired)

            self.assertTrue(store.complete_workload("daily-gmail-triage", lease_token=c_claim.lease_token))

            after_done = store.claim_workload(
                "daily-gmail-triage",
                claiming_contour=CONTOUR_MAC_LOCAL,
                owner_host="macbook-pro",
                command_or_prompt="node gmail_triage_logger.mjs",
                idempotency_key="gmail-2026-12-17",
            )
            self.assertFalse(after_done.acquired)
            self.assertEqual(after_done.reason, "already_completed_idempotency_key")

    def test_full_end_to_end_staged_sync_and_alert_sanitization(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mac_home = Path(tmp) / "Users" / "dev"
            cloud_root = Path(tmp) / "cloud_stage"
            cfg = mac_home / ".gemini" / "config"
            (cfg / "skills" / "platform-ban-guard").mkdir(parents=True)
            (cfg / "sidecars" / "twitter-wave").mkdir(parents=True)
            (cfg / "sidecars" / "daily-gmail-triage").mkdir(parents=True)
            (cfg / "projects").mkdir(parents=True)

            (cfg / "GEMINI.md").write_text("# Global Rules\nPath: /Users/dev/Projects\n", encoding="utf-8")
            (cfg / "skills" / "platform-ban-guard" / "SKILL.md").write_text("# Skill\n", encoding="utf-8")
            (cfg / "hooks.json").write_text(
                json.dumps(
                    {
                        "global-browser-recorder": {
                            "enabled": True,
                            "PreToolUse": [{"matcher": "run_command", "hooks": [{"type": "command", "command": "/Users/dev/.local/bin/node /Users/dev/Projects/social-media/browser-recorder/antigravity_hook.mjs PreToolUse"}]}],
                        }
                    }
                ),
                encoding="utf-8",
            )
            (cfg / "mcp_config.json").write_text(
                json.dumps(
                    {
                        "mcpServers": {
                            "iphone": {"command": "/Users/dev/Projects/iphone/run.sh"},
                            "twitter": {"command": "/Users/dev/.local/bin/node", "args": ["/Users/dev/Projects/social-media/mcp_twitter.js"]},
                            "cognee": {"command": "/opt/homebrew/bin/python3", "args": ["/Users/dev/.gemini/antigravity/scratch/cognee-memory/mcp.py"]},
                            "telegram": {"command": "python3", "args": ["/Users/dev/Projects/telegram-tdlib-manager/mcp_server.py"]},
                        }
                    }
                ),
                encoding="utf-8",
            )
            (cfg / "sidecars" / "twitter-wave" / "sidecar.json").write_text(
                json.dumps({"enabled": True, "projectId": "proj-tw-1", "args": ["0 */1 * * *", "scan twitter"]}),
                encoding="utf-8",
            )
            (cfg / "sidecars" / "daily-gmail-triage" / "sidecar.json").write_text(
                json.dumps({"enabled": True, "projectId": "proj-gm-2", "args": ["30 8 * * *", "gmail_triage_logger.mjs"]}),
                encoding="utf-8",
            )
            (cfg / "config.json").write_text(
                json.dumps(
                    {
                        "sidecars": {
                            "twitter-wave": {"projectId": "proj-tw-1", "enabled": True},
                            "daily-gmail-triage": {"projectId": "proj-gm-2", "enabled": True},
                        }
                    }
                ),
                encoding="utf-8",
            )

            res = execute_staged_or_local_sync(
                mac_home=mac_home,
                cloud_root=cloud_root,
                cloud_home_str="/home/agy",
                promote_leader="cloud",
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["config_sync"]["included_mcps"], ["cognee", "telegram"])
            self.assertEqual(res["config_sync"]["excluded_mcps"], ["iphone", "twitter"])
            self.assertIn("twitter-wave", res["config_sync"]["disabled_mac_local_sidecars"])
            self.assertIn("daily-gmail-triage", res["config_sync"]["enabled_sidecars"])

            # Verify cloud config.json preserved unique projectIds while disabling twitter-wave
            cloud_cfg = json.loads((cloud_root / ".gemini" / "config" / "config.json").read_text(encoding="utf-8"))
            self.assertEqual(cloud_cfg["sidecars"]["twitter-wave"]["projectId"], "proj-tw-1")
            self.assertFalse(cloud_cfg["sidecars"]["twitter-wave"]["enabled"])
            self.assertTrue(cloud_cfg["sidecars"]["daily-gmail-triage"]["enabled"])

            # Verify hooks.json enabled platform-ban-guard on BOTH Mac and Cloud, and disabled browser-recorder on Cloud
            cloud_hooks = json.loads((cloud_root / ".gemini" / "config" / "hooks.json").read_text(encoding="utf-8"))
            mac_hooks = json.loads((cfg / "hooks.json").read_text(encoding="utf-8"))
            self.assertTrue(cloud_hooks["platform-ban-guard"]["enabled"])
            self.assertTrue(mac_hooks["platform-ban-guard"]["enabled"])
            self.assertFalse(cloud_hooks["global-browser-recorder"]["enabled"])
            self.assertTrue(mac_hooks["global-browser-recorder"]["enabled"])

            # Verify Telegram on Cloud uses isolated /var/lib/antigravity-cloud/tdlib_data_cloud
            cloud_mcp = json.loads((cloud_root / ".gemini" / "config" / "mcp_config.json").read_text(encoding="utf-8"))
            self.assertEqual(
                cloud_mcp["mcpServers"]["telegram"]["env"]["TDLIB_DB_DIR"],
                "/var/lib/antigravity-cloud/tdlib_data_cloud",
            )

            # Verify leader fence promoted to cloud
            ok_fence, _ = verify_leader_fence_state(cloud_root / ".gemini" / "config" / "cron_leader_fence.json", "cloud")
            self.assertTrue(ok_fence)

        # Verify Lifelog plain-text sanitizer strips HTML & all long dashes
        cleaned = format_lifelog_alert_text("<b>Alert</b> — cloud – mac -- sync - ok")
        self.assertNotIn("<b>", cleaned)
        self.assertNotIn("\u2014", cleaned)
        self.assertNotIn("\u2013", cleaned)
        self.assertNotIn("--", cleaned)
        self.assertNotIn(" - ", cleaned)


if __name__ == "__main__":
    unittest.main()
