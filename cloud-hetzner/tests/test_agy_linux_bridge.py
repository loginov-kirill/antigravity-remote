#!/usr/bin/env python3
"""
Automated Unit & Wire-Protocol Compatibility Tests for `agy_linux_bridge.py`.

Verifies:
1. NIST SP 800-38D AES-256-GCM, HKDF-SHA256, deterministic `ntfy.sh` topic, and
   `SharedRendezvousCrypto` `v1:<base64>` beacon round-trip compatibility.
2. Bearer token authentication & reverse-proxy (`X-Forwarded-For`) untrusted header enforcement.
3. Live headless `agy --input-format stream-json --output-format stream-json` subprocess
   orchestration (`POST /api/chat/new`, multi-turn `stdin` reuse, `GET /api/chat/{id}/messages`,
   FNV-1a `ETag` -> `304 Not Modified`, `gzip`, and `prefetch=1` vs read state transitions).
4. Queued follow-up messages (`WHEN_IDLE`), `/cancel-queued`, `/send-queued`, and `/stop`.
5. Interactive `ask_question` -> `POST /api/chat/{id}/answer` and terminal `ERROR` -> `POST /api/chat/{id}/retry`.
6. LWW Color tags, LWW Done flags, Pin/Archive/Delete, Artifacts, Lesson #15 Markdown media
   extraction + path-traversal blocking, Git Diff, Models, Account Ultra quotas, Analytics,
   and real-time SSE streaming on both `GET /api/stream` and `GET /api/events`.
"""

from __future__ import annotations

import asyncio
import gzip
import json
import os
import sqlite3
import stat
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

CLOUD_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

from agy_bridge_crypto import (  # noqa: E402
    aes256_gcm_open_pure,
    aes256_gcm_seal_pure,
    build_pairing_uri,
    compute_fnv1a_etag,
    decrypt_rendezvous_beacon_envelope,
    derive_ntfy_rendezvous_topic,
    encrypt_rendezvous_beacon_envelope,
)
from agy_linux_bridge import (  # noqa: E402
    AntigravityLinuxBridge,
    BridgeConfig,
    IdempotencyLedger,
    LiveClaudeSession,
    is_internal_cli_diagnostic,
    utc_now_iso,
)


FAKE_AGY_SCRIPT = textwrap.dedent(
    """\
    #!/usr/bin/env python3
    import json
    import os
    import signal
    import sqlite3
    import sys
    import time
    import uuid
    from pathlib import Path

    args = sys.argv[1:]

    # Subcommands
    if args and args[0] == "models":
        sys.stdout.write("\\r⠋ Fetching available models...\\r")
        sys.stdout.write("gemini-4-carbon-high           Gemini 4 Carbon (High)\\n")
        sys.stdout.write("gemini-4-neon-medium           Gemini 4 Neon (Medium)\\n")
        sys.stdout.write("claude-opus-5-5-high           Claude Opus 5.5 (High)\\n")
        sys.exit(0)

    if args and args[0] == "login" and "--status" in args:
        sys.stdout.write("Signed in as cloud-founder@example.com (Google OAuth).\\n")
        sys.exit(0)

    if args and args[0] == "usage" and "--json" in args:
        payload = {
            "conversation_id": "",
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "description": "Google AI Ultra quota summary",
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Gemini 4 Carbon, Neon, Hydrogen",
                            "buckets": [
                                {
                                    "id": "gemini-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "window": "weekly",
                                    "remaining_fraction": 0.82,
                                    "reset_time": "2026-12-23T06:00:00Z",
                                },
                                {
                                    "id": "gemini-5h",
                                    "name": "Five Hour Limit Remaining",
                                    "window": "5h",
                                    "remaining_fraction": 0.96,
                                    "reset_time": "2026-12-17T04:00:00Z",
                                },
                            ],
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Claude Opus 5.5, Sonnet 5.5",
                            "buckets": [
                                {
                                    "id": "3p-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "window": "weekly",
                                    "remaining_fraction": 0.91,
                                    "reset_time": "2026-12-23T08:00:00Z",
                                }
                            ],
                        },
                    ],
                },
            },
        }
        sys.stdout.write(json.dumps(payload) + "\\n")
        sys.exit(0)

    # Guard against forbidden `-p` / `--print` flag mixed with `--input-format stream-json`
    if "-p" in args or "--print" in args:
        sys.stderr.write("Error: -p/--print must not be combined with --input-format stream-json\\n")
        sys.exit(2)

    assert os.environ.get("AGY_CLI_DISABLE_AUTO_UPDATE") == "true", "Auto-update lock guard missing"

    conv_id = str(uuid.uuid4())
    model_slug = "gemini-4-carbon-high"
    for i, a in enumerate(args):
        if a in ("--conversation", "-r", "--resume") and i + 1 < len(args):
            conv_id = args[i + 1]
        elif a == "--model" and i + 1 < len(args):
            model_slug = args[i + 1]

    cli_dir = Path(os.environ["AGY_CLI_DIR"])
    brain_logs = cli_dir / "brain" / conv_id / ".system_generated" / "logs"
    brain_logs.mkdir(parents=True, exist_ok=True)
    transcript_file = brain_logs / "transcript.jsonl"

    interrupted = False

    def _on_sigint(signum, frame):
        global interrupted
        interrupted = True
        out = {
            "event": "result",
            "result": {
                "conversation_id": conv_id,
                "status": "INTERRUPTED",
                "response": "",
                "duration_seconds": 0.1,
                "num_turns": 1,
                "usage": {"input_tokens": 10, "output_tokens": 0, "thinking_tokens": 0, "cache_read_tokens": 0, "total_tokens": 10},
            },
        }
        sys.stdout.write(json.dumps(out) + "\\n")
        sys.stdout.flush()
        sys.exit(0)

    signal.signal(signal.SIGINT, _on_sigint)

    init_ev = {
        "event": "init",
        "conversation_id": conv_id,
        "init": {
            "cwd": os.getcwd(),
            "model": model_slug,
            "tools": ["run_command", "write_file", "ask_question"],
            "permission_mode": "always-proceed",
        },
    }
    sys.stdout.write(json.dumps(init_ev) + "\\n")
    sys.stdout.flush()

    turn_num = 0
    step_idx = 0

    for raw_line in sys.stdin:
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        msg = json.loads(raw_line)
        if msg.get("event") != "user":
            sys.stdout.write(json.dumps({
                "event": "result",
                "result": {"conversation_id": conv_id, "status": "ERROR", "error": "missing user event"}
            }) + "\\n")
            sys.stdout.flush()
            sys.exit(1)

        turn_num += 1
        prompt = msg["message"]["content"]
        now_iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

        with open(transcript_file, "a", encoding="utf-8") as tf:
            tf.write(json.dumps({
                "step_index": step_idx,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": now_iso,
                "content": f"<USER_REQUEST>\\n{prompt}\\n</USER_REQUEST>",
            }) + "\\n")
        step_idx += 1

        if "SIMULATE_SLOW" in prompt:
            sys.stdout.write(json.dumps({
                "event": "step_update",
                "step_update": {
                    "conversation_id": conv_id,
                    "step_index": step_idx,
                    "state": "ACTIVE",
                    "step_type": "tool",
                    "tool_name": "run_command",
                    "tool_info": {"name": "run_command", "parameters": {"toolSummary": "Running long task"}},
                },
            }) + "\\n")
            sys.stdout.flush()
            for _ in range(30):
                if interrupted:
                    break
                time.sleep(0.05)

        if "SIMULATE_QUESTION" in prompt:
            sys.stdout.write(json.dumps({
                "event": "step_update",
                "step_update": {
                    "conversation_id": conv_id,
                    "step_index": step_idx,
                    "state": "ACTIVE",
                    "step_type": "tool",
                    "tool_name": "ask_question",
                    "tool_info": {
                        "name": "ask_question",
                        "parameters": {
                            "questions": [
                                {
                                    "question": "Select datacenter region:",
                                    "is_multi_select": False,
                                    "options": ["Falkenstein (fsn1)", "Nuremberg (nbg1)"],
                                }
                            ]
                        },
                    },
                },
            }) + "\\n")
            sys.stdout.write(json.dumps({
                "event": "result",
                "result": {
                    "conversation_id": conv_id,
                    "status": "WAITING",
                    "response": "",
                    "num_turns": turn_num,
                    "usage": {"input_tokens": 100, "output_tokens": 20, "thinking_tokens": 0, "cache_read_tokens": 0, "total_tokens": 120},
                },
            }) + "\\n")
            sys.stdout.flush()
            continue

        if "SIMULATE_ERROR" in prompt:
            with open(transcript_file, "a", encoding="utf-8") as tf:
                tf.write(json.dumps({
                    "step_index": step_idx,
                    "source": "SYSTEM",
                    "type": "ERROR_MESSAGE",
                    "status": "ERROR",
                    "created_at": now_iso,
                    "content": "Upstream model stream disconnected after retries",
                }) + "\\n")
            step_idx += 1
            sys.stdout.write(json.dumps({
                "event": "result",
                "result": {
                    "conversation_id": conv_id,
                    "status": "ERROR",
                    "response": "",
                    "error": "Upstream model stream disconnected after retries",
                    "num_turns": turn_num,
                    "usage": {"input_tokens": 80, "output_tokens": 0, "thinking_tokens": 0, "cache_read_tokens": 0, "total_tokens": 80},
                },
            }) + "\\n")
            sys.stdout.flush()
            sys.exit(1)

        # Normal response with tool + streaming text_delta + artifact creation
        brain_dir = cli_dir / "brain" / conv_id
        img_path = brain_dir / "chart.png"
        img_path.write_bytes(b"\\x89PNG\\r\\n\\x1a\\nFAKEPNG")
        art_path = brain_dir / "report.md"
        art_path.write_text(f"# Cloud Report\\n\\n![Architecture Chart]({img_path})\\n", encoding="utf-8")

        reply_text = f"Processed [{model_slug}] turn {turn_num}: {prompt} — see [report.md](file://{art_path})"

        sys.stdout.write(json.dumps({
            "event": "step_update",
            "step_update": {
                "conversation_id": conv_id,
                "step_index": step_idx,
                "state": "ACTIVE",
                "step_type": "agent_response",
                "text_delta": reply_text[:24],
            },
        }) + "\\n")
        sys.stdout.write(json.dumps({
            "event": "step_update",
            "step_update": {
                "conversation_id": conv_id,
                "step_index": step_idx,
                "state": "DONE",
                "step_type": "agent_response",
                "text_delta": reply_text[24:],
                "usage": {"input_tokens": 500, "output_tokens": 60, "thinking_tokens": 15, "cache_read_tokens": 200, "total_tokens": 560},
            },
        }) + "\\n")

        with open(transcript_file, "a", encoding="utf-8") as tf:
            tf.write(json.dumps({
                "step_index": step_idx,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": now_iso,
                "model": model_slug,
                "input_tokens": 500,
                "output_tokens": 60,
                "cache_read_tokens": 200,
                "content": reply_text,
            }) + "\\n")
        step_idx += 1

        # Also update conversation_summaries.db just like real agy CLI
        db_path = cli_dir / "conversation_summaries.db"
        conn = sqlite3.connect(str(db_path))
        conn.execute(
            "CREATE TABLE IF NOT EXISTS conversation_summaries ("
            "conversation_id text PRIMARY KEY, title text, preview text, step_count integer, "
            "last_modified_time datetime, workspace_uris text, status text, source text, "
            "project_id text, agent_name text, parent_conversation_id text, nesting_depth integer, "
            "not_fully_idle numeric, killed numeric, last_user_input_time datetime, app_data_dir text)"
        )
        conn.execute(
            "INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                conv_id,
                f"Task: {prompt[:40]}",
                reply_text[:80],
                step_idx,
                now_iso,
                f"file://{os.getcwd()}",
                "CASCADE_RUN_STATUS_IDLE",
                "cli",
                "",
                "",
                "",
                0,
                0,
                0,
                now_iso,
                str(cli_dir),
            ),
        )
        conn.commit()
        conn.close()

        sys.stdout.write(json.dumps({
            "event": "result",
            "result": {
                "conversation_id": conv_id,
                "status": "SUCCESS",
                "response": reply_text,
                "duration_seconds": 0.25,
                "num_turns": turn_num,
                "usage": {"input_tokens": 500, "output_tokens": 60, "thinking_tokens": 15, "cache_read_tokens": 200, "total_tokens": 560},
            },
        }) + "\\n")
        sys.stdout.flush()
    """
)

