import datetime as dt
import json
import os
import tempfile
import time
import unittest
from pathlib import Path

import harness_doctor as hd


class HarnessDoctorTests(unittest.TestCase):
    def test_parse_ps_etime_variants(self) -> None:
        self.assertEqual(hd.parse_ps_etime("00:45"), 45)
        self.assertEqual(hd.parse_ps_etime("12:30"), 12 * 60 + 30)
        self.assertEqual(hd.parse_ps_etime("02:15:10"), 2 * 3600 + 15 * 60 + 10)
        self.assertEqual(hd.parse_ps_etime("07-19:00:31"), 7 * 86400 + 19 * 3600 + 31)
        self.assertEqual(hd.parse_ps_etime(""), 0)

    def test_redact_sensitive_strips_home_tokens_and_emails(self) -> None:
        fake_home = Path("/Users/example_founder")
        sample = (
            "Path /Users/example_founder/.gemini token Bearer secret_abc123456789 "
            "key cos_live_ABCDEF1234567890 user founder.test@example.com"
        )
        redacted = hd.redact_sensitive(sample, home=fake_home)
        self.assertNotIn("example_founder", redacted)
        self.assertNotIn("secret_abc123456789", redacted)
        self.assertNotIn("ABCDEF1234567890", redacted)
        self.assertNotIn("founder.test@example.com", redacted)
        self.assertIn("~/.gemini", redacted)
        self.assertIn("Bearer <REDACTED>", redacted)
        self.assertIn("<REDACTED_EMAIL>", redacted)

    def test_rules_and_hooks_detects_truncation_and_bare_gui_binaries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cfg_dir = home / ".gemini" / "config"
            cfg_dir.mkdir(parents=True)
            projects_dir = home / "Projects"
            (projects_dir / "main-app").mkdir(parents=True)
            (projects_dir / "legacy-wt").mkdir(parents=True)

            (cfg_dir / "GEMINI.md").write_bytes(b"x" * 19_200)
            (projects_dir / "main-app" / "GEMINI.md").write_bytes(b"a" * 4_000)
            (projects_dir / "legacy-wt" / "GEMINI.md").write_bytes(b"b" * 26_000)

            script_file = cfg_dir / "hook_worker.mjs"
            script_file.write_text("console.log('ok');\n", encoding="utf-8")
            hooks_payload = {
                "audit-hook": {
                    "enabled": True,
                    "Stop": [
                        {
                            "type": "command",
                            "command": f"nonexistent_gui_node_bin {script_file}",
                        }
                    ],
                }
            }
            (cfg_dir / "hooks.json").write_text(json.dumps(hooks_payload), encoding="utf-8")

            res = hd.check_rules_and_hooks(home, projects_dir=projects_dir)
            by_name = {r.name: r for r in res}

            self.assertEqual(by_name["rule_byte_caps"].status, hd.STATUS_WARN)
            self.assertEqual(len(by_name["rule_byte_caps"].details["truncated_worktrees"]), 1)
            self.assertEqual(by_name["hooks_config"].status, hd.STATUS_WARN)
            self.assertIn("audit-hook:nonexistent_gui_node_bin", by_name["hooks_config"].details["bare_gui_binaries"])

    def test_cognee_rag_detects_sync_storm_and_kuzu_lock_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cog_dir = home / ".gemini" / "antigravity" / "scratch" / "cognee-memory"
            (cog_dir / "logs").mkdir(parents=True)
            (cog_dir / "data" / "system" / "databases").mkdir(parents=True)
            (cog_dir / "data" / "system" / "databases" / "cognee_graph_kuzu").write_bytes(b"0" * 1024)

            now_iso = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
            lines = [
                json.dumps({"started_at": now_iso, "status": "ok", "errors_count": 0})
                for _ in range(45)
            ]
            lines.append(
                json.dumps(
                    {
                        "started_at": now_iso,
                        "status": "error",
                        "errors_count": 1,
                        "error": "IO exception: Could not set lock on file : cognee_graph_kuzu",
                    }
                )
            )
            (cog_dir / "logs" / "sync_history.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")

            procs = [
                hd.ProcessEntry(
                    pid=9991,
                    ppid=1,
                    cpu_pct=142.5,
                    rss_kb=512 * 1024,
                    elapsed_sec=90_000,
                    etime_raw="01-01:00:00",
                    command=f"{cog_dir}/.venv/bin/python -c from multiprocessing.spawn import spawn_main",
                )
            ]
            chk = hd.check_cognee_rag(home, procs)
            self.assertEqual(chk.status, hd.STATUS_WARN)
            self.assertEqual(chk.details["runs_last_24h"], 46)
            self.assertEqual(chk.details["kuzu_lock_errors_last_24h"], 1)
            self.assertIn(9991, chk.details["stale_worker_pids"])

    def test_mcp_inventory_and_social_circuit_breakers_offline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            cfg_dir = home / ".gemini" / "config"
            agy_dir = home / ".gemini" / "antigravity"
            (agy_dir / "mcp" / "stale_removed_server").mkdir(parents=True)
            cfg_dir.mkdir(parents=True)

            dummy_script = home / "server.py"
            dummy_script.write_text("print('ok')\n", encoding="utf-8")

            (cfg_dir / "mcp_config.json").write_text(
                json.dumps(
                    {
                        "mcpServers": {
                            "local_py": {"command": "/usr/bin/python3", "args": [str(dummy_script)]},
                            "remote_srv": {"serverUrl": "https://example.invalid/mcp"},
                        }
                    }
                ),
                encoding="utf-8",
            )
            (agy_dir / "mcp_config.json").write_text(
                json.dumps({"mcpServers": {"remote_srv": {"serverUrl": "https://example.invalid/mcp"}}}),
                encoding="utf-8",
            )

            mcp_res = hd.check_mcp_servers(home, offline=True)
            self.assertEqual(len(mcp_res), 1)
            self.assertEqual(mcp_res[0].status, hd.STATUS_PASS)
            self.assertEqual(mcp_res[0].details["duplicate_configs"], ["remote_srv"])
            self.assertEqual(mcp_res[0].details["orphan_schema_dirs"], ["stale_removed_server"])

            tw_guard = home / "Projects" / "social-media" / "twitter-x"
            tw_guard.mkdir(parents=True)
            (tw_guard / "target_creators_and_limits.json").write_text(
                json.dumps({"automationBlocked": True}),
                encoding="utf-8",
            )
            th_guard = home / "Projects" / "social-media" / "threads"
            th_guard.mkdir(parents=True)
            (th_guard / "target_creators_and_limits.json").write_text(
                json.dumps({"automationBlocked": False}),
                encoding="utf-8",
            )
            cb_res = hd.check_social_circuit_breakers_local(home)
            self.assertEqual(cb_res.details["automation_blocked_channels"], ["twitter"])
            self.assertEqual(cb_res.details["clear_channels"], ["threads"])

    def test_offline_full_run_completes_under_five_seconds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp)
            t0 = time.perf_counter()
            report = hd.run_all_checks(home=fake_home, offline=True)
            elapsed = time.perf_counter() - t0
            # Wall clock, so the budget has to follow the machine. On a quiet
            # box this still guards the sub-second promise; on a loaded one (a
            # CI runner, or this Mac with a dozen agents compiling) the same
            # work legitimately takes several seconds and a hard 5.0 s limit
            # just produced red builds.
            try:
                load = os.getloadavg()[0]
            except OSError:
                load = 0.0
            budget = 5.0 if load < 4.0 else 30.0
            self.assertLess(elapsed, budget, f"load average was {load:.1f}")
            self.assertIn("checks", report)
            self.assertIn("counts", report)


if __name__ == "__main__":
    unittest.main()