FAKE_CLAUDE_SCRIPT = textwrap.dedent(
    """\
    #!/usr/bin/env python3
    import json
    import os
    import sys
    import time
    import uuid
    from pathlib import Path

    args = sys.argv[1:]
    session_id = str(uuid.uuid4())
    model_slug = "default"
    for i, a in enumerate(args):
        if a in ("--session-id", "--resume") and i + 1 < len(args):
            session_id = args[i + 1]
        if a == "--model" and i + 1 < len(args):
            model_slug = args[i + 1]

    no_persist = "--no-session-persistence" in args
    claude_dir = Path(os.environ.get("CLAUDE_CONFIG_DIR", str(Path.home() / ".claude")))
    cwd_str = os.getcwd()
    slug = cwd_str.replace("/", "-")
    proj_dir = claude_dir / "projects" / slug
    if not no_persist:
        proj_dir.mkdir(parents=True, exist_ok=True)
    transcript_file = proj_dir / f"{session_id}.jsonl"

    pending_perm_req_id = None

    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        obj = json.loads(raw)
        t = obj.get("type")

        if t == "control_request":
            req_id = obj.get("request_id", "r1")
            req = obj.get("request") or {}
            sub = req.get("subtype")
            if sub == "initialize":
                resp = {
                    "type": "control_response",
                    "response": {
                        "subtype": "success",
                        "request_id": req_id,
                        "response": {
                            "models": [
                                {
                                    "value": "default",
                                    "displayName": "Default",
                                    "description": "Recommended Claude Code model",
                                    "supportsEffort": True,
                                    "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                                },
                                {
                                    "value": "claude-fable-5-1[1m]",
                                    "displayName": "Fable",
                                    "description": "Most capable",
                                    "supportsEffort": True,
                                    "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                                },
                                {
                                    "value": "sonnet",
                                    "displayName": "Sonnet",
                                    "description": "Balanced",
                                    "supportsEffort": True,
                                    "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
                                },
                            ],
                            "commands": [
                                {"name": "compact", "description": "Compact context", "builtin": True},
                                {"name": "review", "description": "Review code", "builtin": True},
                            ],
                            "account": {"subscriptionType": "Claude Max"},
                        },
                    },
                }
                sys.stdout.write(json.dumps(resp) + "\\n")
                sys.stdout.flush()
            elif sub == "set_model":
                model_slug = req.get("model") or "default"
                sys.stdout.write(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": req_id, "response": {}}}) + "\\n")
                sys.stdout.flush()
            elif sub == "interrupt":
                sys.stdout.write(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "Interrupted"}) + "\\n")
                sys.stdout.flush()
            continue

        if t == "control_response" and pending_perm_req_id:
            resp_obj = (obj.get("response") or {}).get("response") or {}
            behavior = resp_obj.get("behavior", "deny")
            pending_perm_req_id = None
            ans_reply = f"**TL;DR:** Permission {behavior} handled on {model_slug}."
            now_iso = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
            if not no_persist:
                with open(transcript_file, "a", encoding="utf-8") as tf:
                    tf.write(json.dumps({"type": "assistant", "cwd": cwd_str, "timestamp": now_iso, "message": {"role": "assistant", "content": [{"type": "text", "text": ans_reply}]}}) + "\\n")
            sys.stdout.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": ans_reply}]}}) + "\\n")
            sys.stdout.write(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": ans_reply}) + "\\n")
            sys.stdout.flush()
            continue

        if t == "user":
            msg = obj.get("message") or {}
            content = msg.get("content")
            if isinstance(content, list):
                prompt = "\\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
            else:
                prompt = str(content or "")
            now_iso = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
            if not no_persist:
                with open(transcript_file, "a", encoding="utf-8") as tf:
                    tf.write(json.dumps({"type": "user", "cwd": cwd_str, "timestamp": now_iso, "message": {"role": "user", "content": prompt}}) + "\\n")

            if "SIMULATE_CC_PERMISSION" in prompt:
                pending_perm_req_id = "perm_req_1"
                sys.stdout.write(json.dumps({
                    "type": "control_request",
                    "request_id": pending_perm_req_id,
                    "request": {
                        "subtype": "can_use_tool",
                        "tool_name": "Bash",
                        "tool_use_id": "tu_1",
                        "input": {"command": "pytest -q", "description": "Run unit tests"},
                        "decision_reason": "Needs shell execution",
                    },
                }) + "\\n")
                sys.stdout.flush()
                continue

            sys.stdout.write(json.dumps({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "Inspecting repo with Claude..."}},
            }) + "\\n")
            reply = f"**TL;DR:** Claude ({model_slug}) completed: {prompt[:160]}"
            if not no_persist:
                with open(transcript_file, "a", encoding="utf-8") as tf:
                    tf.write(json.dumps({"type": "assistant", "cwd": cwd_str, "timestamp": now_iso, "message": {"role": "assistant", "content": [{"type": "text", "text": reply}]}}) + "\\n")
            sys.stdout.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": reply}]}}) + "\\n")
            sys.stdout.write(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": reply}) + "\\n")
            sys.stdout.flush()
    """
)


class AgyLinuxBridgeTestCase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="agy_linux_bridge_test_")
        self.root = Path(self._tmp.name)

        self.cli_dir = self.root / "agy_cli"
        self.desktop_dir = self.root / "agy_desktop"
        self.config_dir = self.root / "gemini_config"
        self.claude_dir = self.root / "claude_config"
        self.projects_root = self.root / "Projects"
        self.data_dir = self.root / "bridge_data"

        for d in (
            self.cli_dir,
            self.desktop_dir,
            self.config_dir / "projects",
            self.config_dir / "skills" / "demo-skill",
            self.claude_dir / "projects",
            self.claude_dir / "commands",
            self.projects_root,
            self.data_dir,
        ):
            d.mkdir(parents=True, exist_ok=True)

        # Create a real git repository inside Projects/demo-repo
        self.demo_repo = self.projects_root / "demo-repo"
        self.demo_repo.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-b", "main", str(self.demo_repo)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(self.demo_repo), "config", "user.email", "ci@example.com"], check=True)
        subprocess.run(["git", "-C", str(self.demo_repo), "config", "user.name", "CI Bot"], check=True)
        (self.demo_repo / "app.py").write_text("print('v1')\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(self.demo_repo), "add", "app.py"], check=True)
        subprocess.run(["git", "-C", str(self.demo_repo), "commit", "-m", "init"], check=True, capture_output=True)
        # Modify working tree so `/diff` has real changes to report
        (self.demo_repo / "app.py").write_text("print('v2-cloud')\n", encoding="utf-8")

        # Write a migrated macOS project config JSON to verify Mac -> Linux URI remapping!
        proj_json = {
            "id": "proj-demo-uuid",
            "name": "demo-repo",
            "projectResources": {
                "resources": [
                    {"gitFolder": {"folderUri": "file:///Users/macfounder/Projects/demo-repo", "defaultBranch": "main"}}
                ]
            },
            "isWorkspaceOnly": False,
            "settings": {},
        }
        (self.config_dir / "projects" / "proj-demo-uuid.json").write_text(json.dumps(proj_json), encoding="utf-8")

        # Write an automation sidecar project JSON to verify Lesson #14 classification
        auto_json = {
            "id": "proj-auto-uuid",
            "name": "nightly-digest",
            "projectResources": {"resources": []},
            "settings": {"artifactReviewMode": "ARTIFACT_REVIEW_MODE_TURBO"},
        }
        (self.config_dir / "projects" / "proj-auto-uuid.json").write_text(json.dumps(auto_json), encoding="utf-8")

        # Write a sample skill SKILL.md
        (self.config_dir / "skills" / "demo-skill" / "SKILL.md").write_text(
            "---\nname: demo-skill\ndescription: Custom cloud verification skill\n---\n",
            encoding="utf-8",
        )

        # Install executable fake `agy` and `claude` CLIs
        self.fake_agy = self.root / "fake_agy.py"
        self.fake_agy.write_text(FAKE_AGY_SCRIPT, encoding="utf-8")
        os.chmod(self.fake_agy, os.stat(self.fake_agy).st_mode | stat.S_IXUSR)

        self.fake_claude = self.root / "fake_claude.py"
        self.fake_claude.write_text(FAKE_CLAUDE_SCRIPT, encoding="utf-8")
        os.chmod(self.fake_claude, os.stat(self.fake_claude).st_mode | stat.S_IXUSR)
        (self.claude_dir / "commands" / "ship.md").write_text("Run release checks\n", encoding="utf-8")

        self._prev_cli_env = os.environ.get("AGY_CLI_DIR")
        self._prev_claude_env = os.environ.get("CLAUDE_CONFIG_DIR")
        os.environ["AGY_CLI_DIR"] = str(self.cli_dir)
        os.environ["CLAUDE_CONFIG_DIR"] = str(self.claude_dir)

        self.token = "f" * 48
        self.cfg = BridgeConfig(
            bind_host="127.0.0.1",
            port=0,  # ephemeral port
            host_name="Hetzner-FSN1-Test",
            auth_token=self.token,
            trust_loopback_without_token=False,
            public_url="https://agy-test.example.com",
            publish_rendezvous=False,
            agy_bin=str(self.fake_agy),
            claude_bin=str(self.fake_claude),
            claude_dir=self.claude_dir,
            agy_cli_dir=self.cli_dir,
            agy_desktop_dir=self.desktop_dir,
            gemini_config_dir=self.config_dir,
            projects_root=self.projects_root,
            data_dir=self.data_dir,
            default_model="gemini-4-carbon-high",
            skip_permissions=True,
        )
        self.bridge = AntigravityLinuxBridge(self.cfg)
        host, port = await self.bridge.start()
        self.base_url = f"http://{host}:{port}"

    async def asyncTearDown(self) -> None:
        await self.bridge.stop()
        if self._prev_cli_env is None:
            os.environ.pop("AGY_CLI_DIR", None)
        else:
            os.environ["AGY_CLI_DIR"] = self._prev_cli_env
        if self._prev_claude_env is None:
            os.environ.pop("CLAUDE_CONFIG_DIR", None)
        else:
            os.environ["CLAUDE_CONFIG_DIR"] = self._prev_claude_env
        self._tmp.cleanup()

    async def _http(
        self,
        path: str,
        method: str = "GET",
        body: Optional[bytes] = None,
        headers: Optional[Dict[str, str]] = None,
        auth: bool = True,
    ) -> Tuple[int, Dict[str, str], bytes]:
        hdrs = dict(headers or {})
        if auth and "Authorization" not in hdrs and "X-Bridge-Token" not in hdrs:
            hdrs["Authorization"] = f"Bearer {self.token}"

        def _do() -> Tuple[int, Dict[str, str], bytes]:
            req = urllib.request.Request(f"{self.base_url}{path}", data=body, method=method, headers=hdrs)
            try:
                with urllib.request.urlopen(req, timeout=10.0) as resp:
                    return resp.status, {k.lower(): v for k, v in resp.headers.items()}, resp.read()
            except urllib.error.HTTPError as err:
                return err.code, {k.lower(): v for k, v in err.headers.items()}, err.read()

        return await asyncio.to_thread(_do)

    async def _wait_until(self, predicate: Any, timeout: float = 6.0) -> None:
        deadline = time.time() + timeout
        while time.time() < deadline:
            if await predicate():
                return
            await asyncio.sleep(0.05)
        self.fail("Timed out waiting for condition")

    def test_crypto_nist_and_rendezvous(self) -> None:
        key = bytes.fromhex("feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308")
        iv = bytes.fromhex("cafebabefacedbaddecaf888")
        pt = bytes.fromhex(
            "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
            "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255"
        )
        ct_tag = aes256_gcm_seal_pure(key, iv, pt)
        self.assertEqual(ct_tag[-16:].hex(), "b094dac5d93471bdec1a502270e3cc6c")
        self.assertEqual(aes256_gcm_open_pure(key, iv, ct_tag), pt)

        # Tampered tag MUST raise ValueError
        tampered = ct_tag[:-1] + bytes([ct_tag[-1] ^ 0xFF])
        with self.assertRaises(ValueError):
            aes256_gcm_open_pure(key, iv, tampered)

        topic = derive_ntfy_rendezvous_topic(self.token)
        self.assertTrue(topic.startswith("agy-rv-"))
        self.assertEqual(len(topic), len("agy-rv-") + 28)

        envelope = encrypt_rendezvous_beacon_envelope(
            url="https://agy-de.example.com",
            lan="127.0.0.1:17389",
            host="Hetzner Cloud",
            auth_token=self.token,
            ts=1765900000.0,
        )
        decoded = decrypt_rendezvous_beacon_envelope(envelope, self.token)
        self.assertIsNotNone(decoded)
        assert decoded is not None
        self.assertEqual(decoded["url"], "https://agy-de.example.com")
        self.assertEqual(decoded["role"], "cloud")
        self.assertIsNone(decrypt_rendezvous_beacon_envelope(envelope, "wrong-token-" + "0" * 32))

        etag = compute_fnv1a_etag(b'{"ok":true}')
        self.assertEqual(etag, '"1b4b9c59b3854dc5-b"')

        uri = build_pairing_uri("https://agy-de.example.com", self.token, "Hetzner DE")
        self.assertIn("antigravity-remote://pair?", uri)

    async def test_auth_and_proxy_enforcement(self) -> None:
        # HTML shell loads without token so browser dashboard can prompt for token
        code, hdrs, raw = await self._http("/", auth=False)
        self.assertEqual(code, 200)
        self.assertIn("text/html", hdrs["content-type"])
        self.assertIn(b"Antigravity Cloud", raw)

        # Unauthenticated API request rejected with 401
        code, _, _ = await self._http("/api/status", auth=False)
        self.assertEqual(code, 401)

        # Even if `trust_loopback_without_token` is enabled, `X-Forwarded-For` MUST enforce Bearer auth
        self.bridge.cfg.trust_loopback_without_token = True
        try:
            code_direct, _, _ = await self._http("/api/ping", auth=False)
            self.assertEqual(code_direct, 200)

            code_proxied, _, _ = await self._http(
                "/api/ping",
                headers={"X-Forwarded-For": "198.51.100.42"},
                auth=False,
            )
            self.assertEqual(code_proxied, 401)
        finally:
            self.bridge.cfg.trust_loopback_without_token = False

        # Query token & X-Bridge-Token both work, plus /api/health returns cloud runtime metadata
        code_q, _, _ = await self._http(f"/api/ping?token={self.token}", auth=False)
        self.assertEqual(code_q, 200)
        code_x, _, ping_b = await self._http("/api/ping", headers={"X-Bridge-Token": self.token}, auth=False)
        self.assertEqual(code_x, 200)
        self.assertTrue(json.loads(ping_b)["isCloudRuntime"])
        code_h, _, health_b = await self._http("/api/health")
        self.assertEqual(code_h, 200)
        self.assertTrue(json.loads(health_b)["isCloudRuntime"])

    async def test_live_agy_conversation_lifecycle(self) -> None:
        # 1. Create new chat inside Mac-migrated `proj-demo-uuid`
        code, _, body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "/goal Build cloud feature"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code, 200)
        created = json.loads(body)
        self.assertTrue(created["ok"])
        chat_id = created["chatId"]
        self.assertTrue(len(chat_id) >= 16)

        # Wait until background turn finishes (`phase == "completed"`)
        async def _is_completed() -> bool:
            _, _, st_b = await self._http("/api/status")
            st = json.loads(st_b)
            return any(c["id"] == chat_id and c["phase"] == "completed" for c in st["chats"])

        await self._wait_until(_is_completed)

        # 2. Prefetch messages (`?prefetch=1`) must NOT clear `completed` state, and must support ETag + gzip
        code, m_hdrs, m_body = await self._http(
            f"/api/chat/{chat_id}/messages?limit=14&prefetch=1",
            headers={"Accept-Encoding": "gzip"},
        )
        self.assertEqual(code, 200)
        if m_hdrs.get("content-encoding") == "gzip":
            m_body = gzip.decompress(m_body)
        msg_payload = json.loads(m_body)
        self.assertTrue(msg_payload["ok"])
        self.assertEqual(len(msg_payload["messages"]), 2)
        self.assertEqual(msg_payload["messages"][0]["role"], "user")
        self.assertEqual(msg_payload["messages"][0]["text"], "/goal Build cloud feature")
        self.assertEqual(msg_payload["messages"][1]["role"], "assistant")
        # Lesson #15: embedded image from linked `report.md` artifact extracted automatically!
        self.assertTrue(len(msg_payload["messages"][1].get("media") or []) >= 1)

        etag = m_hdrs.get("etag")
        self.assertTrue(etag and etag.startswith('"'))

        # ETag match -> 304 Not Modified
        code_304, _, body_304 = await self._http(
            f"/api/chat/{chat_id}/messages?limit=14&prefetch=1",
            headers={"If-None-Match": etag},
        )
        self.assertEqual(code_304, 304)
        self.assertEqual(body_304, b"")

        # 3. Reading messages without `prefetch=1` transitions chat from `completed` -> `idle` (`recentChats`)
        code_read, _, _ = await self._http(f"/api/chat/{chat_id}/messages?limit=14")
        self.assertEqual(code_read, 200)
        _, _, st_b2 = await self._http("/api/status")
        st2 = json.loads(st_b2)
        self.assertEqual(st2["completedCount"], 0)
        self.assertTrue(any(c["id"] == chat_id and c["phase"] == "idle" for c in st2["recentChats"]))

        # 4. Send follow-up turn reusing warm stdin process
        code_s, _, _ = await self._http(
            f"/api/chat/{chat_id}/send",
            method="POST",
            body=json.dumps({"text": "Second turn on warm stdin", "projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_s, 200)
        await self._wait_until(_is_completed)

        _, _, m_body2 = await self._http(f"/api/chat/{chat_id}/messages?limit=14")
        msgs2 = json.loads(m_body2)["messages"]
        self.assertEqual(len(msgs2), 4)
        self.assertIn("turn 2: Second turn on warm stdin", msgs2[-1]["text"])

    async def test_repeated_send_with_one_key_creates_one_chat(self) -> None:
        body = json.dumps({"projectId": "proj-demo-uuid", "text": "Only once please"}).encode("utf-8")
        original = self.bridge.sessions.create_chat
        calls: List[str] = []

        async def slow_create(**kwargs: Any) -> Dict[str, Any]:
            calls.append(kwargs["text"])
            await asyncio.sleep(0.3)
            return await original(**kwargs)

        self.bridge.sessions.create_chat = slow_create  # type: ignore[method-assign]

        async def post(key: Optional[str], auth: bool = True) -> Tuple[int, Dict[str, Any]]:
            headers = {"Content-Type": "application/json"}
            if key:
                headers["Idempotency-Key"] = key
            code, _, raw = await self._http("/api/chat/new", method="POST", body=body, headers=headers, auth=auth)
            return code, json.loads(raw)

        # The second copy arrives while the first is still running, the third after it.
        first, second = await asyncio.gather(post("key-0001"), post("key-0001"))
        third = await post("key-0001")
        self.assertEqual(first[0], 200)
        self.assertEqual(first[1]["chatId"], second[1]["chatId"])
        self.assertEqual(first[1]["chatId"], third[1]["chatId"])
        self.assertEqual(len(calls), 1)

        # A stored result is never handed to someone without the token.
        self.assertEqual((await post("key-0001", auth=False))[0], 401)

        # Another key, and an older app without one, start their own chats.
        self.assertNotEqual((await post("key-0002"))[1]["chatId"], first[1]["chatId"])
        self.assertNotEqual((await post(None))[1]["chatId"], (await post(None))[1]["chatId"])

    async def test_queue_force_send_and_stop(self) -> None:
        _, _, body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "SIMULATE_SLOW first task"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        chat_id = json.loads(body)["chatId"]

        # Queue a follow-up while running
        _, _, q_body = await self._http(
            f"/api/chat/{chat_id}/send",
            method="POST",
            body=json.dumps({"text": "Queued follow-up", "projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertTrue(json.loads(q_body).get("queued"))

        _, _, m_b = await self._http(f"/api/chat/{chat_id}/messages?prefetch=1")
        self.assertEqual(len(json.loads(m_b)["queuedMessages"]), 1)

        # Cancel queued message
        await self._http(
            f"/api/chat/{chat_id}/cancel-queued",
            method="POST",
            body=json.dumps({"text": "Queued follow-up"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        _, _, m_b2 = await self._http(f"/api/chat/{chat_id}/messages?prefetch=1")
        self.assertEqual(len(json.loads(m_b2)["queuedMessages"]), 0)

        # Stop running chat cleanly
        code_stop, _, _ = await self._http(f"/api/chat/{chat_id}/stop", method="POST", body=b"{}")
        self.assertEqual(code_stop, 200)
        _, _, st_b = await self._http("/api/status")
        st = json.loads(st_b)
        self.assertFalse(any(c["id"] == chat_id and c["phase"] == "running" for c in st["chats"]))

    async def test_question_answer_and_error_retry(self) -> None:
        # 1. Interactive `ask_question` flow
        _, _, body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "SIMULATE_QUESTION deploy"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        q_chat_id = json.loads(body)["chatId"]

        async def _is_waiting_question() -> bool:
            _, _, st_b = await self._http("/api/status")
            st = json.loads(st_b)
            return any(c["id"] == q_chat_id and c["phase"] == "waitingForUser" and c["pendingQuestionText"] for c in st["chats"])

        await self._wait_until(_is_waiting_question)

        _, _, qm_b = await self._http(f"/api/chat/{q_chat_id}/messages?prefetch=1")
        pqs = json.loads(qm_b)["pendingQuestions"]
        self.assertEqual(len(pqs), 1)
        self.assertEqual(pqs[0]["options"][0], "Falkenstein (fsn1)")

        # Answer with option index 0
        code_ans, _, _ = await self._http(
            f"/api/chat/{q_chat_id}/answer",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "action": "submit", "answers": [{"optionIndices": [0], "writeIn": "", "skip": False}]}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_ans, 200)

        async def _q_completed() -> bool:
            _, _, st_b = await self._http("/api/status")
            return any(c["id"] == q_chat_id and c["phase"] == "completed" for c in json.loads(st_b)["chats"])

        await self._wait_until(_q_completed)

        # 2. Terminal `ERROR` -> `Retry` flow (Lesson #21)
        _, _, e_body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "SIMULATE_ERROR network drop"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        e_chat_id = json.loads(e_body)["chatId"]

        async def _has_error_hold() -> bool:
            _, _, st_b = await self._http("/api/status")
            st = json.loads(st_b)
            return any(c["id"] == e_chat_id and c["phase"] == "waitingForUser" and "disconnected" in c["errorText"] for c in st["chats"])

        await self._wait_until(_has_error_hold)

        _, _, em_b = await self._http(f"/api/chat/{e_chat_id}/messages?prefetch=1")
        em = json.loads(em_b)
        self.assertIsNotNone(em.get("agentError"))

        # Retry conversation -> clears error and completes cleanly
        code_retry, _, _ = await self._http(
            f"/api/chat/{e_chat_id}/retry",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_retry, 200)

        async def _e_completed() -> bool:
            _, _, st_b = await self._http("/api/status")
            return any(c["id"] == e_chat_id and c["phase"] == "completed" for c in json.loads(st_b)["chats"])

        await self._wait_until(_e_completed)

    async def _answer(self, chat_id: str, **fields: Any) -> Tuple[int, Dict[str, Any]]:
        code, _, raw = await self._http(
            f"/api/chat/{chat_id}/answer",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", **fields}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        return code, json.loads(raw)

    async def _start_waiting_chat(self, text: str, engine: str = "antigravity") -> Tuple[str, Dict[str, Any]]:
        _, _, body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": text, "engine": engine}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        chat_id = json.loads(body)["chatId"]
        row: Dict[str, Any] = {}

        async def _waiting() -> bool:
            nonlocal row
            _, _, raw = await self._http("/api/status")
            row = next((c for c in json.loads(raw)["chats"] if c["id"] == chat_id), {})
            return row.get("phase") == "waitingForUser" and bool(row.get("questionId"))

        await self._wait_until(_waiting)
        return chat_id, row

    async def test_antigravity_answer_must_match_the_question_shown(self) -> None:
        chat_id, row = await self._start_waiting_chat("SIMULATE_QUESTION deploy")
        qid = row["questionId"]
        self.assertTrue(row["pendingQuestionSingleChoice"])
        _, _, raw = await self._http(f"/api/chat/{chat_id}/messages?prefetch=1")
        self.assertEqual([q["questionId"] for q in json.loads(raw)["pendingQuestions"]], [qid])

        sent: List[str] = []
        real_send = self.bridge.sessions.send_message

        async def _spy(**kw: Any) -> Dict[str, Any]:
            sent.append(kw["text"])
            return await real_send(**kw)

        self.bridge.sessions.send_message = _spy  # type: ignore[method-assign]
        pick = [{"optionIndices": [0], "writeIn": "", "skip": False}]

        # A stale id never reaches the agent, for a submit and for a skip alike
        code, res = await self._answer(chat_id, action="submit", answers=pick, questionId="agy:stale")
        self.assertEqual((code, res["code"]), (409, "question_changed"))
        code, res = await self._answer(chat_id, action="skip", answers=[], questionId="agy:stale")
        self.assertEqual((code, res["code"]), (409, "question_changed"))
        code, _ = await self._answer(chat_id, action="submit", answers=[], questionId=qid)
        self.assertEqual(code, 400)
        self.assertEqual(sent, [])

        code, _ = await self._answer(chat_id, action="submit", answers=pick, questionId=qid)
        self.assertEqual(code, 200)
        code, res = await self._answer(chat_id, action="submit", answers=pick, questionId=qid)
        self.assertEqual((code, res["code"]), (409, "question_not_pending"))
        self.assertEqual(sent, ["Falkenstein (fsn1)"])

    async def test_failed_delivery_keeps_the_question_answerable(self) -> None:
        chat_id, row = await self._start_waiting_chat("SIMULATE_QUESTION deploy")

        async def _broken(**_: Any) -> Dict[str, Any]:
            return {"ok": False, "error": "agent is down"}

        self.bridge.sessions.send_message = _broken  # type: ignore[method-assign]
        pick = [{"optionIndices": [0], "writeIn": "", "skip": False}]
        for _ in range(2):
            code, res = await self._answer(chat_id, action="submit", answers=pick, questionId=row["questionId"])
            self.assertEqual((code, res["error"]), (500, "agent is down"))

    async def test_claude_answer_must_match_the_question_shown(self) -> None:
        chat_id, row = await self._start_waiting_chat("SIMULATE_CC_PERMISSION run suite", engine="claude_code")
        self.assertEqual(row["questionId"], "cc:perm_req_1:tu_1")
        self.assertEqual(row["pendingQuestionOptions"], ["Allow once", "Deny"])
        pending = self.bridge.claude.sessions[chat_id].pending_control

        code, res = await self._answer(chat_id, optionIndex=0, questionId="cc:perm_req_0:tu_0")
        self.assertEqual((code, res["code"]), (409, "question_changed"))
        self.assertIs(self.bridge.claude.sessions[chat_id].pending_control, pending)

        code, _ = await self._answer(chat_id, optionIndex=0, questionId=row["questionId"])
        self.assertEqual(code, 200)
        code, res = await self._answer(chat_id, optionIndex=0, questionId=row["questionId"])
        self.assertEqual((code, res["code"]), (409, "question_not_pending"))

    async def test_triage_sync_artifacts_diff_models_account_analytics_sse(self) -> None:
        # Open SSE stream on `/api/events` (and verify `/api/stream` as well)
        host_port = self.base_url.replace("http://", "")
        h, p_str = host_port.split(":")
        reader, writer = await asyncio.open_connection(h, int(p_str))
        writer.write(
            f"GET /api/events HTTP/1.1\r\nHost: {host_port}\r\nAuthorization: Bearer {self.token}\r\n\r\n".encode("ascii")
        )
        await writer.drain()
        first_chunk = await asyncio.wait_for(reader.read(4096), timeout=4.0)
        self.assertIn(b"text/event-stream", first_chunk)
        self.assertIn(b"event: status", first_chunk)

        try:
            # Create a chat
            _, _, body = await self._http(
                "/api/chat/new",
                method="POST",
                body=json.dumps({"projectId": "proj-demo-uuid", "text": "Generate cloud artifacts"}).encode("utf-8"),
                headers={"Content-Type": "application/json"},
            )
            chat_id = json.loads(body)["chatId"]

            async def _done() -> bool:
                _, _, st_b = await self._http("/api/status")
                return any(c["id"] == chat_id and c["phase"] == "completed" for c in json.loads(st_b)["chats"])

            await self._wait_until(_done)

            # Verify SSE pushed live update frames
            live_sse = await asyncio.wait_for(reader.read(8192), timeout=4.0)
            self.assertIn(chat_id.encode("utf-8"), live_sse)
        finally:
            writer.close()
            await writer.wait_closed()

        # LWW Color tag sync (older ts ignored!)
        await self._http(
            f"/api/chat/{chat_id}/color",
            method="POST",
            body=json.dumps({"color": "blue", "ts": 2000.0}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        _, _, stale_c = await self._http(
            f"/api/chat/{chat_id}/color",
            method="POST",
            body=json.dumps({"color": "red", "ts": 1500.0}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(json.loads(stale_c)["color"], "blue")

        # LWW Done sync
        await self._http(
            f"/api/chat/{chat_id}/done",
            method="POST",
            body=json.dumps({"done": True, "ts": 3000.0}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        _, _, done_b = await self._http("/api/chat-done")
        self.assertTrue(json.loads(done_b)["done"].get(chat_id))

        # Pin, Archive, Unarchive
        await self._http(f"/api/chat/{chat_id}/pin", method="POST", body=json.dumps({"pinned": True}).encode("utf-8"))
        _, _, st_b = await self._http("/api/status")
        st = json.loads(st_b)
        self.assertTrue(any(c["id"] == chat_id for c in st["pinnedChats"]))
        self.assertTrue(any(c["id"] == chat_id and c["colorTag"] == "blue" for c in st["labeledChats"]))
        # User projects ordered before automation projects (Lesson #14)
        self.assertFalse(st["projects"][0]["isAutomation"])
        self.assertTrue(any(p["isAutomation"] and p["name"] == "nightly-digest" for p in st["projects"]))

        await self._http(f"/api/chat/{chat_id}/archive", method="POST", body=b"{}")
        _, _, arch_b = await self._http("/api/archived-chats?offset=0&limit=20")
        self.assertEqual(json.loads(arch_b)["total"], 1)
        await self._http(f"/api/chat/{chat_id}/unarchive", method="POST", body=b"{}")

        # Artifacts & Media security
        _, _, arts_b = await self._http(f"/api/chat/{chat_id}/artifacts")
        arts = json.loads(arts_b)["artifacts"]
        self.assertTrue(any(a["name"] == "report.md" for a in arts))

        _, _, art_c = await self._http(f"/api/chat/{chat_id}/artifact?name=report.md")
        self.assertIn("Cloud Report", json.loads(art_c)["content"])

        # Path traversal attempt MUST return 404
        code_trav, _, _ = await self._http(f"/api/chat/{chat_id}/media?path=" + urllib.parse.quote("/etc/passwd"))
        self.assertEqual(code_trav, 404)

        # Git diff against real modified workspace
        _, _, diff_b = await self._http(f"/api/chat/{chat_id}/diff?projectId=proj-demo-uuid")
        diff_obj = json.loads(diff_b)
        self.assertTrue(diff_obj["ok"])
        self.assertEqual(diff_obj["branch"], "main")
        self.assertIn("v2-cloud", diff_obj["diff"])

        # Models, Model selection (human label -> CLI slug), Commands, Account Ultra quotas, Analytics
        _, _, mod_b = await self._http("/api/models?refresh=1")
        models_obj = json.loads(mod_b)
        self.assertTrue(any(m["id"] == "gemini-4-neon-medium" for m in models_obj["models"]))

        _, _, sel_b = await self._http(
            "/api/model/select",
            method="POST",
            body=json.dumps({"model": "Gemini 4 Neon (Medium)"}).encode("utf-8"),
        )
        self.assertEqual(json.loads(sel_b)["currentModel"], "gemini-4-neon-medium")

        _, _, cmd_b = await self._http("/api/commands?projectId=proj-demo-uuid")
        cmds = json.loads(cmd_b)["commands"]
        self.assertTrue(any(c["name"] == "goal" for c in cmds))
        self.assertTrue(any(c["name"] == "demo-skill" for c in cmds))

        _, _, acct_b = await self._http("/api/account?refresh=1")
        acct = json.loads(acct_b)
        self.assertTrue(acct["ok"])
        self.assertEqual(acct["account"]["email"], "cloud-founder@example.com")
        self.assertTrue(any(q["id"] == "carbon" and q["remainingPercent"] == 82 for q in acct["modelQuotas"]))

        # The analytics rollup is fed by the bridge's background transcript scan.
        # On a loaded machine that scan can still be running here, so poll
        # instead of reading the counters once (seen as totalChats == 0).
        analytics: Dict[str, Any] = {}

        async def _analytics_indexed() -> bool:
            nonlocal analytics
            _, _, raw = await self._http("/api/analytics?days=7&refresh=1")
            analytics = json.loads(raw)
            return bool(analytics.get("ok")) and analytics["allTime"]["totalChats"] >= 1

        await self._wait_until(_analytics_indexed, timeout=15.0)
        an = analytics
        self.assertTrue(an["ok"])
        self.assertGreaterEqual(an["allTime"]["totalChats"], 1)
        self.assertGreaterEqual(an["today"]["totalMessages"], 2)

        code_csv, csv_hdrs, csv_b = await self._http("/api/analytics/export?days=7&format=csv")
        self.assertEqual(code_csv, 200)
        self.assertIn("text/csv", csv_hdrs["content-type"])
        self.assertIn(b"date,weekday,newChats", csv_b)

    async def test_force_send_uploads_pagination_shortcuts_and_ios_sse(self) -> None:
        # 1. Verify primary iOS `/api/stream` SSE endpoint
        host_port = self.base_url.replace("http://", "")
        h, p_str = host_port.split(":")
        reader, writer = await asyncio.open_connection(h, int(p_str))
        writer.write(
            f"GET /api/stream?token={self.token} HTTP/1.1\r\nHost: {host_port}\r\n\r\n".encode("ascii")
        )
        await writer.drain()
        first_chunk = await asyncio.wait_for(reader.read(4096), timeout=4.0)
        self.assertIn(b"retry: 2000", first_chunk)
        self.assertIn(b"event: status", first_chunk)
        writer.close()
        await writer.wait_closed()

        # 2. Start a slow chat, queue a message, then flush immediately via `/send-queued` (`forceSend`)
        _, _, body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "SIMULATE_SLOW background crawl"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        chat_id = json.loads(body)["chatId"]

        await self._http(
            f"/api/chat/{chat_id}/send",
            method="POST",
            body=json.dumps({"text": "Urgent flushed task", "projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        code_sq, _, _ = await self._http(
            f"/api/chat/{chat_id}/send-queued",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "Urgent flushed task"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_sq, 200)

        async def _urgent_finished() -> bool:
            _, _, m_b = await self._http(f"/api/chat/{chat_id}/messages?prefetch=1")
            msgs = json.loads(m_b)["messages"]
            return any("Urgent flushed task" in m["text"] and m["role"] == "assistant" for m in msgs)

        await self._wait_until(_urgent_finished, timeout=8.0)

        # 3. File upload to new chat & existing chat
        code_up, _, up_b = await self._http(
            "/api/chat/new/upload?projectId=proj-demo-uuid&filename=diagram.png&caption=Check+diagram",
            method="POST",
            body=b"\x89PNG\r\n\x1a\nTESTUPLOAD",
            headers={"Content-Type": "application/octet-stream"},
        )
        self.assertEqual(code_up, 200)
        up_cid = json.loads(up_b)["chatId"]
        self.assertTrue(len(up_cid) >= 16)

        # Mark read so chats appear in `/api/recent-chats` pagination & search
        await self._http("/api/chats/read-all", method="POST", body=b"{}")

        # The upload only lands in the recent list once the bridge has indexed the
        # new chat, so read the page until it shows up instead of once. Asserting
        # straight away made this test fail on a loaded machine while the same
        # commit passed on CI.
        recent: Dict[str, Any] = {}

        async def _upload_indexed() -> bool:
            nonlocal recent
            # Re-issue read-all on every pass. The upload route answers with a chat id
            # before the chat is registered, so a single read-all can run first and
            # leave the new chat unread, which keeps it out of the recent list for good.
            await self._http("/api/chats/read-all", method="POST", body=b"{}")
            _, _, raw = await self._http("/api/recent-chats?offset=0&limit=10&q=diagram")
            recent = json.loads(raw)
            return bool(recent.get("ok")) and recent.get("total", 0) >= 1

        await self._wait_until(_upload_indexed, timeout=10.0)
        rec = recent
        self.assertTrue(rec["ok"])
        self.assertGreaterEqual(rec["total"], 1)

        # Shortcuts & Walk-and-Talk text turn
        _, _, sc_b = await self._http("/api/shortcuts/list")
        self.assertTrue(isinstance(json.loads(sc_b), dict))

        code_wt, _, wt_b = await self._http(
            "/api/walk-talk/turn",
            method="POST",
            body=json.dumps({"text": "Quick voice idea"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_wt, 200)
        self.assertTrue(json.loads(wt_b)["ok"])

    async def test_claude_code_dual_engine_lifecycle_and_handoff(self) -> None:
        # 1. Verify status, Claude models catalog, and Claude slash commands
        _, _, st_b = await self._http("/api/status")
        st = json.loads(st_b)
        self.assertTrue(st["claudeCodeAvailable"])
        self.assertEqual(st["defaultEngine"], "antigravity")

        _, _, mod_b = await self._http("/api/models?refresh=1")
        mod = json.loads(mod_b)
        self.assertTrue(mod["claudeAvailable"])
        self.assertTrue(any("Fable" in m["name"] for m in mod["claudeModels"]))

        _, _, cmd_b = await self._http("/api/commands?engine=claude_code&projectId=proj-demo-uuid")
        cmd = json.loads(cmd_b)
        self.assertEqual(cmd["engine"], "claude_code")
        cmd_names = {c["name"] for c in cmd["commands"]}
        self.assertIn("compact", cmd_names)
        self.assertIn("ship", cmd_names)

        # 2. Switch Claude model + permission mode and start a native `cc:<uuid>` Claude Code session
        code_ms, _, ms_b = await self._http(
            "/api/model/select",
            method="POST",
            body=json.dumps({"engine": "claude_code", "model": "Fable (Max)", "permissionMode": "acceptEdits"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_ms, 200)
        self.assertEqual(json.loads(ms_b)["currentModel"], "Fable (Max)")

        code_new, _, new_b = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "engine": "claude_code", "text": "Refactor auth module"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_new, 200)
        new_obj = json.loads(new_b)
        cc_id = new_obj["chatId"]
        self.assertTrue(cc_id.startswith("cc:"))
        self.assertEqual(new_obj["engine"], "claude_code")

        async def _cc_turn_done() -> bool:
            _, _, m_b = await self._http(f"/api/chat/{cc_id}/messages?prefetch=1")
            msgs = json.loads(m_b)["messages"]
            return any(m["role"] == "assistant" and "claude-fable-5-1[1m]" in m["text"] for m in msgs)

        await self._wait_until(_cc_turn_done, timeout=6.0)

        # 3. Interactive `can_use_tool` permission flow over `/api/chat/cc:<id>/answer`
        await self._http(
            f"/api/chat/{cc_id}/send",
            method="POST",
            body=json.dumps({"text": "SIMULATE_CC_PERMISSION run suite", "projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )

        async def _cc_waiting_perm() -> bool:
            _, _, m_b = await self._http(f"/api/chat/{cc_id}/messages?prefetch=1")
            pqs = json.loads(m_b).get("pendingQuestions") or []
            return len(pqs) == 1 and "Allow Claude Code" in pqs[0]["question"]

        await self._wait_until(_cc_waiting_perm, timeout=6.0)

        code_ans, _, _ = await self._http(
            f"/api/chat/{cc_id}/answer",
            method="POST",
            body=json.dumps({"optionIndex": 0, "projectId": "proj-demo-uuid"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_ans, 200)

        async def _cc_perm_resolved() -> bool:
            _, _, m_b = await self._http(f"/api/chat/{cc_id}/messages?prefetch=1")
            msgs = json.loads(m_b)["messages"]
            return any("Permission allow handled" in m["text"] for m in msgs)

        await self._wait_until(_cc_perm_resolved, timeout=6.0)

        # 4. 1-Tap Cross-Engine Fallback Handoff (`Claude Code -> Antigravity` and `Antigravity -> Claude Code`)
        code_h1, _, h1_b = await self._http(
            f"/api/chat/{cc_id}/handoff",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "targetEngine": "antigravity"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_h1, 200)
        h1 = json.loads(h1_b)
        self.assertEqual(h1["engine"], "antigravity")
        agy_handoff_id = h1["chatId"]
        self.assertFalse(agy_handoff_id.startswith("cc:"))

        async def _agy_handoff_done() -> bool:
            _, _, m_b = await self._http(f"/api/chat/{agy_handoff_id}/messages?prefetch=1")
            msgs = json.loads(m_b)["messages"]
            return any(m["role"] == "assistant" for m in msgs)

        await self._wait_until(_agy_handoff_done, timeout=6.0)

        code_h2, _, h2_b = await self._http(
            f"/api/chat/{agy_handoff_id}/handoff",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "targetEngine": "claude_code"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(code_h2, 200)
        h2 = json.loads(h2_b)
        self.assertEqual(h2["engine"], "claude_code")
        self.assertTrue(h2["chatId"].startswith("cc:"))

    async def test_lite_status_widget_payload_and_counts(self) -> None:
        _, _, q_body = await self._http(
            "/api/chat/new",
            method="POST",
            body=json.dumps({"projectId": "proj-demo-uuid", "text": "SIMULATE_QUESTION widget"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        q_id = json.loads(q_body)["chatId"]

        async def _waiting() -> bool:
            _, _, st_b = await self._http("/api/status?lite=1")
            st = json.loads(st_b)
            return st.get("waitingCount") == 1 and any(c["id"] == q_id for c in st.get("chats", []))

        await self._wait_until(_waiting)

        code_l, _, lite_b = await self._http("/api/status?lite=1")
        self.assertEqual(code_l, 200)
        lite = json.loads(lite_b)
        self.assertTrue(lite["lite"])
        self.assertEqual(lite["waitingCount"], 1)
        self.assertEqual(lite["runningCount"], 0)
        self.assertEqual(lite["activeCount"], 1)
        self.assertNotIn("projects", lite)
        self.assertNotIn("chatColors", lite)

    # -------------------------------------------------------------------
    # Force-send interrupts (`[ede_diagnostic]` noise must never reach chat)
    # -------------------------------------------------------------------

    def _stub_claude_session(self, sent: List[Dict[str, Any]]) -> LiveClaudeSession:
        class _StubStdin:
            def write(self, data: bytes) -> None:
                sent.append(json.loads(data.decode("utf-8")))

            async def drain(self) -> None:
                return None

        class _StubProc:
            returncode = None
            stdin = _StubStdin()

        session = LiveClaudeSession(
            chat_id="cc:stub-session",
            raw_session_id="stub-session",
            project_id="proj-demo-uuid",
            project_name="demo-repo",
            workspace_path=self.demo_repo,
            model_slug="default",
            effort="high",
            permission_mode="bypassPermissions",
            title="Stub Claude session",
        )
        session.proc = _StubProc()  # type: ignore[assignment]
        session.turn_active = True
        self.bridge.claude.sessions[session.chat_id] = session
        return session

    def test_internal_cli_diagnostics_are_recognized(self) -> None:
        self.assertTrue(
            is_internal_cli_diagnostic("[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=tool_use")
        )
        self.assertTrue(is_internal_cli_diagnostic("  [session_crash] boom"))
        self.assertFalse(is_internal_cli_diagnostic("Credit balance is too low"))

    def test_hook_feedback_never_poses_as_a_persons_message(self) -> None:
        """A Stop hook pushing the answer back must not render as the person's own last message."""
        mgr = self.bridge.claude
        sid = "11111111-2222-3333-4444-555555555555"
        proj = self.claude_dir / "projects" / "demo"
        proj.mkdir(parents=True, exist_ok=True)
        path = proj / f"{sid}.jsonl"
        records = [
            {
                "type": "user",
                "parentUuid": None,
                "uuid": "u1",
                "timestamp": "2026-12-30T01:00:00.000Z",
                "cwd": str(self.projects_root / "demo"),
                "message": {"role": "user", "content": [{"type": "text", "text": "polish the storefronts"}]},
            },
            {
                "type": "assistant",
                "parentUuid": "u1",
                "uuid": "a1",
                "timestamp": "2026-12-30T01:01:00.000Z",
                "message": {
                    "role": "assistant",
                    "content": [
                        {"type": "text", "text": "First pass is up."},
                        {"type": "tool_use", "id": "t1", "name": "Bash", "input": {}},
                    ],
                },
            },
            {
                "type": "user",
                "parentUuid": "a1",
                "uuid": "u2",
                "isMeta": True,
                "hookText": True,
                "timestamp": "2026-12-30T01:02:00.000Z",
                "message": {"role": "user", "content": "Stop hook feedback:\n[the condition is not met yet]"},
            },
        ]
        path.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")

        stream = mgr.read_transcript_stream(mgr.make_chat_id(sid))
        texts = [m["text"] for m in stream["messages"]]
        self.assertEqual(texts, ["polish the storefronts", "First pass is up."])

        st = path.stat()
        mgr._disk_transcript_cache.pop(str(path), None)
        summary = mgr._parse_transcript_summary(path, st.st_mtime_ns, st.st_size) or {}
        # The hook text must not become the chat's title either
        self.assertEqual(summary.get("title"), "polish the storefronts")
        # ...and the hook sending the answer back means the turn is still running
        self.assertGreater(float(summary.get("turn_open_ts") or 0.0), 0.0)
        self.assertEqual(summary.get("current_action_hint"), "Running a command...")

    def test_working_notes_stay_apart_from_the_reply(self) -> None:
        """Lines written between tool calls must not read as the final answer on the phone."""
        mgr = self.bridge.claude
        sid = "22222222-3333-4444-5555-666666666666"
        proj = self.claude_dir / "projects" / "demo"
        proj.mkdir(parents=True, exist_ok=True)

        def said(text: str, stop: str, minute: int) -> Dict[str, Any]:
            return {
                "type": "assistant",
                "timestamp": f"2026-12-30T01:{minute:02d}:00.000Z",
                "message": {"role": "assistant", "stop_reason": stop, "content": [{"type": "text", "text": text}]},
            }

        prompt = {
            "type": "user",
            "timestamp": "2026-12-30T01:00:00.000Z",
            "cwd": str(self.projects_root / "demo"),
            "message": {"role": "user", "content": "fix the feed"},
        }
        path = proj / f"{sid}.jsonl"

        def bubbles(*records: Dict[str, Any]) -> List[Dict[str, Any]]:
            path.write_text("\n".join(json.dumps(r) for r in (prompt,) + records) + "\n", encoding="utf-8")
            return mgr.read_transcript_stream(mgr.make_chat_id(sid))["messages"][1:]

        notes = (said("Reading the log.", "tool_use", 1), said("Found it.", "tool_use", 2))
        running = bubbles(*notes)
        self.assertEqual(len(running), 1)
        self.assertEqual([n["text"] for n in running[0]["notes"]], ["Reading the log.", "Found it."])
        self.assertEqual(running[0]["answer"], "")

        done = bubbles(*notes, said("Fixed.", "end_turn", 3))
        self.assertEqual(len(done), 1)
        self.assertEqual(done[0]["answer"], "Fixed.")
        self.assertEqual(done[0]["text"], "Reading the log.\n\nFound it.\n\nFixed.")

        resumed = bubbles(*notes, said("Fixed.", "end_turn", 3), said("One more check.", "tool_use", 4))
        self.assertEqual([b["answer"] for b in resumed], ["Fixed.", ""])

        plain = bubbles(said("Hi.", "end_turn", 1))
        self.assertNotIn("notes", plain[0])

    def test_turn_in_flight_is_read_from_the_transcript(self) -> None:
        """A transcript recording work past its last reply is the only running signal a terminal chat has."""
        mgr = self.bridge.claude

        def summarize(name: str, records: List[Dict[str, Any]]) -> Dict[str, Any]:
            path = self.root / f"{name}.jsonl"
            path.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")
            st = path.stat()
            mgr._disk_transcript_cache.pop(str(path), None)
            return mgr._parse_transcript_summary(path, st.st_mtime_ns, st.st_size) or {}

        prompt = {
            "type": "user",
            "parentUuid": None,
            "uuid": "u1",
            "timestamp": "2026-12-30T01:00:00.000Z",
            "cwd": str(self.projects_root / "demo"),
            "message": {"role": "user", "content": [{"type": "text", "text": "rebuild the Collabstr page"}]},
        }
        reply = {
            "type": "assistant",
            "parentUuid": "u1",
            "uuid": "a1",
            "timestamp": "2026-12-30T01:05:00.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "Done, screenshots sent."}]},
        }
        interrupt = {
            "type": "user",
            "parentUuid": "a1",
            "uuid": "u2",
            "timestamp": "2026-12-30T01:06:00.000Z",
            "message": {"role": "user", "content": "[Request interrupted by user for tool use]"},
        }

        # A prompt with no answer yet is a turn in flight
        self.assertGreater(float(summarize("open_chat", [prompt]).get("turn_open_ts") or 0.0), 0.0)
        # The reply closes it
        self.assertEqual(float(summarize("done_chat", [prompt, reply]).get("turn_open_ts") or 0.0), 0.0)
        # Pressing stop is not work in progress either
        self.assertEqual(
            float(summarize("stopped_chat", [prompt, reply, interrupt]).get("turn_open_ts") or 0.0), 0.0
        )

    def test_background_task_report_keeps_the_chat_human(self) -> None:
        mgr = self.bridge.claude

        def summarize(name: str, records: List[Dict[str, Any]]) -> Dict[str, Any]:
            path = self.root / f"{name}.jsonl"
            path.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")
            st = path.stat()
            mgr._disk_transcript_cache.pop(str(path), None)
            summary = mgr._parse_transcript_summary(path, st.st_mtime_ns, st.st_size)
            self.assertIsNotNone(summary)
            return summary or {}

        opening = {
            "type": "user",
            "parentUuid": None,
            "uuid": "u1",
            "timestamp": utc_now_iso(),
            "promptSource": "sdk",
            "entrypoint": "sdk-cli",
            "cwd": str(self.projects_root / "demo"),
            "message": {"role": "user", "content": [{"type": "text", "text": "ship the bridge fix"}]},
        }
        task_report = {
            "type": "user",
            "parentUuid": "u1",
            "uuid": "u2",
            "timestamp": utc_now_iso(),
            "origin": {"kind": "task-notification"},
            "promptSource": "sdk",
            "entrypoint": "sdk-cli",
            "message": {
                "role": "user",
                "content": [{"type": "text", "text": "<task-notification><status>stopped</status></task-notification>"}],
            },
        }

        # A background shell reporting back mid-chat must not retag the person's chat as a machine run
        human = summarize("human_chat", [opening, task_report])
        self.assertFalse(human.get("is_automation"))

        # A session a notification actually opened still counts as one
        machine = summarize("machine_chat", [dict(task_report, parentUuid=None, uuid="u1")])
        self.assertTrue(machine.get("is_automation"))

    async def test_forced_send_interrupt_is_not_reported_as_an_error(self) -> None:
        mgr = self.bridge.claude
        sent: List[Dict[str, Any]] = []
        session = self._stub_claude_session(sent)

        session.forced_prompt = {
            "id": "held-1",
            "text": "check the Antigravity chats too",
            "attachments": [],
            "timestamp": utc_now_iso(),
        }
        await mgr._interrupt_turn(session, keep_queue=True)
        self.assertTrue(session.interrupt_requested)
        self.assertTrue(any(f.get("type") == "control_request" for f in sent))

        # The aborted turn closes with the CLI's internal diagnostic line.
        await mgr._handle_stdout_event(
            session,
            {
                "type": "result",
                "subtype": "error_during_execution",
                "is_error": True,
                "errors": ["[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=tool_use"],
            },
        )

        self.assertIsNone(session.agent_error)
        self.assertIsNone(session.forced_prompt)
        self.assertFalse(session.interrupt_requested)
        self.assertTrue(session.turn_active)
        user_frames = [f for f in sent if f.get("type") == "user"]
        self.assertEqual(len(user_frames), 1)
        self.assertIn("check the Antigravity chats too", json.dumps(user_frames[0]))

    async def test_queued_message_survives_a_diagnostic_only_result(self) -> None:
        mgr = self.bridge.claude
        sent: List[Dict[str, Any]] = []
        session = self._stub_claude_session(sent)
        session.queued_messages.append(
            {"id": "q-1", "text": "and then push it", "attachments": [], "timestamp": utc_now_iso()}
        )

        await mgr._handle_stdout_event(
            session,
            {
                "type": "result",
                "subtype": "error_during_execution",
                "is_error": True,
                "errors": ["[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=tool_use"],
            },
        )

        self.assertIsNone(session.agent_error)
        self.assertEqual(session.queued_messages, [])
        user_frames = [f for f in sent if f.get("type") == "user"]
        self.assertEqual(len(user_frames), 1)
        self.assertIn("and then push it", json.dumps(user_frames[0]))

    async def test_real_claude_error_still_reaches_the_chat(self) -> None:
        mgr = self.bridge.claude
        sent: List[Dict[str, Any]] = []
        session = self._stub_claude_session(sent)

        await mgr._handle_stdout_event(
            session,
            {
                "type": "result",
                "subtype": "error_during_execution",
                "is_error": True,
                "errors": [
                    "[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=tool_use",
                    "Credit balance is too low",
                ],
            },
        )

        self.assertIsNotNone(session.agent_error)
        self.assertEqual(session.agent_error["message"], "Credit balance is too low")
        self.assertFalse(session.turn_active)

    # -----------------------------------------------------------------------
    # Chat Search (`GET /api/search`) fixtures
    # -----------------------------------------------------------------------

    def _seed_agy_chat(
        self,
        conv_id: str,
        title: str,
        preview: str = "",
        messages: Optional[List[Tuple[str, str]]] = None,
        store_dir: Optional[Path] = None,
        age_days: float = 0.0,
    ) -> str:
        """Write one `conversation_summaries.db` row plus its brain transcript."""
        base = store_dir or self.cli_dir
        mod_iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - age_days * 86400.0))
        db_path = base / "conversation_summaries.db"
        conn = sqlite3.connect(str(db_path))
        conn.execute(
            "CREATE TABLE IF NOT EXISTS conversation_summaries ("
            "conversation_id text PRIMARY KEY, title text, preview text, step_count integer, "
            "last_modified_time datetime, workspace_uris text, status text, source text, "
            "project_id text, agent_name text, parent_conversation_id text, nesting_depth integer, "
            "not_fully_idle numeric, killed numeric, last_user_input_time datetime, app_data_dir text)"
        )
        conn.execute(
            "INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                conv_id,
                title,
                preview,
                2,
                mod_iso,
                f"file://{self.demo_repo}",
                "CASCADE_RUN_STATUS_IDLE",
                "cli",
                "proj-demo-uuid",
                "",
                "",
                0,
                0,
                0,
                mod_iso,
                str(base),
            ),
        )
        conn.commit()
        conn.close()

        if messages:
            logs = base / "brain" / conv_id / ".system_generated" / "logs"
            logs.mkdir(parents=True, exist_ok=True)
            with (logs / "transcript.jsonl").open("w", encoding="utf-8") as fh:
                for idx, (role, text) in enumerate(messages):
                    if role == "user":
                        rec = {
                            "step_index": idx,
                            "source": "USER_EXPLICIT",
                            "type": "USER_INPUT",
                            "status": "DONE",
                            "created_at": mod_iso,
                            "content": f"<USER_REQUEST>\n{text}\n</USER_REQUEST>",
                        }
                    else:
                        rec = {
                            "step_index": idx,
                            "source": "MODEL",
                            "type": "PLANNER_RESPONSE",
                            "status": "DONE",
                            "created_at": mod_iso,
                            "content": text,
                        }
                    fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
        return conv_id

    def _seed_claude_chat(self, session_id: str, user_text: str, assistant_text: str) -> str:
        """Write one Claude Code JSONL transcript exactly where the bridge looks for it."""
        slug = str(self.demo_repo).replace("/", "-")
        proj_dir = self.claude_dir / "projects" / slug
        proj_dir.mkdir(parents=True, exist_ok=True)
        now_iso = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
        with (proj_dir / f"{session_id}.jsonl").open("w", encoding="utf-8") as fh:
            fh.write(
                json.dumps(
                    {
                        "type": "user",
                        "cwd": str(self.demo_repo),
                        "timestamp": now_iso,
                        "origin": {"kind": "human"},
                        "message": {"role": "user", "content": user_text},
                    },
                    ensure_ascii=False,
                )
                + "\n"
            )
            fh.write(
                json.dumps(
                    {
                        "type": "assistant",
                        "cwd": str(self.demo_repo),
                        "timestamp": now_iso,
                        "message": {"role": "assistant", "content": [{"type": "text", "text": assistant_text}]},
                    },
                    ensure_ascii=False,
                )
                + "\n"
            )
        return f"cc:{session_id}"

    async def _search(self, qs: str, auth: bool = True) -> Tuple[int, Dict[str, Any]]:
        code, _, raw = await self._http(f"/api/search?{qs}", auth=auth)
        if code != 200:
            return code, {}
        return code, json.loads(raw.decode("utf-8"))

    async def test_search_contract_auth_filters_and_ranking(self) -> None:
        live_title_id = self._seed_agy_chat(
            "11111111-1111-4111-8111-111111111111",
            "Watch widget rollout",
            preview="Shipped the watch widget complication",
            messages=[("user", "Ship the widget"), ("assistant", "Done")],
        )
        live_body_id = self._seed_agy_chat(
            "22222222-2222-4222-8222-222222222222",
            "Quarterly billing audit",
            preview="Reconciled invoices",
            messages=[
                ("user", "Audit the invoices"),
                ("assistant", "I also fixed the watch widget timeline provider while I was in there."),
            ],
            age_days=2.0,
        )
        vault_id = self._seed_agy_chat(
            "33333333-3333-4333-8333-333333333333",
            "Watch widget notes mirrored from the MacBook",
            preview="Older history replica",
            store_dir=self.desktop_dir,
            age_days=30.0,
        )
        cc_id = self._seed_claude_chat(
            "44444444-4444-4444-8444-444444444444",
            "Watch widget deep link handling",
            "**TL;DR:** Watch widget deep links now resolve.",
        )

        # Unauthenticated search is rejected exactly like every other API route
        code_401, _, _ = await self._http("/api/search?q=watch+widget", auth=False)
        self.assertEqual(code_401, 401)

        # Searching must never mutate the bridge state store
        flags_before = self.bridge.store.get_all_flags()

        # An empty query is answered, not errored, so the phone can clear its field
        code_empty, empty_payload = await self._search("q=&limit=40")
        self.assertEqual(code_empty, 200)
        self.assertTrue(empty_payload["ok"])
        self.assertEqual(empty_payload["results"], [])
        self.assertFalse(empty_payload["truncated"])
        self.assertEqual(empty_payload["query"], "")

        # The brain transcript scan is a background write, so poll instead of asserting once
        async def _all_indexed() -> bool:
            _, payload = await self._search("q=watch+widget&limit=40")
            found = {r["chatId"] for r in payload["results"]}
            return {live_title_id, live_body_id, vault_id, cc_id}.issubset(found)

        await self._wait_until(_all_indexed, timeout=10.0)

        _, payload = await self._search("q=watch+widget&limit=40")
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["query"], "watch widget")
        self.assertIsInstance(payload["tookMs"], int)
        self.assertFalse(payload["truncated"])

        by_id = {r["chatId"]: r for r in payload["results"]}
        for result in payload["results"]:
            self.assertEqual(
                set(result.keys()),
                {
                    "chatId",
                    "engine",
                    "title",
                    "projectId",
                    "projectName",
                    "updatedAt",
                    "source",
                    "matchedIn",
                    "snippet",
                    "score",
                    "openable",
                },
            )
            self.assertIn(result["engine"], ("antigravity", "claude_code"))
            self.assertIn(result["matchedIn"], ("title", "summary", "message"))
            self.assertIn(result["source"], ("live", "vault"))
            self.assertLessEqual(len(result["snippet"]), 240)
            self.assertTrue(result["updatedAt"].endswith("Z"))

        # Scores are sorted descending, relevance blended with recency
        scores = [r["score"] for r in payload["results"]]
        self.assertEqual(scores, sorted(scores, reverse=True))
        # A title hit on a fresh chat outranks a body-only hit and stale mirrored history
        self.assertGreater(by_id[live_title_id]["score"], by_id[live_body_id]["score"])
        self.assertGreater(by_id[live_title_id]["score"], by_id[vault_id]["score"])
        self.assertEqual(by_id[live_title_id]["matchedIn"], "title")
        self.assertEqual(by_id[live_title_id]["projectName"], "demo-repo")

        # A chat that only matches inside a message body reports `message`
        self.assertEqual(by_id[live_body_id]["matchedIn"], "message")
        self.assertIn("timeline provider", by_id[live_body_id]["snippet"])

        # The mirrored macOS history replica is vault history and cannot be opened live
        self.assertEqual(by_id[vault_id]["source"], "vault")
        self.assertFalse(by_id[vault_id]["openable"])
        self.assertTrue(by_id[live_title_id]["openable"])
        self.assertEqual(by_id[live_title_id]["source"], "live")

        # `chatId` is exactly what `/api/chat/{id}/messages` accepts, `cc:` prefix included
        self.assertTrue(cc_id.startswith("cc:"))
        code_msg, _, msg_raw = await self._http(f"/api/chat/{cc_id}/messages?prefetch=1")
        self.assertEqual(code_msg, 200)
        self.assertEqual(json.loads(msg_raw)["engine"], "claude_code")
        code_msg2, _, msg_raw2 = await self._http(f"/api/chat/{live_title_id}/messages?prefetch=1")
        self.assertEqual(code_msg2, 200)
        self.assertEqual(json.loads(msg_raw2)["engine"], "antigravity")

        # Engine filter
        _, cc_only = await self._search("q=watch+widget&engine=claude_code")
        self.assertTrue(cc_only["results"])
        self.assertTrue(all(r["engine"] == "claude_code" for r in cc_only["results"]))
        self.assertIn(cc_id, {r["chatId"] for r in cc_only["results"]})

        _, agy_only = await self._search("q=watch+widget&engine=antigravity")
        self.assertTrue(agy_only["results"])
        self.assertTrue(all(r["engine"] == "antigravity" for r in agy_only["results"]))
        self.assertNotIn(cc_id, {r["chatId"] for r in agy_only["results"]})

        # Source filter
        _, vault_only = await self._search("q=watch+widget&source=vault")
        self.assertTrue(all(r["source"] == "vault" and not r["openable"] for r in vault_only["results"]))
        self.assertIn(vault_id, {r["chatId"] for r in vault_only["results"]})

        _, live_only = await self._search("q=watch+widget&source=live")
        self.assertTrue(all(r["source"] == "live" and r["openable"] for r in live_only["results"]))
        self.assertNotIn(vault_id, {r["chatId"] for r in live_only["results"]})

        # `limit` is honoured and reports honest truncation
        _, capped = await self._search("q=watch+widget&limit=1")
        self.assertEqual(len(capped["results"]), 1)
        self.assertTrue(capped["truncated"])

        # Every query so far was read-only: no pin, archive, delete or read flag moved
        self.assertEqual(self.bridge.store.get_all_flags(), flags_before)

        # Archiving a live chat drops it out of `live` and marks it unopenable
        await self._http(f"/api/chat/{live_title_id}/archive", method="POST")

        async def _archived_is_vault() -> bool:
            _, after = await self._search("q=watch+widget&limit=40&source=vault")
            hit = next((r for r in after["results"] if r["chatId"] == live_title_id), None)
            return hit is not None and hit["source"] == "vault" and hit["openable"] is False

        await self._wait_until(_archived_is_vault, timeout=10.0)

    async def test_search_snippets_stay_safe_on_multi_byte_text(self) -> None:
        long_ru = (
            "Мы перенесли виджет на часы и переписали таймлайн-провайдер, "
            "чтобы он не падал на холодном старте. " * 6
        )
        mb_id = self._seed_agy_chat(
            "55555555-5555-4555-8555-555555555555",
            "Отчёт по виджету 🛰 для часов",
            preview="Короткая сводка",
            messages=[("user", "Проверь виджет"), ("assistant", long_ru)],
        )
        self.assertGreater(len(long_ru), 240)

        async def _indexed() -> bool:
            _, payload = await self._search("q=" + urllib.parse.quote("таймлайн-провайдер"))
            return any(r["chatId"] == mb_id for r in payload["results"])

        await self._wait_until(_indexed, timeout=10.0)

        _, payload = await self._search("q=" + urllib.parse.quote("таймлайн-провайдер"))
        hit = next(r for r in payload["results"] if r["chatId"] == mb_id)
        self.assertEqual(hit["matchedIn"], "message")
        snippet = hit["snippet"]
        # Sliced by characters, never by bytes: no replacement glyphs, never over the cap
        self.assertEqual(len(snippet), 240)
        self.assertNotIn("�", snippet)
        self.assertIn("таймлайн-провайдер", snippet)
        self.assertEqual(snippet, snippet.encode("utf-8").decode("utf-8"))
        self.assertNotIn("\n", snippet)

        # A multi-byte title match keeps the emoji intact and stays plain text
        _, title_payload = await self._search("q=" + urllib.parse.quote("Отчёт по виджету"))
        title_hit = next(r for r in title_payload["results"] if r["chatId"] == mb_id)
        self.assertEqual(title_hit["matchedIn"], "title")
        self.assertIn("🛰", title_hit["title"])

    async def test_error_missing_from_transcript_is_read_from_the_conversation_store(self) -> None:
        import agy_linux_bridge as mod

        def varint(value: int) -> bytes:
            return bytes([value]) if value < 128 else bytes([value % 128 | 128]) + varint(value // 128)

        def pb(*fields: Tuple[int, Any]) -> bytes:
            out = b""
            for number, value in fields:
                if isinstance(value, int):
                    out += varint(number * 8) + varint(value)
                else:
                    body = value.encode("utf-8") if isinstance(value, str) else value
                    out += varint(number * 8 + 2) + varint(len(body)) + body
            return out

        details = json.dumps(
            {"reason": "QUOTA_EXHAUSTED", "metadata": {"model": "gemini-helium-medium", "quotaResetTimeStamp": "2026-12-30T13:29:07Z"}}
        )
        error = pb((1, "Individual quota reached. Resets in 1h23m42s."), (7, 429), (10, details))
        payload = pb((1, 17), (5, pb((1, pb((1, 1798632324))))), (24, pb((3, error))))

        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            chat_id = "5e1f0000-0000-4000-8000-000000000001"
            logs = data_dir / "brain" / chat_id / ".system_generated" / "logs"
            logs.mkdir(parents=True)
            prompt = {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "<USER_REQUEST>\nhi\n</USER_REQUEST>"}
            transcript = logs / "transcript.jsonl"
            transcript.write_text(json.dumps(prompt) + "\n", encoding="utf-8")
            store = data_dir / "conversations"
            store.mkdir()
            conn = sqlite3.connect(store / f"{chat_id}.db")
            conn.execute("PRAGMA journal_mode = WAL")
            conn.execute("CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)")
            conn.execute("INSERT INTO steps VALUES (1, 17, ?)", (payload,))
            conn.commit()
            conn.close()

            inspector = self.bridge.inspector
            err = inspector.read_transcript_stream(chat_id, str(data_dir))["agentError"]
            self.assertEqual(err["title"], "Quota used up")
            self.assertIn("gemini-helium-medium", err["message"])
            self.assertIn("Dec 30, 13:29 UTC", err["message"])
            self.assertEqual(err["stepIndex"], 1)
            self.assertEqual([p.name for p in store.iterdir()], [f"{chat_id}.db"])

            # Once the transcript has moved past that step, the stored error is history.
            later = {"step_index": 2, "source": "MODEL", "type": "PLANNER_RESPONSE", "content": "Done"}
            transcript.write_text(json.dumps(prompt) + "\n" + json.dumps(later) + "\n", encoding="utf-8")
            self.assertIsNone(inspector.read_transcript_stream(chat_id, str(data_dir))["agentError"])

        self.assertIsNone(mod.decode_store_error_step(payload[:-9]))
        self.assertIsNone(mod.decode_store_error_step(b""))

    async def test_vault_archived_and_unflushed_single_step_chats_never_render_empty(self) -> None:
        def varint(value: int) -> bytes:
            return bytes([value]) if value < 128 else bytes([value % 128 | 128]) + varint(value // 128)

        def pb(*fields: Tuple[int, Any]) -> bytes:
            out = b""
            for number, value in fields:
                if isinstance(value, int):
                    out += varint(number * 8) + varint(value)
                else:
                    body = value.encode("utf-8") if isinstance(value, str) else value
                    out += varint(number * 8 + 2) + varint(len(body)) + body
            return out

        inspector = self.bridge.inspector
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)

            # 1. Conversation relocated to `vault/brain/<id>` still loads full messages and media.
            vault_cid = "5e1f0000-0000-4000-8000-000000000010"
            v_logs = data_dir / "vault" / "brain" / vault_cid / ".system_generated" / "logs"
            v_logs.mkdir(parents=True)
            v_steps = [
                {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "created_at": "2026-12-10T10:00:00Z", "content": "<USER_REQUEST>\nSummarize release notes\n</USER_REQUEST>"},
                {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "created_at": "2026-12-10T10:00:05Z", "content": "**TL;DR:** Release notes summarized cleanly."},
            ]
            (v_logs / "transcript.jsonl").write_text("\n".join(json.dumps(s) for s in v_steps) + "\n", encoding="utf-8")
            v_stream = inspector.read_transcript_stream(vault_cid, str(data_dir))
            self.assertEqual([m["role"] for m in v_stream["messages"]], ["user", "assistant"])
            self.assertIn("Release notes summarized", v_stream["messages"][1]["text"])
            self.assertIsNone(v_stream["agentError"])

            # 2. 1-step stopped conversation without `transcript.jsonl` hydrates prompt from `conversations/<id>.db` and lights up Retry card.
            stalled_cid = "5e1f0000-0000-4000-8000-000000000011"
            store = data_dir / "conversations"
            store.mkdir()
            old_sec = int(time.time()) - 120
            user_payload = pb((1, 14), (5, pb((1, pb((1, old_sec))))), (19, pb((2, "Check API status"))))
            conn = sqlite3.connect(store / f"{stalled_cid}.db")
            conn.execute("CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)")
            conn.execute("INSERT INTO steps VALUES (0, 14, ?)", (user_payload,))
            conn.commit()
            conn.close()
            s_stream = inspector.read_transcript_stream(stalled_cid, str(data_dir))
            self.assertEqual(len(s_stream["messages"]), 1)
            self.assertEqual(s_stream["messages"][0]["text"], "Check API status")
            self.assertEqual(s_stream["agentError"]["title"], "Turn stopped before answering")

            # 3. Pre-vault pruned conversation falls back to `conversations_fts` body chunks.
            fts_cid = "5e1f0000-0000-4000-8000-000000000012"
            sum_conn = sqlite3.connect(data_dir / "conversation_summaries.db")
            sum_conn.execute(
                "CREATE TABLE conversations_fts (conversation_id text, chunk_index integer, last_step_created_at text, user_body text, agent_body text)"
            )
            sum_conn.execute(
                "INSERT INTO conversations_fts VALUES (?, 0, '2026-12-01T09:00:00Z', 'Explain caching policy', 'Cache uses 5m TTL.')",
                (fts_cid,),
            )
            sum_conn.commit()
            sum_conn.close()
            f_stream = inspector.read_transcript_stream(fts_cid, str(data_dir))
            self.assertEqual([m["role"] for m in f_stream["messages"]], ["user", "assistant"])
            self.assertEqual(f_stream["messages"][1]["text"], "Cache uses 5m TTL.")

    async def test_voice_transcribe_only_uses_cloud_voice_transcriber(self) -> None:
        from unittest import mock
        import agy_linux_bridge as mod

        with mock.patch.object(
            mod.CLOUD_VOICE_TRANSCRIBER,
            "_transcribe_inprocess_sync",
            return_value=("Проверь все ветки и выкатывай прод.", True),
        ):
            code, _, body = await self._http(
                "/api/chat/__dictation__/voice?transcribeOnly=1&lang=ru-RU",
                method="POST",
                body=b"\x00\x00\x00\x18ftypM4A fake-audio-bytes",
                headers={"Content-Type": "audio/mp4"},
            )
        self.assertEqual(code, 200)
        payload = json.loads(body)
        self.assertTrue(payload["ok"])
        self.assertTrue(payload["transcribedOnly"])
        self.assertEqual(payload["text"], "Проверь все ветки и выкатывай прод.")


class IdempotencyLedgerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.now = 0.0
        self.ledger = IdempotencyLedger(lifetime=600.0, capacity=3, clock=lambda: self.now)
        self.runs: List[str] = []

    async def _send(self, key: str, ok: bool = True) -> Any:
        async def operation() -> Any:
            self.runs.append(key)
            return (200 if ok else 500, "", json.dumps({"ok": ok, "run": len(self.runs)}).encode(), "", None, None)

        scope = IdempotencyLedger.scope("POST", "/api/chat/new", key)
        assert scope is not None
        return await self.ledger.run(scope, operation)

    async def test_result_is_kept_for_ten_minutes(self) -> None:
        first = await self._send("key-0001")
        self.now = 599.0
        self.assertEqual(await self._send("key-0001"), first)
        self.now = 601.0
        self.assertNotEqual(await self._send("key-0001"), first)

    async def test_failure_runs_again_and_stages_files_again(self) -> None:
        await self._send("message1.0")
        await self._send("message1.1", ok=False)
        await self._send("message1.0")
        await self._send("message1.1")
        self.assertEqual(self.runs, ["message1.0", "message1.1", "message1.0", "message1.1"])

    async def test_memory_is_bounded(self) -> None:
        for i in range(6):
            self.now += 1
            await self._send(f"key-000{i}")
        self.assertEqual(len(self.ledger._entries), 3)
        await self._send("key-0005")
        self.assertEqual(len(self.runs), 6)

    async def test_waiting_copy_hears_about_an_exception(self) -> None:
        release = asyncio.Event()

        async def broken() -> Any:
            await release.wait()
            raise ValueError("boom")

        scope = ("id", "action")
        tasks = [asyncio.create_task(self.ledger.run(scope, broken)) for _ in range(2)]
        await asyncio.sleep(0)
        release.set()
        results = await asyncio.gather(*tasks, return_exceptions=True)
        self.assertTrue(all(isinstance(r, ValueError) for r in results))
        self.assertEqual(self.ledger._entries, {})

    def test_requests_without_a_usable_key_are_left_alone(self) -> None:
        self.assertIsNone(IdempotencyLedger.scope("POST", "/api/chat/new", ""))
        self.assertIsNone(IdempotencyLedger.scope("GET", "/api/status", "key-0001"))
        self.assertIsNone(IdempotencyLedger.scope("POST", "/api/chat/new", "x" * 129))


if __name__ == "__main__":
    unittest.main()
