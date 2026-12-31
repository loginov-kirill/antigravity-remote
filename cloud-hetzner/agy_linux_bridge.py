#!/usr/bin/env python3
"""
Headless Linux `agy` CLI + Google AI Ultra Bridge Server (`agy_linux_bridge.py`).

Runs 24/7 on a headless Linux server (e.g. Hetzner Cloud Ubuntu 24.04 LTS) on top of
the official Antigravity CLI (`agy login --no-browser` with Google AI Ultra subscription)
and exposes the exact REST + SSE wire protocol expected by:
  - `AntigravityRemote` (native iOS 17+ app, `iOSBridgeClient.swift`)
  - `AntigravityWatch` (native watchOS 10+ app, `BridgeClient.swift`)
  - `AntigravityWidgets` & `AntigravityShare` (`SharedBridgeAPI` & `SharedRendezvousResolver`)
  - Local helper daemons on the same host (`http://127.0.0.1:17389`)
  - Embedded Mobile Web Dashboard (`GET /`)

Zero third-party Python dependencies required (100% Python 3.10+ stdlib `asyncio` + `sqlite3`).
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import datetime as dt
import email.utils
import gzip
import hashlib
import json
import mimetypes
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Awaitable, Callable, Dict, List, Optional, Sequence, Set, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from agy_bridge_crypto import (  # noqa: E402
    build_pairing_uri,
    compute_fnv1a_etag,
    constant_time_equals,
    derive_ntfy_rendezvous_topic,
    encrypt_rendezvous_beacon_envelope,
    generate_secure_token,
)
from agy_bridge_web import MOBILE_WEB_DASHBOARD_HTML  # noqa: E402


VALID_COLOR_TAGS = {"red", "orange", "yellow", "green", "blue", "purple", "pink"}

DEFAULT_BUILTIN_COMMANDS: List[Dict[str, Any]] = [
    {
        "id": "cmd:goal",
        "name": "goal",
        "description": "Run until the specified goal is completely finished.",
        "category": "command",
        "source": "builtin",
        "icon": "timer",
    },
    {
        "id": "cmd:compact",
        "name": "compact",
        "description": "Compact the conversation now (summarize history to free up context).",
        "category": "command",
        "source": "builtin",
        "icon": "arrow.down.right.and.arrow.up.left",
    },
    {
        "id": "cmd:schedule",
        "name": "schedule",
        "description": "Run an instruction on a recurring schedule or as a one-time timer.",
        "category": "command",
        "source": "builtin",
        "icon": "clock",
    },
    {
        "id": "cmd:browser",
        "name": "browser",
        "description": "Invoke a browser agent for web tasks.",
        "category": "command",
        "source": "builtin",
        "icon": "globe",
    },
    {
        "id": "cmd:plan",
        "name": "plan",
        "description": "Plan carefully before executing a task.",
        "category": "command",
        "source": "builtin",
        "icon": "list.bullet.rectangle",
    },
    {
        "id": "cmd:grill-me",
        "name": "grill-me",
        "description": "Interview me to align on a plan.",
        "category": "command",
        "source": "builtin",
        "icon": "bubble.left.and.text.bubble.right",
    },
    {
        "id": "cmd:teamwork-preview",
        "name": "teamwork-preview",
        "description": "Invoke a team of agents to autonomously tackle a project.",
        "category": "command",
        "source": "builtin",
        "icon": "person.3",
    },
    {
        "id": "cmd:learn",
        "name": "learn",
        "description": "Reflect on recent successes or corrections to capture reusable rules.",
        "category": "command",
        "source": "builtin",
        "icon": "lightbulb",
    },
    {
        "id": "cmd:boost",
        "name": "boost",
        "description": "Deep thinking, strategic planning, and rigorous verification.",
        "category": "command",
        "source": "builtin",
        "icon": "bolt.fill",
    },
]

FALLBACK_MODELS: List[Dict[str, Any]] = [
    {"id": "gemini-4-carbon-high", "name": "Gemini 4 Carbon (High)", "effort": "High", "badge": "Ultra"},
    {"id": "gemini-4-carbon-medium", "name": "Gemini 4 Carbon (Medium)", "effort": "Medium", "badge": "Ultra"},
    {"id": "gemini-4-carbon-low", "name": "Gemini 4 Carbon (Low)", "effort": "Low", "badge": "Ultra"},
    {"id": "gemini-4-neon-xhigh", "name": "Gemini 4 Neon (XHigh)", "effort": "XHigh", "badge": "Ultra"},
    {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)", "effort": "High", "badge": "Ultra"},
    {"id": "gemini-4-neon-medium", "name": "Gemini 4 Neon (Medium)", "effort": "Medium", "badge": "Ultra"},
    {"id": "gemini-4-neon-low", "name": "Gemini 4 Neon (Low)", "effort": "Low", "badge": "Ultra"},
    {"id": "gemini-4-hydrogen-xhigh", "name": "Gemini 4 Hydrogen (XHigh)", "effort": "XHigh", "badge": "Ultra"},
    {"id": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)", "effort": "High", "badge": "Ultra"},
    {"id": "gemini-4-hydrogen-medium", "name": "Gemini 4 Hydrogen (Medium)", "effort": "Medium", "badge": "Ultra"},
    {"id": "gemini-4-hydrogen-low", "name": "Gemini 4 Hydrogen (Low)", "effort": "Low", "badge": "Ultra"},
    {"id": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)", "effort": None, "badge": "Swarm"},
    {"id": "gemini-pro-orchestrator", "name": "Orchestrator (Carbon)", "effort": None, "badge": "Swarm"},
    {"id": "claude-opus-5-5-high", "name": "Claude Opus 5.5 (High)", "effort": "High", "badge": "3P"},
    {"id": "claude-opus-5-5-medium", "name": "Claude Opus 5.5 (Medium)", "effort": "Medium", "badge": "3P"},
    {"id": "claude-sonnet-5-5-high", "name": "Claude Sonnet 5.5 (High)", "effort": "High", "badge": "3P"},
    {"id": "claude-sonnet-5-5-medium", "name": "Claude Sonnet 5.5 (Medium)", "effort": "Medium", "badge": "3P"},
]

ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
METADATA_BLOCK_RE = re.compile(
    r"<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|SYSTEM_MESSAGE)>.*?</(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|SYSTEM_MESSAGE)>",
    re.DOTALL,
)


# Text the harness writes into a `user` record on the model's behalf. None of it is the person
# talking, so none of it belongs in the phone's chat bubbles.
SYNTHETIC_USER_PREFIXES = (
    "<command-name>",
    "<command-message>",
    "<command-args>",
    "<local-command-",
    "<system-reminder>",
    "<task-notification>",
    "<bash-input>",
    "<bash-stdout>",
    "<bash-stderr>",
    "[Image: original ",
    "[Request interrupted by user",
    "Caveat: The messages below were generated by the user while running local commands",
    "Stop hook feedback:",
    "A session-scoped Stop hook is now active with condition:",
    "This session is being continued from a previous conversation",
)

# Flags Claude Code puts on a `user` record it wrote itself: hook output relayed back into the turn,
# a compaction continuation, a skill preamble, the `[Image: ...]` note that rides along a photo.
HARNESS_USER_RECORD_FLAGS = ("isMeta", "hookText", "isCompactSummary", "isVisibleInTranscriptOnly")

# How long a transcript-inferred open turn stays `running` without a new record. Long enough for a
# slow build or a long web fetch, short enough that a killed turn stops posing as live.
CLAUDE_TRANSCRIPT_TURN_STALE_SEC = 600.0


def is_harness_authored_user_record(obj: Dict[str, Any]) -> bool:
    """`True` when the harness wrote this `user` record, not the person.

    Rendering those as a user bubble made the phone show a wall of machine text as the last
    message, with no sign the agent was still answering underneath it.
    """
    return any(bool(obj.get(flag)) for flag in HARNESS_USER_RECORD_FLAGS)


def action_hint_for_claude_tool(name: str) -> str:
    """One line describing the newest tool call, so a running chat says what it is busy with."""
    raw = (name or "").strip()
    if not raw:
        return ""
    if raw.startswith("mcp__"):
        parts = raw.split("__")
        return f"Calling {parts[1]}/{parts[2]}..." if len(parts) >= 3 else "Calling an MCP tool..."
    groups = {
        ("Bash", "BashOutput", "KillShell"): "Running a command...",
        ("Edit", "Write", "NotebookEdit"): "Editing files...",
        ("Read", "Grep", "Glob", "ListMcpResourcesTool", "ReadMcpResourceTool"): "Reading the code...",
        ("WebFetch", "WebSearch"): "Reading the web...",
        ("Agent", "Task", "Workflow"): "Delegating to a subagent...",
        ("TodoWrite", "ExitPlanMode", "EnterPlanMode"): "Planning the work...",
        ("AskUserQuestion",): "Waiting for your reply",
    }
    for names, label in groups.items():
        if raw in names:
            return label
    return f"Running {raw}..."


# `[ede_diagnostic]` / `[session_crash]` entries are Claude Code CLI-internal telemetry. The official
# stream adapter strips them from `errors[]`, so they must never surface as a chat error card.
INTERNAL_CLI_DIAGNOSTIC_PREFIXES = ("[ede_diagnostic]", "[session_crash]")


def is_internal_cli_diagnostic(line: str) -> bool:
    return str(line or "").strip().startswith(INTERNAL_CLI_DIAGNOSTIC_PREFIXES)


def utc_now_iso(ts: Optional[float] = None) -> str:
    dt_obj = dt.datetime.fromtimestamp(ts if ts is not None else time.time(), tz=dt.timezone.utc)
    return dt_obj.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def parse_iso_timestamp(raw: str) -> float:
    s = (raw or "").strip()
    if not s:
        return 0.0
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    # Handle SQLite `YYYY-MM-DD HH:MM:SS.ffffff+00:00` or `YYYY-MM-DD HH:MM:SS`
    try:
        parsed = dt.datetime.fromisoformat(s)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.timestamp()
    except ValueError:
        pass
    # Trim >6 fractional digits (Go nanosecond timestamps like `.123456789+00:00`)
    m = re.match(r"^(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2})\.(\d+)(.*)$", s)
    if m:
        head, frac, tz_tail = m.group(1), m.group(2)[:6], m.group(3)
        try:
            parsed = dt.datetime.fromisoformat(f"{head}.{frac}{tz_tail}")
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=dt.timezone.utc)
            return parsed.timestamp()
        except ValueError:
            pass
    return 0.0


# `steps.step_type` values in `conversations/<id>.db`.
STORE_USER_STEP_TYPE = 14
STORE_ERROR_STEP_TYPE = 17


def _protobuf_fields(data: bytes) -> List[Tuple[int, Any]]:
    """Top-level `(field number, int | bytes)` pairs of one protobuf message. Raises ValueError on malformed bytes."""
    out: List[Tuple[int, Any]] = []
    pos = 0

    def varint() -> int:
        nonlocal pos
        value = shift = 0
        while pos < len(data) and shift < 64:
            byte = data[pos]
            pos += 1
            value |= (byte & 0x7F) << shift
            if byte < 0x80:
                return value
            shift += 7
        raise ValueError("bad varint")

    while pos < len(data):
        tag = varint()
        number, wire = tag >> 3, tag & 7
        if number == 0:
            raise ValueError("bad field number")
        if wire == 0:
            out.append((number, varint()))
            continue
        if wire not in (1, 2, 5):
            raise ValueError("bad wire type")
        length = varint() if wire == 2 else (8 if wire == 1 else 4)
        if pos + length > len(data):
            raise ValueError("truncated field")
        if wire == 2:
            out.append((number, data[pos : pos + length]))
        pos += length
    return out


def decode_store_error_step(payload: bytes) -> Optional[Dict[str, Any]]:
    """Decode an error row's `step_payload` into the `agentError` shape the clients render.

    Field 24.3 is the error (1 = readable text, 2 = raw text, 10 = `google.rpc` details as JSON)
    and 5.1 is the creation time.
    """

    def child(data: bytes, number: int) -> bytes:
        return next((v for n, v in _protobuf_fields(data) if n == number and isinstance(v, bytes)), b"")

    try:
        fields = _protobuf_fields(child(child(payload, 24), 3))
        stamp = _protobuf_fields(child(child(payload, 5), 1))
    except ValueError:
        return None
    texts = {n: v.decode("utf-8", errors="replace").strip() for n, v in reversed(fields) if n in (1, 2) and isinstance(v, bytes)}
    raw = texts.get(1) or texts.get(2) or ""
    if not raw:
        return None
    seconds = next((v for n, v in stamp if n == 1 and isinstance(v, int)), 0)
    title, message = "Agent terminated due to error", raw
    for number, value in fields:
        if number != 10 or not isinstance(value, bytes):
            continue
        try:
            info = json.loads(value)
        except ValueError:
            continue
        if not isinstance(info, dict) or info.get("reason") != "QUOTA_EXHAUSTED":
            continue
        meta = info.get("metadata") if isinstance(info.get("metadata"), dict) else {}
        model = str(meta.get("model") or "")
        limit = f"The Antigravity limit for {model} is used up" if model else "The Antigravity limit is used up"
        reset_ts = parse_iso_timestamp(str(meta.get("quotaResetTimeStamp") or ""))
        title = "Quota used up"
        if reset_ts > 0:
            # This host does not know the reader's time zone, so name the one it prints.
            reset_at = dt.datetime.fromtimestamp(reset_ts, dt.timezone.utc).strftime("%b %d, %H:%M UTC")
            message = f"{limit}, so the agent never answered. It resets at {reset_at}. Tap Retry after that, or continue in the other engine now."
        else:
            message = f"{limit}. {raw}"
        break
    return {"title": title, "message": message, "timestamp": utc_now_iso(float(seconds)) if seconds else utc_now_iso()}


def decode_store_user_step(payload: bytes) -> Optional[Dict[str, str]]:
    """Decode a `USER_INPUT` row (`step_type = 14`) from `conversations/<id>.db` when `transcript.jsonl` is absent."""

    def child(data: bytes, number: int) -> bytes:
        return next((v for n, v in _protobuf_fields(data) if n == number and isinstance(v, bytes)), b"")

    try:
        user_fields = _protobuf_fields(child(payload, 19))
        stamp = _protobuf_fields(child(child(payload, 5), 1))
    except ValueError:
        return None
    raw = next(
        (v.decode("utf-8", errors="replace").strip() for n, v in user_fields if n == 2 and isinstance(v, bytes) and v),
        "",
    )
    if not raw:
        for n, v in user_fields:
            if n == 3 and isinstance(v, bytes) and v:
                try:
                    item_fields = _protobuf_fields(v)
                    raw = next(
                        (
                            iv.decode("utf-8", errors="replace").strip()
                            for inum, iv in item_fields
                            if inum == 1 and isinstance(iv, bytes) and iv
                        ),
                        "",
                    )
                except ValueError:
                    raw = ""
                if raw:
                    break
    cleaned = clean_user_prompt_text(raw)
    if not cleaned:
        return None
    seconds = next((v for n, v in stamp if n == 1 and isinstance(v, int)), 0)
    return {
        "text": cleaned,
        "timestamp": utc_now_iso(float(seconds)) if (0 < seconds < 253_402_300_800) else "",
    }


def unanswered_idle_turn_error(
    is_running_now: bool,
    has_pending_questions: bool,
    has_queued_messages: bool,
    has_existing_error: bool,
    last_message_role: Optional[str],
    last_message_timestamp: str,
    fallback_mtime_ts: float = 0.0,
    now_ts: Optional[float] = None,
    min_idle_sec: float = 15.0,
) -> Optional[Dict[str, Any]]:
    """Return an actionable Retry / Handoff error dict when an idle thread ends on an unanswered user prompt."""
    if (
        is_running_now
        or has_pending_questions
        or has_queued_messages
        or has_existing_error
        or last_message_role != "user"
    ):
        return None
    current_ts = time.time() if now_ts is None else now_ts
    ref_ts = parse_iso_timestamp(last_message_timestamp) if last_message_timestamp else 0.0
    if ref_ts <= 0.0 and fallback_mtime_ts > 0.0:
        ref_ts = fallback_mtime_ts
    if ref_ts > 0.0 and (current_ts - ref_ts) < min_idle_sec:
        return None
    eff_ts = (
        last_message_timestamp.strip()
        if (last_message_timestamp and last_message_timestamp.strip())
        else (utc_now_iso(fallback_mtime_ts) if fallback_mtime_ts > 0 else utc_now_iso(current_ts))
    )
    return {
        "title": "Turn stopped before answering",
        "message": "The agent went idle before generating a reply. Tap Retry to run this message again, or continue in the other engine.",
        "timestamp": eff_ts,
    }


# An accepted answer blocks a repeat for this long while the transcript still lists the question.
ANSWERED_QUESTION_HOLD_SEC = 20.0

# Same machine-readable codes as `AGYDerive.QuestionRefusal` in the HUD. The phone maps them to text.
QUESTION_REFUSALS: Dict[str, str] = {
    "question_not_pending": "This question was already answered",
    "question_changed": "The agent is asking a different question now, nothing was sent",
}


def claude_question_id(request_id: str, tool_use_id: str) -> str:
    return f"cc:{request_id}:{tool_use_id}"


def antigravity_question_id(chat_id: str, step_index: Any, questions: List[Dict[str, Any]]) -> str:
    """`ask_question` has no id of its own, so the chat, the step and the visible text name one prompt."""
    raw = json.dumps(
        [chat_id, step_index, [[q.get("question"), q.get("isMultiSelect"), q.get("options")] for q in questions]],
        ensure_ascii=False,
    )
    return "agy:" + hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


def attach_question_id(question_id: str, questions: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    return [{**q, "questionId": question_id} for q in questions]


def pending_question_fields(questions: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Additive status fields that let the phone and the widget answer exactly the prompt on screen."""
    first = questions[0] if questions else {}
    return {
        "questionId": str(first.get("questionId") or ""),
        "pendingQuestionSingleChoice": len(questions) == 1 and not first.get("isMultiSelect"),
    }


def question_refusal(requested_id: str, pending_id: str, just_answered: bool = False) -> Optional[Dict[str, Any]]:
    """None lets the answer through. A request without an id comes from an older app build."""
    if not requested_id:
        return None
    if pending_id and requested_id != pending_id:
        code = "question_changed"
    elif not pending_id or just_answered:
        code = "question_not_pending"
    else:
        return None
    return {"ok": False, "error": QUESTION_REFUSALS[code], "code": code}


def clean_user_prompt_text(raw: str) -> str:
    text = raw or ""
    m = USER_REQUEST_RE.search(text)
    if m:
        return m.group(1).strip()
    stripped = METADATA_BLOCK_RE.sub("", text).strip()
    return stripped or text.strip()


def summarize_title_from_prompt(prompt: str) -> str:
    cleaned = clean_user_prompt_text(prompt)
    cleaned = re.sub(r"^/[a-zA-Z0-9_-]+\s+", "", cleaned).strip()
    first_line = cleaned.splitlines()[0].strip() if cleaned else "New Conversation"
    if len(first_line) > 76:
        return first_line[:73].rstrip() + "..."
    return first_line or "New Conversation"


def tool_action_presentation(tool_name: str, params: Optional[Dict[str, Any]] = None) -> Tuple[str, str]:
    params = params or {}
    t = (tool_name or "").strip().lower()
    if t in ("run_command", "notebook_execution", "send_command_input"):
        summary = str(params.get("toolSummary") or params.get("CommandLine") or "Running command").strip()
        if len(summary) > 64:
            summary = summary[:61] + "..."
        return (summary, "terminal")
    if t in ("write_file", "write_to_file", "edit_file", "replace_file_content", "multi_replace_file_content", "sed_file"):
        path = Path(str(params.get("Path") or params.get("TargetFile") or "")).name
        return (f"Editing {path}" if path else "Editing files...", "pencil")
    if t in ("read_file", "view_file", "list_dir", "find_by_name", "grep_search"):
        path = Path(str(params.get("Path") or params.get("Query") or "")).name
        return (f"Reading {path}" if path else "Inspecting workspace...", "doc.text.magnifyingglass")
    if t in ("search_web", "read_url_content", "open_browser_url", "browser_subagent"):
        return ("Browsing & researching...", "globe")
    if t in ("invoke_subagent", "define_subagent", "manage_subagents"):
        role = str(params.get("Role") or "subagent").strip()
        return (f"Delegating to {role}...", "person.2.fill")
    if t in ("ask_question", "ask_permission", "ask_custom_permission"):
        return ("Waiting for your reply", "questionmark.circle.fill")
    if t == "call_mcp_tool":
        srv = params.get("ServerName") or "mcp"
        tn = params.get("ToolName") or "tool"
        return (f"Calling {srv}/{tn}...", "puzzlepiece.extension")
    if t == "schedule":
        return ("Waiting on scheduled timer...", "clock")
    return (f"Running {tool_name}..." if tool_name else "Working...", "gearshape.2")


def extract_markdown_images(text: str) -> List[Tuple[str, str]]:
    """Balanced-bracket scanner for `![alt](target)` matching Lesson #15."""
    out: List[Tuple[str, str]] = []
    s = text or ""
    n = len(s)
    i = 0
    while i < n - 4:
        if s[i] == "!" and s[i + 1] == "[":
            depth = 1
            j = i + 2
            while j < n and depth > 0:
                if s[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if s[j] == "[":
                    depth += 1
                elif s[j] == "]":
                    depth -= 1
                j += 1
            if depth == 0 and j < n and s[j] == "(":
                alt = s[i + 2 : j - 1]
                p_depth = 1
                k = j + 1
                while k < n and p_depth > 0:
                    if s[k] == "\\" and k + 1 < n:
                        k += 2
                        continue
                    if s[k] == "(":
                        p_depth += 1
                    elif s[k] == ")":
                        p_depth -= 1
                    k += 1
                if p_depth == 0:
                    target = s[j + 1 : k - 1].strip()
                    if target:
                        out.append((alt.strip() or Path(target).name, target))
                    i = k
                    continue
        i += 1
    return out


def extract_markdown_links(text: str) -> List[Tuple[str, str]]:
    """Extract `[label](target)` links (excluding `![alt](src)` images)."""
    out: List[Tuple[str, str]] = []
    s = text or ""
    n = len(s)
    i = 0
    while i < n - 3:
        if s[i] == "[" and (i == 0 or s[i - 1] != "!"):
            depth = 1
            j = i + 1
            while j < n and depth > 0:
                if s[j] == "[":
                    depth += 1
                elif s[j] == "]":
                    depth -= 1
                j += 1
            if depth == 0 and j < n and s[j] == "(":
                label = s[i + 1 : j - 1]
                p_depth = 1
                k = j + 1
                while k < n and p_depth > 0:
                    if s[k] == "(":
                        p_depth += 1
                    elif s[k] == ")":
                        p_depth -= 1
                    k += 1
                if p_depth == 0:
                    target = s[j + 1 : k - 1].strip()
                    if target:
                        out.append((label, target))
                    i = k
                    continue
        i += 1
    return out


# ---------------------------------------------------------------------------
# Chat Search (`GET /api/search`)
# ---------------------------------------------------------------------------

# Hard budgets so a search can never stall the status polling path or read a whole
# brain directory into RAM. The phone only ever renders a page of results anyway.
SEARCH_MAX_RESULTS = 100
SEARCH_MAX_QUERY_CHARS = 200
SEARCH_MAX_TERMS = 8
SEARCH_SNIPPET_CHARS = 240
SEARCH_MAX_SCANNED_CHATS = 80
SEARCH_MAX_SCANNED_BYTES = 8 * 1024 * 1024
SEARCH_MAX_FILE_BYTES = 512 * 1024
SEARCH_CACHE_TTL_SEC = 15.0
SEARCH_CACHE_MAX_ENTRIES = 64
SEARCH_TITLE_WEIGHT = 10.0
SEARCH_SUMMARY_WEIGHT = 6.0
SEARCH_MESSAGE_WEIGHT = 3.0
SEARCH_PHRASE_BONUS = 1.75
SEARCH_RECENCY_WEIGHT = 6.0
SEARCH_RECENCY_HALF_LIFE_DAYS = 7.0


def flatten_search_text(raw: str) -> str:
    """Collapse any transcript chunk into single-line plain text.

    Works on `str`, never on raw bytes, so multi-byte text (Cyrillic, CJK, emoji)
    is sliced on character boundaries and can never be cut in half.
    """
    text = ANSI_ESCAPE_RE.sub(" ", raw or "")
    text = "".join(ch if (ch in "\t\n\r" or ch >= " ") else " " for ch in text)
    return re.sub(r"\s+", " ", text).strip()


def build_search_snippet(raw: str, needle: str, max_len: int = SEARCH_SNIPPET_CHARS) -> str:
    """Return at most `max_len` characters of plain text centred on the match."""
    flat = flatten_search_text(raw)
    if len(flat) <= max_len:
        return flat
    idx = flat.lower().find((needle or "").lower()) if needle else -1
    start = max(0, idx - 80) if idx > 0 else 0
    if start + max_len > len(flat):
        start = len(flat) - max_len
    snippet = flat[start : start + max_len]
    if start > 0:
        snippet = "..." + snippet[3:]
    if start + max_len < len(flat):
        snippet = snippet[: max_len - 3] + "..."
    return snippet


def parse_search_terms(raw_query: str) -> Tuple[str, List[str]]:
    """Return `(normalized_phrase, unique_lowercase_terms)` for one query string."""
    phrase = flatten_search_text(raw_query)[:SEARCH_MAX_QUERY_CHARS].lower()
    terms: List[str] = []
    seen: Set[str] = set()
    for term in re.split(r"[\s,]+", phrase):
        if term and term not in seen:
            seen.add(term)
            terms.append(term)
    return phrase, terms[:SEARCH_MAX_TERMS]


def score_search_field(text: str, phrase: str, terms: List[str], weight: float) -> Tuple[float, str]:
    """Score one searchable field and report which term produced the best hit."""
    low = (text or "").lower()
    if not low or not terms:
        return 0.0, ""
    if len(terms) > 1 and phrase and phrase in low:
        return weight * SEARCH_PHRASE_BONUS, phrase
    hits = [t for t in terms if t in low]
    if not hits:
        return 0.0, ""
    return weight * (len(hits) / len(terms)), hits[0]


# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

@dataclass
class BridgeConfig:
    bind_host: str = "127.0.0.1"
    port: int = 17389
    host_name: str = field(default_factory=lambda: os.environ.get("BRIDGE_HOST_NAME") or socket.gethostname() or "Hetzner Cloud")
    auth_token: str = ""
    trust_loopback_without_token: bool = True
    public_url: str = ""
    rendezvous_gist_id: str = ""
    publish_rendezvous: bool = False
    agy_bin: str = ""
    claude_bin: str = ""
    claude_dir: Path = field(default_factory=lambda: Path.home() / ".claude")
    agy_cli_dir: Path = field(default_factory=lambda: Path.home() / ".gemini" / "antigravity-cli")
    agy_desktop_dir: Path = field(default_factory=lambda: Path.home() / ".gemini" / "antigravity")
    gemini_config_dir: Path = field(default_factory=lambda: Path.home() / ".gemini" / "config")
    projects_root: Path = field(default_factory=lambda: Path.home() / "Projects")
    data_dir: Path = field(default_factory=lambda: Path.home() / ".local" / "share" / "antigravity-cloud-bridge")
    default_model: str = "gemini-4-carbon-high"
    skip_permissions: bool = True
    idle_process_ttl_sec: float = 1200.0
    init_timeout_sec: float = 20.0

    @classmethod
    def from_env_and_args(cls, args: Optional[argparse.Namespace] = None) -> "BridgeConfig":
        data_dir = Path(
            (getattr(args, "data_dir", None) if args else None)
            or os.environ.get("BRIDGE_DATA_DIR")
            or str(Path.home() / ".local" / "share" / "antigravity-cloud-bridge")
        ).expanduser()
        data_dir.mkdir(parents=True, exist_ok=True)

        identity_path = data_dir / "bridge_identity.json"
        saved_identity: Dict[str, str] = {}
        if identity_path.is_file():
            try:
                saved_identity = json.loads(identity_path.read_text(encoding="utf-8"))
            except Exception:
                saved_identity = {}

        token = (
            (getattr(args, "auth_token", None) if args else None)
            or os.environ.get("BRIDGE_AUTH_TOKEN", "").strip()
            or saved_identity.get("authToken", "").strip()
        )
        if not token:
            token = generate_secure_token(24)

        gist_id = (
            os.environ.get("RENDEZVOUS_GIST_ID", "").strip()
            or saved_identity.get("gistId", "").strip()
        )

        # Persist 0600 identity backup so tokens survive restarts identically to RemoteTunnelManager
        try:
            identity_path.write_text(
                json.dumps({"authToken": token, "gistId": gist_id}, indent=2),
                encoding="utf-8",
            )
            os.chmod(identity_path, 0o600)
        except OSError:
            pass

        agy_candidates = [
            (getattr(args, "agy_bin", None) if args else None) or "",
            os.environ.get("AGY_BIN", ""),
            str(Path.home() / ".local" / "bin" / "agy"),
            shutil.which("agy") or "",
            "/usr/local/bin/agy",
        ]
        resolved_agy = next((c for c in agy_candidates if c and Path(c).is_file()), "agy")

        claude_candidates = [
            (getattr(args, "claude_bin", None) if args else None) or "",
            os.environ.get("CLAUDE_BIN", ""),
            os.environ.get("CLAUDE_PATH", ""),
            str(Path.home() / ".local" / "bin" / "claude"),
            shutil.which("claude") or "",
            "/usr/local/bin/claude",
            str(Path.home() / ".npm-global" / "bin" / "claude"),
            "/usr/bin/claude",
        ]
        resolved_claude = next((c for c in claude_candidates if c and Path(c).is_file()), "")

        public_url = (
            (getattr(args, "public_url", None) if args else None)
            or os.environ.get("PUBLIC_BRIDGE_URL", "").strip()
        ).rstrip("/")

        publish_rv_raw = os.environ.get("PUBLISH_RENDEZVOUS_BEACON", "auto").strip().lower()
        publish_rv = (publish_rv_raw in ("1", "true", "yes")) or (publish_rv_raw == "auto" and bool(public_url))

        return cls(
            bind_host=(getattr(args, "bind", None) if args else None) or os.environ.get("BRIDGE_BIND", "127.0.0.1"),
            port=int((getattr(args, "port", None) if args else None) or os.environ.get("BRIDGE_PORT", "17389")),
            host_name=(
                (getattr(args, "host_name", None) if args else None)
                or os.environ.get("BRIDGE_HOST_NAME", "").strip()
                or socket.gethostname()
                or "Hetzner Cloud"
            ),
            auth_token=token,
            trust_loopback_without_token=os.environ.get("TRUST_LOOPBACK_WITHOUT_TOKEN", "1").strip() not in ("0", "false", "no"),
            public_url=public_url,
            rendezvous_gist_id=gist_id,
            publish_rendezvous=publish_rv,
            agy_bin=resolved_agy,
            claude_bin=resolved_claude,
            claude_dir=Path(os.environ.get("CLAUDE_CONFIG_DIR", str(Path.home() / ".claude"))).expanduser(),
            agy_cli_dir=Path(os.environ.get("AGY_CLI_DIR", str(Path.home() / ".gemini" / "antigravity-cli"))).expanduser(),
            agy_desktop_dir=Path(os.environ.get("AGY_DESKTOP_DIR", str(Path.home() / ".gemini" / "antigravity"))).expanduser(),
            gemini_config_dir=Path(os.environ.get("GEMINI_CONFIG_DIR", str(Path.home() / ".gemini" / "config"))).expanduser(),
            projects_root=Path(os.environ.get("PROJECTS_ROOT", str(Path.home() / "Projects"))).expanduser(),
            data_dir=data_dir,
            default_model=os.environ.get("AGY_DEFAULT_MODEL", "gemini-4-carbon-high").strip() or "gemini-4-carbon-high",
            skip_permissions=os.environ.get("AGY_SKIP_PERMISSIONS", "1").strip() not in ("0", "false", "no"),
            idle_process_ttl_sec=float(os.environ.get("AGY_IDLE_PROCESS_TTL_SEC", "1200")),
            init_timeout_sec=float(os.environ.get("AGY_INIT_TIMEOUT_SEC", "20")),
        )


# ---------------------------------------------------------------------------
# Persistent Bridge State Store (WAL SQLite)
# ---------------------------------------------------------------------------

class BridgeStateStore:
    """Durable WAL SQLite store for LWW colors, Done flags, pins, archives, read states, and local chat index."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False, timeout=5.0)
        self._conn.row_factory = sqlite3.Row
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass
        self._init_schema()

    def _init_schema(self) -> None:
        with self._conn:
            self._conn.execute("PRAGMA journal_mode=WAL;")
            self._conn.execute("PRAGMA synchronous=NORMAL;")
            self._conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS kv_settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS chat_colors (
                    chat_id TEXT PRIMARY KEY,
                    color TEXT NOT NULL,
                    updated_at_ms REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS chat_done (
                    chat_id TEXT PRIMARY KEY,
                    done INTEGER NOT NULL,
                    updated_at_ms REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS chat_flags (
                    chat_id TEXT PRIMARY KEY,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    archived INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0,
                    seen_completed_ts REAL NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS local_conversations (
                    chat_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    project_name TEXT NOT NULL,
                    workspace_path TEXT NOT NULL,
                    model_slug TEXT NOT NULL,
                    step_count INTEGER NOT NULL DEFAULT 1,
                    started_at_ts REAL NOT NULL,
                    last_modified_ts REAL NOT NULL,
                    last_prompt TEXT NOT NULL DEFAULT ''
                );
                """
            )

    def close(self) -> None:
        try:
            self._conn.close()
        except Exception:
            pass

    def get_setting(self, key: str, default: str = "") -> str:
        row = self._conn.execute("SELECT value FROM kv_settings WHERE key = ?", (key,)).fetchone()
        return str(row["value"]) if row else default

    def set_setting(self, key: str, value: str) -> None:
        with self._conn:
            self._conn.execute(
                "INSERT INTO kv_settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (key, value),
            )

    def get_colors(self) -> Tuple[Dict[str, str], Dict[str, float]]:
        colors: Dict[str, str] = {}
        ts_map: Dict[str, float] = {}
        for r in self._conn.execute("SELECT chat_id, color, updated_at_ms FROM chat_colors"):
            ts_map[r["chat_id"]] = float(r["updated_at_ms"])
            if r["color"]:
                colors[r["chat_id"]] = str(r["color"])
        return colors, ts_map

    def set_chat_color(self, chat_id: str, color: Optional[str], updated_at_ms: Optional[float] = None) -> str:
        norm = (color or "").strip().lower()
        if norm and norm not in VALID_COLOR_TAGS:
            norm = ""
        ts = float(updated_at_ms) if updated_at_ms is not None else (time.time() * 1000.0)
        existing = self._conn.execute(
            "SELECT color, updated_at_ms FROM chat_colors WHERE chat_id = ?", (chat_id,)
        ).fetchone()
        if existing and updated_at_ms is not None and float(existing["updated_at_ms"]) > ts:
            return str(existing["color"])
        with self._conn:
            self._conn.execute(
                """
                INSERT INTO chat_colors(chat_id, color, updated_at_ms)
                VALUES(?, ?, ?)
                ON CONFLICT(chat_id) DO UPDATE SET color=excluded.color, updated_at_ms=excluded.updated_at_ms
                """,
                (chat_id, norm, ts),
            )
        return norm

    def get_done_states(self) -> Tuple[Dict[str, bool], Dict[str, float]]:
        done_map: Dict[str, bool] = {}
        ts_map: Dict[str, float] = {}
        for r in self._conn.execute("SELECT chat_id, done, updated_at_ms FROM chat_done"):
            cid = str(r["chat_id"])
            ts_map[cid] = float(r["updated_at_ms"])
            if int(r["done"]) != 0:
                done_map[cid] = True
        return done_map, ts_map

    def set_chat_done(self, chat_id: str, done: bool, updated_at_ms: Optional[float] = None) -> bool:
        ts = float(updated_at_ms) if updated_at_ms is not None else (time.time() * 1000.0)
        existing = self._conn.execute(
            "SELECT done, updated_at_ms FROM chat_done WHERE chat_id = ?", (chat_id,)
        ).fetchone()
        if existing and updated_at_ms is not None and float(existing["updated_at_ms"]) > ts:
            return bool(int(existing["done"]))
        with self._conn:
            self._conn.execute(
                """
                INSERT INTO chat_done(chat_id, done, updated_at_ms)
                VALUES(?, ?, ?)
                ON CONFLICT(chat_id) DO UPDATE SET done=excluded.done, updated_at_ms=excluded.updated_at_ms
                """,
                (chat_id, 1 if done else 0, ts),
            )
        return bool(done)

    def _ensure_flag_row(self, chat_id: str) -> sqlite3.Row:
        row = self._conn.execute("SELECT * FROM chat_flags WHERE chat_id = ?", (chat_id,)).fetchone()
        if row:
            return row
        with self._conn:
            self._conn.execute("INSERT OR IGNORE INTO chat_flags(chat_id) VALUES(?)", (chat_id,))
        return self._conn.execute("SELECT * FROM chat_flags WHERE chat_id = ?", (chat_id,)).fetchone()

    def set_pinned(self, chat_id: str, pinned: Optional[bool]) -> bool:
        cur = self._ensure_flag_row(chat_id)
        next_val = (not bool(cur["pinned"])) if pinned is None else bool(pinned)
        with self._conn:
            self._conn.execute("UPDATE chat_flags SET pinned = ? WHERE chat_id = ?", (1 if next_val else 0, chat_id))
        return next_val

    def set_archived(self, chat_id: str, archived: bool) -> None:
        self._ensure_flag_row(chat_id)
        with self._conn:
            self._conn.execute("UPDATE chat_flags SET archived = ? WHERE chat_id = ?", (1 if archived else 0, chat_id))

    def set_deleted(self, chat_id: str, deleted: bool = True) -> None:
        self._ensure_flag_row(chat_id)
        with self._conn:
            self._conn.execute("UPDATE chat_flags SET deleted = ? WHERE chat_id = ?", (1 if deleted else 0, chat_id))

    def mark_seen_completed(self, chat_id: str, ts: Optional[float] = None) -> None:
        self._ensure_flag_row(chat_id)
        val = float(ts if ts is not None else time.time())
        with self._conn:
            self._conn.execute(
                "UPDATE chat_flags SET seen_completed_ts = MAX(seen_completed_ts, ?) WHERE chat_id = ?",
                (val, chat_id),
            )

    def clear_seen_completed(self, chat_id: str) -> None:
        self._ensure_flag_row(chat_id)
        with self._conn:
            self._conn.execute(
                "UPDATE chat_flags SET seen_completed_ts = 0 WHERE chat_id = ?",
                (chat_id,),
            )

    def get_all_flags(self) -> Tuple[Set[str], Set[str], Set[str], Dict[str, float]]:
        pinned: Set[str] = set()
        archived: Set[str] = set()
        deleted: Set[str] = set()
        seen_ts: Dict[str, float] = {}
        for r in self._conn.execute("SELECT chat_id, pinned, archived, deleted, seen_completed_ts FROM chat_flags"):
            cid = str(r["chat_id"])
            if int(r["pinned"]):
                pinned.add(cid)
            if int(r["archived"]):
                archived.add(cid)
            if int(r["deleted"]):
                deleted.add(cid)
            if float(r["seen_completed_ts"]) > 0:
                seen_ts[cid] = float(r["seen_completed_ts"])
        return pinned, archived, deleted, seen_ts

    def upsert_local_conversation(
        self,
        chat_id: str,
        title: str,
        project_id: str,
        project_name: str,
        workspace_path: str,
        model_slug: str,
        step_count: int,
        started_at_ts: float,
        last_modified_ts: float,
        last_prompt: str = "",
    ) -> None:
        with self._conn:
            self._conn.execute(
                """
                INSERT INTO local_conversations(
                    chat_id, title, project_id, project_name, workspace_path,
                    model_slug, step_count, started_at_ts, last_modified_ts, last_prompt
                )
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(chat_id) DO UPDATE SET
                    title = CASE WHEN excluded.title != '' THEN excluded.title ELSE local_conversations.title END,
                    project_id = CASE WHEN excluded.project_id != '' THEN excluded.project_id ELSE local_conversations.project_id END,
                    project_name = CASE WHEN excluded.project_name != '' THEN excluded.project_name ELSE local_conversations.project_name END,
                    workspace_path = CASE WHEN excluded.workspace_path != '' THEN excluded.workspace_path ELSE local_conversations.workspace_path END,
                    model_slug = CASE WHEN excluded.model_slug != '' THEN excluded.model_slug ELSE local_conversations.model_slug END,
                    step_count = MAX(local_conversations.step_count, excluded.step_count),
                    last_modified_ts = MAX(local_conversations.last_modified_ts, excluded.last_modified_ts),
                    last_prompt = CASE WHEN excluded.last_prompt != '' THEN excluded.last_prompt ELSE local_conversations.last_prompt END
                """,
                (
                    chat_id,
                    title,
                    project_id,
                    project_name,
                    workspace_path,
                    model_slug,
                    max(1, step_count),
                    started_at_ts,
                    last_modified_ts,
                    last_prompt,
                ),
            )

    def list_local_conversations(self) -> Dict[str, Dict[str, Any]]:
        out: Dict[str, Dict[str, Any]] = {}
        for r in self._conn.execute("SELECT * FROM local_conversations"):
            out[str(r["chat_id"])] = dict(r)
        return out


# ---------------------------------------------------------------------------
# Project & Workspace Discovery Catalog
# ---------------------------------------------------------------------------

@dataclass
class ProjectEntry:
    project_id: str
    name: str
    workspace_path: Path
    is_automation: bool = False
    mtime: float = 0.0


class AgyWorkspaceCatalog:
    """Discovers projects from `~/.gemini/config/projects/*.json` + git repos in `PROJECTS_ROOT`."""

    def __init__(self, cfg: BridgeConfig) -> None:
        self.cfg = cfg
        self._projects_cache: Optional[Tuple[float, int, Dict[str, ProjectEntry], Dict[str, ProjectEntry]]] = None
        self._uri_remap_cache: Dict[str, Tuple[Optional[Path], str]] = {}

    def remap_uri_cached(self, raw_uri: str) -> Tuple[Optional[Path], str]:
        uri = (raw_uri or "").strip()
        if not uri:
            return (None, "")
        cached = self._uri_remap_cache.get(uri)
        if cached is not None:
            return cached
        mapped = self._remap_uri_to_local_path(uri)
        if mapped is None:
            res = (None, "")
        else:
            key_str = str(mapped.resolve()) if mapped.exists() else str(mapped)
            res = (mapped, key_str)
        if len(self._uri_remap_cache) > 4096:
            self._uri_remap_cache.clear()
        self._uri_remap_cache[uri] = res
        return res

    def _remap_uri_to_local_path(self, raw_uri: str) -> Optional[Path]:
        uri = (raw_uri or "").strip()
        if not uri:
            return None
        if uri.startswith("file://"):
            parsed = urllib.parse.urlparse(uri)
            raw_path = urllib.parse.unquote(parsed.path)
        else:
            raw_path = uri
        p = Path(raw_path)
        if p.exists():
            return p
        # Remap migrated Mac `/Users/<user>/Projects/<repo>` -> Linux `<PROJECTS_ROOT>/<repo>`
        parts = p.parts
        if "Projects" in parts:
            idx = parts.index("Projects")
            rel = Path(*parts[idx + 1 :]) if idx + 1 < len(parts) else Path()
            cand = self.cfg.projects_root / rel
            if cand.exists():
                return cand
        cand_by_name = self.cfg.projects_root / p.name
        if p.name and cand_by_name.exists():
            return cand_by_name
        return p

    def load_projects(self) -> Tuple[Dict[str, ProjectEntry], Dict[str, ProjectEntry]]:
        """Return `(projects_by_id, projects_by_workspace_str)`."""
        projects_dir = self.cfg.gemini_config_dir / "projects"
        pdir_mtime_ns = 0
        try:
            if projects_dir.is_dir():
                pdir_mtime_ns = projects_dir.stat().st_mtime_ns
        except OSError:
            pdir_mtime_ns = 0
        now_mono = time.monotonic()
        if self._projects_cache is not None:
            cached_mono, cached_mtime_ns, cached_by_id, cached_by_ws = self._projects_cache
            if pdir_mtime_ns == cached_mtime_ns and (now_mono - cached_mono) < 3.0:
                return cached_by_id, cached_by_ws

        sidecar_pids: Set[str] = set()
        sidecar_names: Set[str] = set()
        cfg_json_path = self.cfg.gemini_config_dir / "config.json"
        if cfg_json_path.is_file():
            try:
                cfg_obj = json.loads(cfg_json_path.read_text(encoding="utf-8"))
                for sc_name, sc_val in (cfg_obj.get("sidecars") or {}).items():
                    sidecar_names.add(str(sc_name))
                    if isinstance(sc_val, dict) and sc_val.get("projectId"):
                        sidecar_pids.add(str(sc_val["projectId"]))
            except Exception:
                pass
        sidecars_dir = self.cfg.gemini_config_dir / "sidecars"
        if sidecars_dir.is_dir():
            for child in sidecars_dir.iterdir():
                if child.is_dir():
                    sidecar_names.add(child.name)

        by_id: Dict[str, ProjectEntry] = {}
        by_ws: Dict[str, ProjectEntry] = {}
        by_name_lower: Dict[str, ProjectEntry] = {}

        projects_dir = self.cfg.gemini_config_dir / "projects"
        if projects_dir.is_dir():
            for jf in sorted(projects_dir.glob("*.json")):
                try:
                    obj = json.loads(jf.read_text(encoding="utf-8"))
                    if obj.get("archived") is True:
                        continue
                    pid = str(obj.get("id") or jf.stem).strip()
                    name = str(obj.get("name") or pid).strip()
                    if not pid or not name:
                        continue
                    # Exclude empty `/` UI plugin placeholder sidecars per Lesson #14
                    settings = obj.get("settings") or {}
                    has_ws_only_key = "isWorkspaceOnly" in obj
                    has_turbo = settings.get("artifactReviewMode") == "ARTIFACT_REVIEW_MODE_TURBO"
                    is_auto = (
                        pid in sidecar_pids
                        or name in sidecar_names
                        or "/" in name
                        or (not has_ws_only_key and has_turbo)
                    )
                    ws_path: Optional[Path] = None
                    for res in ((obj.get("projectResources") or {}).get("resources") or []):
                        if not isinstance(res, dict):
                            continue
                        uri = (
                            ((res.get("gitFolder") or {}).get("folderUri"))
                            or res.get("folderUri")
                            or ""
                        )
                        mapped = self._remap_uri_to_local_path(str(uri))
                        if mapped is not None:
                            ws_path = mapped
                            if mapped.exists():
                                break
                    if ws_path is None:
                        ws_path = self.cfg.projects_root / name
                    entry = ProjectEntry(
                        project_id=pid,
                        name=name,
                        workspace_path=ws_path,
                        is_automation=is_auto,
                        mtime=jf.stat().st_mtime,
                    )
                    by_id[pid] = entry
                    by_name_lower[name.lower()] = entry
                    if not is_auto:
                        by_ws[str(ws_path.resolve()) if ws_path.exists() else str(ws_path)] = entry
                except Exception:
                    continue

        # Also auto-discover git directories inside `PROJECTS_ROOT`
        if self.cfg.projects_root.is_dir():
            for child in sorted(self.cfg.projects_root.iterdir()):
                if not child.is_dir() or child.name.startswith("."):
                    continue
                resolved_str = str(child.resolve())
                if resolved_str in by_ws or child.name.lower() in by_name_lower:
                    existing = by_ws.get(resolved_str) or by_name_lower.get(child.name.lower())
                    if existing and not existing.workspace_path.exists():
                        existing.workspace_path = child
                    by_ws[resolved_str] = existing  # type: ignore
                    continue
                if (child / ".git").exists():
                    pid = child.name
                    entry = ProjectEntry(
                        project_id=pid,
                        name=child.name,
                        workspace_path=child,
                        is_automation=False,
                        mtime=child.stat().st_mtime,
                    )
                    by_id[pid] = entry
                    by_ws[resolved_str] = entry
                    by_name_lower[child.name.lower()] = entry

        self._projects_cache = (now_mono, pdir_mtime_ns, by_id, by_ws)
        return by_id, by_ws

    def resolve_project(self, project_id_or_name: str) -> ProjectEntry:
        by_id, _ = self.load_projects()
        key = (project_id_or_name or "").strip()
        if key and key in by_id:
            return by_id[key]
        key_lower = key.lower()
        for entry in by_id.values():
            if entry.name.lower() == key_lower:
                return entry
        if key:
            cand = self.cfg.projects_root / key
            if cand.is_dir():
                return ProjectEntry(project_id=key, name=cand.name, workspace_path=cand)
        default_ws = self.cfg.projects_root if self.cfg.projects_root.is_dir() else Path.home()
        return ProjectEntry(project_id=key or "global", name=key or "Global", workspace_path=default_ws)

    def discover_slash_commands(self, project_id: Optional[str] = None) -> List[Dict[str, Any]]:
        commands = [dict(c) for c in DEFAULT_BUILTIN_COMMANDS]
        seen = {c["name"] for c in commands}
        skill_roots = [
            self.cfg.gemini_config_dir / "skills",
            self.cfg.agy_cli_dir / "builtin" / "skills",
            self.cfg.agy_desktop_dir / "builtin" / "skills",
        ]
        if project_id:
            proj = self.resolve_project(project_id)
            if proj.workspace_path.is_dir():
                skill_roots.insert(0, proj.workspace_path / ".agents" / "skills")
                skill_roots.insert(1, proj.workspace_path / ".gemini" / "skills")

        for root in skill_roots:
            if not root.is_dir():
                continue
            for skill_md in sorted(root.glob("*/SKILL.md")):
                name = skill_md.parent.name
                if name in seen:
                    continue
                desc = f"Activate the {name} skill."
                try:
                    head = skill_md.read_text(encoding="utf-8", errors="replace")[:1200]
                    m = re.search(r"^description:\s*(.+)$", head, re.MULTILINE)
                    if m:
                        desc = m.group(1).strip().strip('"').strip("'")
                except Exception:
                    pass
                seen.add(name)
                commands.append(
                    {
                        "id": f"skill:{name}",
                        "name": name,
                        "description": desc[:160],
                        "category": "skill",
                        "source": root.name,
                        "icon": "sparkles",
                    }
                )
        return commands


# ---------------------------------------------------------------------------
# Read-Only SQLite + Transcript Inspector & Analytics Engine
# ---------------------------------------------------------------------------

class AgyTranscriptInspector:
    """Reads `conversation_summaries.db` (strictly `mode=ro`) and `brain/<id>/.../transcript.jsonl`."""

    def __init__(self, cfg: BridgeConfig, catalog: AgyWorkspaceCatalog) -> None:
        self.cfg = cfg
        self.catalog = catalog
        self._analytics_cache: Dict[int, Tuple[float, Dict[str, Any]]] = {}
        self._db_rows_cache: Dict[str, Tuple[Tuple[int, int], Dict[str, Dict[str, Any]]]] = {}
        self._outcome_cache: Dict[str, Tuple[int, int, str, str]] = {}

    @staticmethod
    def _clean_outcome_line(raw: str) -> str:
        s = (raw or "").strip()
        s = s.replace("\\$", "$")
        s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
        s = re.sub(r"`([^`]+)`", r"\1", s)
        s = re.sub(r"\*\*([^*]+)\*\*", r"\1", s)
        s = re.sub(r"(?<!\w)/(?:Users|home|var|etc|srv|tmp)/[^\s,;)]+", "", s)
        s = re.sub(r"\b\d+/\d+\s*(?:tests?|тест\w*)\b[^.,;]*", "", s, flags=re.IGNORECASE)
        s = re.sub(r"\s{2,}", " ", s).strip(" -–—:;,")
        return s.strip()

    def resolve_outcome_summary(
        self,
        chat_id: str,
        app_data_dir: str,
        mod_ts: float,
        step_count: int,
    ) -> Tuple[str, str]:
        """Fast O(1) 32 KB tail extractor for `TL;DR` and `Action` / `От тебя` callouts (Lesson #32)."""
        mod_sec = int(mod_ts)
        cached = self._outcome_cache.get(chat_id)
        if cached is not None and cached[0] == mod_sec and cached[1] == step_count:
            return cached[2], cached[3]

        summary_text = ""
        action_text = ""
        t_path = self.find_transcript_path(chat_id, app_data_dir)
        if t_path and t_path.is_file():
            try:
                size = t_path.stat().st_size
                read_len = min(size, 32768)
                with t_path.open("rb") as fh:
                    if size > read_len:
                        fh.seek(size - read_len)
                        chunk = fh.read(read_len)
                        nl = chunk.find(b"\n")
                        if nl >= 0:
                            chunk = chunk[nl + 1 :]
                    else:
                        chunk = fh.read()
                last_assistant = ""
                for raw_line in reversed(chunk.splitlines()):
                    if not raw_line.strip():
                        continue
                    try:
                        obj = json.loads(raw_line.decode("utf-8", errors="replace"))
                    except Exception:
                        continue
                    if str(obj.get("type") or "") == "PLANNER_RESPONSE":
                        content = str(obj.get("content") or "").strip()
                        if content:
                            last_assistant = content
                            break
                if last_assistant:
                    first_substantive = ""
                    for line in last_assistant.splitlines():
                        s = line.strip()
                        if not s or s.startswith("```") or s.startswith("#"):
                            continue
                        s_unbullet = re.sub(r"^[-*•]\s+", "", s).strip()
                        m_tldr = re.match(r"^(?:\*\*)?TL;DR:?(?:\*\*)?:?\s*(.+)$", s_unbullet, re.IGNORECASE)
                        if m_tldr and not summary_text:
                            summary_text = self._clean_outcome_line(m_tldr.group(1))
                            continue
                        m_act = re.match(
                            r"^(?:\*\*)?(?:От тебя|Action(?:\s+needed)?):?(?:\*\*)?:?\s*(.+)$",
                            s_unbullet,
                            re.IGNORECASE,
                        )
                        if m_act and not action_text:
                            action_text = self._clean_outcome_line(m_act.group(1))
                            continue
                        if not first_substantive and len(s_unbullet) >= 12:
                            first_substantive = self._clean_outcome_line(s_unbullet)
                    if not summary_text and first_substantive:
                        summary_text = first_substantive[:220]
            except OSError:
                pass

        if len(self._outcome_cache) > 1024:
            self._outcome_cache.clear()
        self._outcome_cache[chat_id] = (mod_sec, step_count, summary_text, action_text)
        return summary_text, action_text

    def _candidate_db_paths(self) -> List[Path]:
        out: List[Path] = []
        for base in (self.cfg.agy_cli_dir, self.cfg.agy_desktop_dir):
            db = base / "conversation_summaries.db"
            if db.is_file():
                out.append(db)
        return out

    def _content_roots(self, app_data_dir: str = "") -> List[Path]:
        """Prioritized store roots (`brain/<id>`, `conversations/<id>.db`), live roots first then `vault/`."""
        bases: List[Path] = []
        clean_app = (app_data_dir or "").strip()
        if clean_app:
            p = Path(clean_app)
            if p.is_absolute():
                bases.append(p.parent if p.name == "vault" else p)
            else:
                cand = self.cfg.agy_desktop_dir.parent / clean_app
                if cand.is_dir():
                    bases.append(cand)
        for root in (self.cfg.agy_cli_dir, self.cfg.agy_desktop_dir):
            if root not in bases:
                bases.append(root)
        expanded = list(bases)
        for root in bases:
            v = root / "vault"
            if v not in expanded:
                expanded.append(v)
        return expanded

    def _candidate_brain_dirs(self, chat_id: str, app_data_dir: str = "") -> List[Path]:
        seen: Set[str] = set()
        unique: List[Path] = []
        for root in self._content_roots(app_data_dir):
            d = root / "brain" / chat_id
            s = str(d)
            if s not in seen:
                seen.add(s)
                unique.append(d)
        return unique

    def _candidate_conversation_dbs(
        self,
        chat_id: str,
        transcript_path: Optional[Path] = None,
        app_data_dir: str = "",
    ) -> List[Path]:
        seen: Set[str] = set()
        unique: List[Path] = []
        if transcript_path is not None and len(transcript_path.parents) >= 5:
            first = transcript_path.parents[4] / "conversations" / f"{chat_id}.db"
            seen.add(str(first))
            unique.append(first)
        for root in self._content_roots(app_data_dir):
            cand = root / "conversations" / f"{chat_id}.db"
            s = str(cand)
            if s not in seen:
                seen.add(s)
                unique.append(cand)
        return unique

    def find_brain_dir(self, chat_id: str, app_data_dir: str = "") -> Optional[Path]:
        for d in self._candidate_brain_dirs(chat_id, app_data_dir):
            if d.is_dir():
                return d
        return None

    def find_transcript_path(self, chat_id: str, app_data_dir: str = "") -> Optional[Path]:
        for d in self._candidate_brain_dirs(chat_id, app_data_dir):
            for name in ("transcript_full.jsonl", "transcript.jsonl"):
                cand = d / ".system_generated" / "logs" / name
                if cand.is_file():
                    return cand
        return None

    def load_db_conversations(self) -> Dict[str, Dict[str, Any]]:
        """Read root (`nesting_depth == 0`) rows from `conversation_summaries.db` with WAL mtime caching."""
        merged: Dict[str, Dict[str, Any]] = {}
        cli_dir_resolved = str(self.cfg.agy_cli_dir.resolve()) if self.cfg.agy_cli_dir.exists() else str(self.cfg.agy_cli_dir)
        for db_path in reversed(self._candidate_db_paths()):  # CLI overrides older Desktop snapshot on duplicate ID
            db_key = str(db_path)
            is_cli_db = (
                db_path.parent.name == "antigravity-cli"
                or (db_path.parent.exists() and str(db_path.parent.resolve()) == cli_dir_resolved)
            )
            sig = (0, 0)
            try:
                st_main = db_path.stat().st_mtime_ns
                wal_path = Path(f"{db_key}-wal")
                st_wal = wal_path.stat().st_mtime_ns if wal_path.exists() else 0
                sig = (st_main, st_wal)
            except OSError:
                sig = (0, 0)

            cached_entry = self._db_rows_cache.get(db_key)
            if cached_entry is not None and sig != (0, 0) and cached_entry[0] == sig:
                per_db_rows = cached_entry[1]
            else:
                per_db_rows = {}
                uri = f"file:{urllib.parse.quote(str(db_path))}?mode=ro"
                for attempt in range(3):
                    conn: Optional[sqlite3.Connection] = None
                    try:
                        conn = sqlite3.connect(uri, uri=True, timeout=2.0)
                        conn.row_factory = sqlite3.Row
                        rows = conn.execute(
                            """
                            SELECT conversation_id, title, preview, step_count, last_modified_time,
                                   workspace_uris, status, project_id, parent_conversation_id,
                                   nesting_depth, not_fully_idle, killed, last_user_input_time, app_data_dir
                            FROM conversation_summaries
                            WHERE nesting_depth = 0 AND killed = 0
                            ORDER BY last_modified_time DESC
                            """
                        ).fetchall()
                        for r in rows:
                            cid = str(r["conversation_id"])
                            mod_ts = parse_iso_timestamp(str(r["last_modified_time"]))
                            per_db_rows[cid] = {
                                "chat_id": cid,
                                "title": str(r["title"] or "").strip(),
                                "preview": str(r["preview"] or "").strip(),
                                "step_count": int(r["step_count"] or 0),
                                "last_modified_ts": mod_ts or time.time(),
                                "workspace_uris": str(r["workspace_uris"] or ""),
                                "status": str(r["status"] or ""),
                                "project_id": str(r["project_id"] or ""),
                                "not_fully_idle": bool(r["not_fully_idle"]),
                                "last_user_input_ts": parse_iso_timestamp(str(r["last_user_input_time"])),
                                "app_data_dir": (
                                    str(r["app_data_dir"])
                                    if (r["app_data_dir"] and Path(str(r["app_data_dir"])).is_absolute())
                                    else str(db_path.parent)
                                ),
                                "is_cli_db": is_cli_db,
                            }
                        if sig != (0, 0):
                            self._db_rows_cache[db_key] = (sig, per_db_rows)
                        break
                    except sqlite3.OperationalError:
                        time.sleep(0.08 * (attempt + 1))
                    except Exception:
                        break
                    finally:
                        if conn is not None:
                            try:
                                conn.close()
                            except Exception:
                                pass

            for cid, row_dict in per_db_rows.items():
                prev = merged.get(cid)
                if prev and prev["last_modified_ts"] > row_dict["last_modified_ts"]:
                    continue
                merged[cid] = row_dict
        return merged

    def _build_media_item(self, chat_id: str, raw_target: str, label: str = "") -> Optional[Dict[str, str]]:
        target = (raw_target or "").strip()
        if not target:
            return None
        if target.startswith("http://") or target.startswith("https://"):
            mime, _ = mimetypes.guess_type(target)
            return {
                "name": label or Path(urllib.parse.urlparse(target).path).name or "image",
                "mimeType": mime or "image/png",
                "url": target,
            }
        clean_path = target
        if clean_path.startswith("file://"):
            clean_path = urllib.parse.unquote(urllib.parse.urlparse(clean_path).path)
        clean_path = clean_path.split("#", 1)[0]
        mime, _ = mimetypes.guess_type(clean_path)
        mime = mime or "application/octet-stream"
        encoded = urllib.parse.quote(clean_path, safe="")
        return {
            "name": label or Path(clean_path).name or "attachment",
            "mimeType": mime,
            "url": f"/api/chat/{chat_id}/media?path={encoded}",
        }

    def _read_store_error(
        self,
        transcript_path: Optional[Path],
        chat_id: str,
        after_step_index: int,
        app_data_dir: str = "",
    ) -> Optional[Dict[str, Any]]:
        """The error that ended a turn, from `conversations/<id>.db` (or `vault/conversations/<id>.db`).

        Antigravity leaves the newest step out of `transcript.jsonl` when it is an error, so the
        transcript alone shows a prompt with no reply (Lesson #57).
        """
        db_path = next(
            (p for p in self._candidate_conversation_dbs(chat_id, transcript_path, app_data_dir) if p.is_file()),
            None,
        )
        if db_path is None:
            return None
        try:
            wal_path = Path(f"{db_path}-wal")
            pending_wal = wal_path.exists() and wal_path.stat().st_size > 0
            # Without a pending WAL, `immutable` avoids leaving `-wal` / `-shm` files behind.
            uri = f"file:{urllib.parse.quote(str(db_path))}?mode=ro" + ("" if pending_wal else "&immutable=1")
            with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as conn:
                row = conn.execute(
                    "SELECT idx, step_type, step_payload FROM steps ORDER BY idx DESC LIMIT 1"
                ).fetchone()
        except (OSError, sqlite3.Error):
            return None
        if not row or row[1] != STORE_ERROR_STEP_TYPE or int(row[0]) <= after_step_index:
            return None
        decoded = decode_store_error_step(bytes(row[2] or b""))
        return {**decoded, "stepIndex": int(row[0])} if decoded else None

    def _read_store_fallback_messages(
        self,
        chat_id: str,
        app_data_dir: str = "",
    ) -> Tuple[List[Dict[str, Any]], float]:
        """Hydrate unflushed `USER_INPUT` (`step_type = 14`) prompts directly from `conversations/<id>.db`."""
        db_path = next(
            (p for p in self._candidate_conversation_dbs(chat_id, None, app_data_dir) if p.is_file()),
            None,
        )
        if db_path is None:
            return [], 0.0
        try:
            mtime = db_path.stat().st_mtime
            wal_path = Path(f"{db_path}-wal")
            pending_wal = wal_path.exists() and wal_path.stat().st_size > 0
            uri = f"file:{urllib.parse.quote(str(db_path))}?mode=ro" + ("" if pending_wal else "&immutable=1")
            with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as conn:
                rows = conn.execute(
                    "SELECT idx, step_payload FROM steps WHERE step_type = ? ORDER BY idx ASC LIMIT 60",
                    (STORE_USER_STEP_TYPE,),
                ).fetchall()
        except (OSError, sqlite3.Error):
            return [], 0.0
        out: List[Dict[str, Any]] = []
        for _, raw_blob in rows:
            decoded = decode_store_user_step(bytes(raw_blob or b""))
            if decoded and decoded.get("text"):
                out.append(
                    {
                        "role": "user",
                        "text": decoded["text"],
                        "timestamp": decoded.get("timestamp") or utc_now_iso(mtime),
                    }
                )
        return out, mtime

    def _read_fts_fallback_messages(
        self,
        chat_id: str,
        app_data_dir: str = "",
        limit: int = 14,
    ) -> List[Dict[str, Any]]:
        """Reconstruct pruned pre-vault conversation turns from `conversations_fts`."""
        db_files: List[Path] = []
        for root in self._content_roots(app_data_dir):
            cand = (root / "summaries_archive.db") if root.name == "vault" else (root / "conversation_summaries.db")
            if cand not in db_files and cand.is_file():
                db_files.append(cand)
        for db_path in db_files:
            try:
                wal_path = Path(f"{db_path}-wal")
                pending_wal = wal_path.exists() and wal_path.stat().st_size > 0
                uri = f"file:{urllib.parse.quote(str(db_path))}?mode=ro" + ("" if pending_wal else "&immutable=1")
                with contextlib.closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as conn:
                    rows = conn.execute(
                        """
                        SELECT user_body, agent_body, last_step_created_at
                        FROM conversations_fts
                        WHERE conversation_id = ? AND chunk_index >= 0
                        ORDER BY chunk_index ASC
                        LIMIT 40
                        """,
                        (chat_id,),
                    ).fetchall()
            except (OSError, sqlite3.Error):
                continue
            out: List[Dict[str, Any]] = []
            for u_raw, a_raw, ts_raw in rows:
                u_txt = str(u_raw or "").strip()
                a_txt = str(a_raw or "").strip()
                ts = str(ts_raw or "").strip() or utc_now_iso()
                if u_txt:
                    out.append({"role": "user", "text": u_txt[:60000], "timestamp": ts})
                if a_txt:
                    out.append({"role": "assistant", "text": a_txt[:60000], "timestamp": ts})
            if out:
                return out[-max(1, limit) :]
        return []

    def read_transcript_stream(
        self,
        chat_id: str,
        app_data_dir: str = "",
        limit: int = 14,
    ) -> Dict[str, Any]:
        """Parse `transcript.jsonl` safely (`errors='replace'`), extracting messages, media, questions & terminal errors."""
        t_path = self.find_transcript_path(chat_id, app_data_dir)
        messages: List[Dict[str, Any]] = []
        pending_questions: List[Dict[str, Any]] = []
        last_non_checkpoint: Optional[Dict[str, Any]] = None
        brain_dir = self.find_brain_dir(chat_id, app_data_dir)
        fallback_mtime = 0.0
        planner_steps_since_reply = 0
        tool_runs_since_reply = 0

        if t_path and t_path.is_file():
            try:
                fallback_mtime = t_path.stat().st_mtime
                raw_lines = t_path.read_bytes().splitlines()
            except OSError:
                raw_lines = []

            for raw_line in raw_lines:
                if not raw_line.strip():
                    continue
                try:
                    obj = json.loads(raw_line.decode("utf-8", errors="replace"))
                except Exception:
                    continue
                if not isinstance(obj, dict):
                    continue

                step_type = str(obj.get("type") or "")
                if step_type != "CHECKPOINT":
                    last_non_checkpoint = obj

                created_at = str(obj.get("created_at") or "")
                if step_type == "USER_INPUT":
                    pending_questions = []
                    planner_steps_since_reply = 0
                    tool_runs_since_reply = 0
                    txt = clean_user_prompt_text(str(obj.get("content") or ""))
                    media_list: List[Dict[str, str]] = []
                    for m in obj.get("media") or []:
                        if isinstance(m, dict) and m.get("uri"):
                            item = self._build_media_item(chat_id, str(m["uri"]), Path(str(m["uri"])).name)
                            if item:
                                media_list.append(item)
                    if txt or media_list:
                        entry: Dict[str, Any] = {
                            "role": "user",
                            "text": txt,
                            "timestamp": created_at or utc_now_iso(),
                        }
                        if media_list:
                            entry["media"] = media_list
                        messages.append(entry)

                elif step_type == "PLANNER_RESPONSE":
                    content = str(obj.get("content") or "").strip()
                    media_list = []
                    for m in obj.get("media") or []:
                        if isinstance(m, dict) and m.get("uri"):
                            item = self._build_media_item(chat_id, str(m["uri"]), Path(str(m["uri"])).name)
                            if item:
                                media_list.append(item)
                    for alt, img_src in extract_markdown_images(content)[:12]:
                        item = self._build_media_item(chat_id, img_src, alt)
                        if item and all(x["url"] != item["url"] for x in media_list):
                            media_list.append(item)
                    # Lesson #15: auto-extract up to 12 embedded images from linked `.md` brain artifacts
                    if brain_dir and len(media_list) < 12:
                        for _, target in extract_markdown_links(content):
                            clean_t = target
                            if clean_t.startswith("file://"):
                                clean_t = urllib.parse.unquote(urllib.parse.urlparse(clean_t).path)
                            clean_t = clean_t.split("#", 1)[0]
                            if clean_t.endswith(".md"):
                                art_p = Path(clean_t)
                                if not art_p.is_file():
                                    art_p = brain_dir / art_p.name
                                if art_p.is_file():
                                    try:
                                        art_txt = art_p.read_text(encoding="utf-8", errors="replace")
                                        for alt, img_src in extract_markdown_images(art_txt):
                                            item = self._build_media_item(chat_id, img_src, alt)
                                            if item and all(x["url"] != item["url"] for x in media_list):
                                                media_list.append(item)
                                            if len(media_list) >= 12:
                                                break
                                    except OSError:
                                        pass

                    # Check `ask_question` tool calls
                    step_questions: List[Dict[str, Any]] = []
                    for tc in obj.get("tool_calls") or []:
                        if not isinstance(tc, dict):
                            continue
                        tname = str(tc.get("name") or "")
                        if tname == "ask_question":
                            args = tc.get("args") or tc.get("parameters") or {}
                            if isinstance(args, str):
                                try:
                                    args = json.loads(args)
                                except Exception:
                                    args = {}
                            for idx, q in enumerate((args.get("questions") or []) if isinstance(args, dict) else []):
                                if isinstance(q, dict) and q.get("question"):
                                    step_questions.append(
                                        {
                                            "index": idx,
                                            "question": str(q["question"]),
                                            "isMultiSelect": bool(q.get("is_multi_select") or q.get("isMultiSelect")),
                                            "options": [str(o) for o in (q.get("options") or [])],
                                        }
                                    )
                    if step_questions:
                        pending_questions = attach_question_id(
                            antigravity_question_id(chat_id, obj.get("step_index"), step_questions),
                            step_questions,
                        )
                    elif obj.get("tool_calls"):
                        pending_questions = []

                    if content or media_list or step_questions:
                        planner_steps_since_reply = 0
                        tool_runs_since_reply = 0
                        vis_text = content or (step_questions[0]["question"] if step_questions else "")
                        entry = {
                            "role": "assistant",
                            "text": vis_text,
                            "timestamp": created_at or utc_now_iso(),
                        }
                        if media_list:
                            entry["media"] = media_list
                        messages.append(entry)
                    else:
                        planner_steps_since_reply += 1

                elif step_type == "GENERIC":
                    tool_runs_since_reply += 1

        if not messages and last_non_checkpoint is None:
            store_msgs, store_mtime = self._read_store_fallback_messages(chat_id, app_data_dir)
            if store_msgs:
                messages.extend(store_msgs)
                if fallback_mtime <= 0.0:
                    fallback_mtime = store_mtime

        agent_error: Optional[Dict[str, Any]] = None
        if last_non_checkpoint and str(last_non_checkpoint.get("type") or "") == "ERROR_MESSAGE":
            err_msg = str(
                last_non_checkpoint.get("content")
                or last_non_checkpoint.get("error")
                or "Agent terminated due to an unexpected error."
            ).strip()
            agent_error = {
                "title": "Agent terminated due to error",
                "message": err_msg,
                "stepIndex": int(last_non_checkpoint.get("step_index") or 0),
                "timestamp": str(last_non_checkpoint.get("created_at") or utc_now_iso()),
            }
        else:
            last_idx = int(last_non_checkpoint.get("step_index")) if (last_non_checkpoint and last_non_checkpoint.get("step_index") is not None) else -1
            agent_error = self._read_store_error(
                t_path, chat_id, last_idx, app_data_dir=app_data_dir
            )

        if not messages and agent_error is None:
            messages = self._read_fts_fallback_messages(chat_id, app_data_dir=app_data_dir, limit=limit)

        db_row = self.load_db_conversations().get(chat_id)
        db_running = bool(
            db_row
            and str(db_row.get("status") or "").endswith("_RUNNING")
            and (time.time() - float(db_row.get("last_modified_ts") or 0.0)) < 900.0
        )

        if (
            not db_running
            and not pending_questions
            and agent_error is None
            and messages
            and messages[-1].get("role") == "user"
        ):
            if planner_steps_since_reply > 0:
                steps_part = "1 planning step" if planner_steps_since_reply == 1 else f"{planner_steps_since_reply} planning steps"
                tools_part = "1 tool run" if tool_runs_since_reply == 1 else f"{tool_runs_since_reply} tool runs"
                messages.append(
                    {
                        "role": "assistant",
                        "text": (
                            "\u23f3 **No written reply for this turn.**\n\n"
                            f"The agent ran {steps_part} and {tools_part}, then went idle without answering. "
                            "Send a short nudge to make it summarize what it did."
                        ),
                        "timestamp": str((last_non_checkpoint or {}).get("created_at") or messages[-1].get("timestamp") or utc_now_iso()),
                    }
                )
            else:
                agent_error = unanswered_idle_turn_error(
                    is_running_now=False,
                    has_pending_questions=False,
                    has_queued_messages=False,
                    has_existing_error=False,
                    last_message_role="user",
                    last_message_timestamp=str(messages[-1].get("timestamp") or ""),
                    fallback_mtime_ts=fallback_mtime or float((db_row or {}).get("last_modified_ts") or 0.0),
                )

        return {
            "messages": messages[-max(1, limit) :],
            "all_messages_count": len(messages),
            "pendingQuestions": pending_questions,
            "agentError": agent_error,
        }

    def read_transcript_texts(
        self,
        chat_id: str,
        app_data_dir: str = "",
        max_bytes: int = SEARCH_MAX_FILE_BYTES,
    ) -> Tuple[List[str], int, bool]:
        """Byte-capped plain-text view of `transcript.jsonl` for `GET /api/search`.

        Returns `(message_texts, bytes_read, clipped)`. Unlike `read_transcript_stream`
        this never loads the whole file, never resolves media and never touches live
        session state, so it is safe to call from a worker thread for many chats.
        """
        t_path = self.find_transcript_path(chat_id, app_data_dir)
        if not t_path or not t_path.is_file():
            return [], 0, False
        try:
            size = t_path.stat().st_size
            with t_path.open("rb") as fh:
                raw = fh.read(max(0, min(size, max_bytes)))
        except OSError:
            return [], 0, False

        clipped = size > len(raw)
        if clipped:
            # Drop the trailing partial JSONL record so no multi-byte character is split.
            nl = raw.rfind(b"\n")
            raw = raw[: nl + 1] if nl >= 0 else b""

        texts: List[str] = []
        for raw_line in raw.splitlines():
            if not raw_line.strip():
                continue
            try:
                obj = json.loads(raw_line.decode("utf-8", errors="replace"))
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            step_type = str(obj.get("type") or "")
            if step_type == "USER_INPUT":
                txt = clean_user_prompt_text(str(obj.get("content") or ""))
            elif step_type == "PLANNER_RESPONSE":
                txt = str(obj.get("content") or "").strip()
            else:
                continue
            if txt:
                texts.append(txt)
        return texts, len(raw), clipped

    def resolve_allowed_media_file(
        self,
        chat_id: str,
        requested_path: str,
        workspace_path: Optional[Path] = None,
    ) -> Optional[Tuple[Path, str]]:
        clean = (requested_path or "").strip()
        if clean.startswith("file://"):
            clean = urllib.parse.unquote(urllib.parse.urlparse(clean).path)
        clean = clean.split("#", 1)[0]
        if not clean:
            return None
        p = Path(clean)
        if not p.is_file() and "/brain/" in clean and "/vault/brain/" not in clean:
            vault_p = Path(clean.replace("/brain/", "/vault/brain/", 1))
            if vault_p.is_file():
                p = vault_p
        if not p.is_file():
            bdir = self.find_brain_dir(chat_id)
            if bdir and (bdir / p.name).is_file():
                p = bdir / p.name
            elif bdir and (bdir / ".user_uploaded" / p.name).is_file():
                p = bdir / ".user_uploaded" / p.name
            else:
                return None

        resolved = p.resolve()
        allowed_roots = [
            (self.cfg.agy_cli_dir / "brain").resolve(),
            (self.cfg.agy_desktop_dir / "brain").resolve(),
            (self.cfg.agy_cli_dir / "vault" / "brain").resolve(),
            (self.cfg.agy_desktop_dir / "vault" / "brain").resolve(),
            (self.cfg.data_dir / "uploads").resolve(),
        ]
        if workspace_path and workspace_path.exists():
            allowed_roots.append(workspace_path.resolve())
        if self.cfg.projects_root.exists():
            allowed_roots.append(self.cfg.projects_root.resolve())

        if not any(resolved == root or root in resolved.parents for root in allowed_roots):
            return None

        mime, _ = mimetypes.guess_type(str(resolved))
        mime = mime or "application/octet-stream"
        if not (mime.startswith("image/") or mime.startswith("video/") or mime.startswith("audio/") or resolved.suffix.lower() in (".md", ".txt", ".pdf", ".json")):
            return None
        return resolved, mime

    def list_artifacts(self, chat_id: str, app_data_dir: str = "") -> List[Dict[str, Any]]:
        bdir = self.find_brain_dir(chat_id, app_data_dir)
        if not bdir or not bdir.is_dir():
            return []
        items: List[Dict[str, Any]] = []
        for f in sorted(bdir.iterdir()):
            if not f.is_file() or f.name.startswith("."):
                continue
            if f.suffix.lower() in (".md", ".txt", ".json", ".html", ".csv"):
                st = f.stat()
                items.append(
                    {
                        "name": f.name,
                        "size": int(st.st_size),
                        "modifiedAt": utc_now_iso(st.st_mtime),
                    }
                )
        items.sort(key=lambda x: x["modifiedAt"], reverse=True)
        return items

    def read_artifact(self, chat_id: str, name: str, app_data_dir: str = "") -> Optional[str]:
        safe_name = Path(name).name
        if not safe_name or safe_name != name or safe_name.startswith("."):
            return None
        bdir = self.find_brain_dir(chat_id, app_data_dir)
        if not bdir:
            return None
        target = (bdir / safe_name).resolve()
        if bdir.resolve() not in target.parents or not target.is_file():
            return None
        return target.read_text(encoding="utf-8", errors="replace")

    def build_analytics_payload(
        self,
        days: int,
        local_convos: Dict[str, Dict[str, Any]],
        force_refresh: bool = False,
    ) -> Dict[str, Any]:
        days = max(1, min(days, 365))
        now = time.time()
        cached = self._analytics_cache.get(days)
        if cached and not force_refresh and (now - cached[0]) < 15.0:
            return cached[1]

        db_convos = self.load_db_conversations()
        all_convos = dict(db_convos)
        for cid, lc in local_convos.items():
            if cid not in all_convos:
                all_convos[cid] = {
                    "chat_id": cid,
                    "title": lc.get("title", "Conversation"),
                    "step_count": int(lc.get("step_count", 1)),
                    "last_modified_ts": float(lc.get("last_modified_ts", now)),
                    "workspace_uris": lc.get("workspace_path", ""),
                    "project_id": lc.get("project_id", ""),
                    "app_data_dir": str(self.cfg.agy_cli_dir),
                }

        by_id, by_ws = self.catalog.load_projects()
        today_dt = dt.datetime.now(dt.timezone.utc).date()
        start_date = today_dt - dt.timedelta(days=days - 1)
        yesterday_str = (today_dt - dt.timedelta(days=1)).isoformat()
        today_str = today_dt.isoformat()

        daily_buckets: Dict[str, Dict[str, Any]] = {}
        for i in range(days):
            d = start_date + dt.timedelta(days=i)
            ds = d.isoformat()
            daily_buckets[ds] = {
                "date": ds,
                "weekday": d.strftime("%a"),
                "dayLabel": d.strftime("%b %d"),
                "newChats": 0,
                "active_set": set(),
                "userMessages": 0,
                "assistantMessages": 0,
                "agentTurns": 0,
                "toolSteps": 0,
                "inputTokens": 0,
                "outputTokens": 0,
                "cacheReadTokens": 0,
                "totalTokens": 0,
            }

        weekday_totals = {i: {"user": 0, "assistant": 0, "newChats": 0, "days": set()} for i in range(7)}
        hourly_totals = {h: {"user": 0, "assistant": 0} for h in range(24)}
        proj_stats: Dict[str, Dict[str, Any]] = {}
        today_proj_stats: Dict[str, Dict[str, Any]] = {}
        top_chats: List[Dict[str, Any]] = []

        all_user_msgs = 0
        all_asst_msgs = 0
        all_agent_turns = 0
        all_steps = 0
        all_tokens = 0
        active_dates_all: Set[dt.date] = set()

        for cid, row in all_convos.items():
            pid = str(row.get("project_id") or "")
            proj_entry = by_id.get(pid)
            if not proj_entry:
                ws_raw = str(row.get("workspace_uris") or "").split(",")[0].strip()
                mapped = self.catalog._remap_uri_to_local_path(ws_raw)
                if mapped:
                    proj_entry = by_ws.get(str(mapped.resolve()) if mapped.exists() else str(mapped))
            pname = proj_entry.name if proj_entry else (pid or "Global")
            pkey = proj_entry.project_id if proj_entry else (pid or "global")

            t_path = self.find_transcript_path(cid, str(row.get("app_data_dir") or ""))
            chat_user = 0
            chat_asst = 0
            chat_steps = int(row.get("step_count") or 0)
            first_date: Optional[dt.date] = None

            if t_path and t_path.is_file():
                try:
                    lines = t_path.read_bytes().splitlines()
                except OSError:
                    lines = []
                for raw_line in lines:
                    if not raw_line.strip():
                        continue
                    try:
                        ev = json.loads(raw_line.decode("utf-8", errors="replace"))
                    except Exception:
                        continue
                    if not isinstance(ev, dict):
                        continue
                    ts = parse_iso_timestamp(str(ev.get("created_at") or "")) or float(row.get("last_modified_ts") or now)
                    ev_dt = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc)
                    ev_date = ev_dt.date()
                    ds = ev_date.isoformat()
                    if first_date is None or ev_date < first_date:
                        first_date = ev_date
                    active_dates_all.add(ev_date)

                    st = str(ev.get("type") or "")
                    in_tok = int(ev.get("input_tokens") or 0)
                    out_tok = int(ev.get("output_tokens") or 0)
                    cache_tok = int(ev.get("cache_read_tokens") or 0)
                    step_tok = in_tok + out_tok
                    all_tokens += step_tok

                    is_u = st == "USER_INPUT"
                    tcs = ev.get("tool_calls") or []
                    has_ask = any(isinstance(tc, dict) and tc.get("name") == "ask_question" for tc in tcs)
                    is_vis_a = st == "PLANNER_RESPONSE" and bool(str(ev.get("content") or "").strip() or ev.get("media") or has_ask)
                    is_turn = st == "PLANNER_RESPONSE"
                    tool_cnt = len(tcs) if isinstance(tcs, list) else 0

                    if is_u:
                        chat_user += 1
                        all_user_msgs += 1
                    if is_vis_a:
                        chat_asst += 1
                        all_asst_msgs += 1
                    if is_turn:
                        all_agent_turns += 1

                    wd = ev_date.weekday()
                    weekday_totals[wd]["days"].add(ds)
                    if is_u:
                        weekday_totals[wd]["user"] += 1
                        hourly_totals[ev_dt.hour]["user"] += 1
                    if is_vis_a:
                        weekday_totals[wd]["assistant"] += 1
                        hourly_totals[ev_dt.hour]["assistant"] += 1

                    if ds in daily_buckets:
                        b = daily_buckets[ds]
                        b["active_set"].add(cid)
                        if is_u:
                            b["userMessages"] += 1
                        if is_vis_a:
                            b["assistantMessages"] += 1
                        if is_turn:
                            b["agentTurns"] += 1
                        b["toolSteps"] += tool_cnt
                        b["inputTokens"] += in_tok
                        b["outputTokens"] += out_tok
                        b["cacheReadTokens"] += cache_tok
                        b["totalTokens"] += step_tok

                        ps = proj_stats.setdefault(
                            pkey,
                            {
                                "id": pkey,
                                "name": pname,
                                "newChats": 0,
                                "active_set": set(),
                                "userMessages": 0,
                                "assistantMessages": 0,
                                "toolSteps": 0,
                                "totalTokens": 0,
                            },
                        )
                        ps["active_set"].add(cid)
                        ps["userMessages"] += 1 if is_u else 0
                        ps["assistantMessages"] += 1 if is_vis_a else 0
                        ps["toolSteps"] += tool_cnt
                        ps["totalTokens"] += step_tok

                    if ds == today_str:
                        tps = today_proj_stats.setdefault(
                            pkey,
                            {
                                "id": pkey,
                                "name": pname,
                                "newChats": 0,
                                "active_set": set(),
                                "userMessages": 0,
                                "assistantMessages": 0,
                                "toolSteps": 0,
                                "totalTokens": 0,
                            },
                        )
                        tps["active_set"].add(cid)
                        tps["userMessages"] += 1 if is_u else 0
                        tps["assistantMessages"] += 1 if is_vis_a else 0
                        tps["toolSteps"] += tool_cnt
                        tps["totalTokens"] += step_tok
            else:
                mod_dt = dt.datetime.fromtimestamp(float(row.get("last_modified_ts") or now), tz=dt.timezone.utc)
                first_date = mod_dt.date()
                active_dates_all.add(first_date)
                chat_user = 1

            all_steps += max(chat_steps, chat_user + chat_asst)
            if first_date:
                fds = first_date.isoformat()
                weekday_totals[first_date.weekday()]["newChats"] += 1
                if fds in daily_buckets:
                    daily_buckets[fds]["newChats"] += 1
                    if pkey in proj_stats:
                        proj_stats[pkey]["newChats"] += 1
                if fds == today_str and pkey in today_proj_stats:
                    today_proj_stats[pkey]["newChats"] += 1

            top_chats.append(
                {
                    "id": cid,
                    "title": str(row.get("title") or "Conversation"),
                    "projectName": pname,
                    "messages": chat_user + chat_asst,
                    "userMessages": chat_user,
                    "assistantMessages": chat_asst,
                    "steps": chat_steps,
                    "lastModifiedAt": utc_now_iso(float(row.get("last_modified_ts") or now)),
                }
            )

        top_chats.sort(key=lambda c: (c["messages"], c["steps"]), reverse=True)

        def _finalize_projects(raw_map: Dict[str, Dict[str, Any]]) -> List[Dict[str, Any]]:
            total_m = sum(v["userMessages"] + v["assistantMessages"] for v in raw_map.values()) or 1
            items: List[Dict[str, Any]] = []
            for v in raw_map.values():
                tm = v["userMessages"] + v["assistantMessages"]
                items.append(
                    {
                        "id": v["id"],
                        "name": v["name"],
                        "newChats": v["newChats"],
                        "activeChats": len(v["active_set"]),
                        "totalMessages": tm,
                        "userMessages": v["userMessages"],
                        "assistantMessages": v["assistantMessages"],
                        "toolSteps": v["toolSteps"],
                        "totalTokens": v["totalTokens"],
                        "sharePercent": round((tm * 100.0) / total_m, 1),
                    }
                )
            items.sort(key=lambda x: (x["totalMessages"], x["totalTokens"]), reverse=True)
            return items

        daily_list: List[Dict[str, Any]] = []
        for ds, b in sorted(daily_buckets.items()):
            tm = b["userMessages"] + b["assistantMessages"]
            daily_list.append(
                {
                    "date": ds,
                    "weekday": b["weekday"],
                    "dayLabel": b["dayLabel"],
                    "newChats": b["newChats"],
                    "activeChats": len(b["active_set"]),
                    "userMessages": b["userMessages"],
                    "assistantMessages": b["assistantMessages"],
                    "totalMessages": tm,
                    "agentTurns": b["agentTurns"],
                    "toolSteps": b["toolSteps"],
                    "totalTokens": b["totalTokens"],
                    "_in": b["inputTokens"],
                    "_out": b["outputTokens"],
                    "_cache": b["cacheReadTokens"],
                }
            )

        tb = daily_buckets.get(today_str) or {
            "newChats": 0,
            "active_set": set(),
            "userMessages": 0,
            "assistantMessages": 0,
            "agentTurns": 0,
            "toolSteps": 0,
            "inputTokens": 0,
            "outputTokens": 0,
            "cacheReadTokens": 0,
        }
        yb = daily_buckets.get(yesterday_str) or {"newChats": 0, "userMessages": 0, "assistantMessages": 0}
        t_total_m = tb["userMessages"] + tb["assistantMessages"]
        y_total_m = yb["userMessages"] + yb["assistantMessages"]

        today_summary = {
            "date": today_str,
            "newChats": tb["newChats"],
            "activeChats": len(tb["active_set"]),
            "totalMessages": t_total_m,
            "userMessages": tb["userMessages"],
            "assistantMessages": tb["assistantMessages"],
            "agentTurns": tb["agentTurns"],
            "toolSteps": tb["toolSteps"],
            "inputTokens": tb["inputTokens"],
            "outputTokens": tb["outputTokens"],
            "cacheReadTokens": tb["cacheReadTokens"],
            "deltaChatsVsYesterday": tb["newChats"] - yb["newChats"],
            "deltaMessagesVsYesterday": t_total_m - y_total_m,
            "deltaUserMessagesVsYesterday": tb["userMessages"] - yb["userMessages"],
            "deltaAssistantMessagesVsYesterday": tb["assistantMessages"] - yb["assistantMessages"],
            "projects": _finalize_projects(today_proj_stats),
        }

        p_new = sum(d["newChats"] for d in daily_list)
        p_act_chats = len({cid for b in daily_buckets.values() for cid in b["active_set"]})
        p_user = sum(d["userMessages"] for d in daily_list)
        p_asst = sum(d["assistantMessages"] for d in daily_list)
        p_tot_m = p_user + p_asst
        p_turns = sum(d["agentTurns"] for d in daily_list)
        p_tools = sum(d["toolSteps"] for d in daily_list)
        p_in = sum(d["_in"] for d in daily_list)
        p_out = sum(d["_out"] for d in daily_list)
        p_cache = sum(d["_cache"] for d in daily_list)
        p_act_days = sum(1 for d in daily_list if d["totalMessages"] > 0 or d["newChats"] > 0)

        for d in daily_list:
            d.pop("_in", None)
            d.pop("_out", None)
            d.pop("_cache", None)

        denom_chats = max(1, p_act_chats)
        period_summary = {
            "newChats": p_new,
            "activeChats": p_act_chats,
            "totalMessages": p_tot_m,
            "userMessages": p_user,
            "assistantMessages": p_asst,
            "agentTurns": p_turns,
            "toolSteps": p_tools,
            "inputTokens": p_in,
            "outputTokens": p_out,
            "cacheReadTokens": p_cache,
            "avgMessagesPerDay": round(p_tot_m / days, 1),
            "avgUserMessagesPerDay": round(p_user / days, 1),
            "avgAssistantMessagesPerDay": round(p_asst / days, 1),
            "avgChatsPerDay": round(p_new / days, 1),
            "avgMessagesPerChat": round(p_tot_m / denom_chats, 1),
            "avgUserMessagesPerChat": round(p_user / denom_chats, 1),
            "avgAssistantMessagesPerChat": round(p_asst / denom_chats, 1),
            "agentToUserRatio": round(p_asst / max(1, p_user), 2),
            "activeDays": p_act_days,
        }

        # Compute streaks
        sorted_dates = sorted(active_dates_all)
        longest_streak = 0
        cur_run = 0
        prev_d: Optional[dt.date] = None
        for d in sorted_dates:
            if prev_d is not None and (d - prev_d).days == 1:
                cur_run += 1
            else:
                cur_run = 1
            longest_streak = max(longest_streak, cur_run)
            prev_d = d

        cur_streak = 0
        cursor = today_dt if today_dt in active_dates_all else (today_dt - dt.timedelta(days=1))
        while cursor in active_dates_all:
            cur_streak += 1
            cursor -= dt.timedelta(days=1)

        wd_labels = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        wd_dist: List[Dict[str, Any]] = []
        busiest_wd = "Mon"
        busiest_wd_msgs = 0
        for idx in range(7):
            w = weekday_totals[idx]
            tm = w["user"] + w["assistant"]
            if tm > busiest_wd_msgs:
                busiest_wd_msgs = tm
                busiest_wd = wd_labels[idx]
            wd_dist.append(
                {
                    "weekdayIndex": idx,
                    "label": wd_labels[idx],
                    "avgMessages": round(tm / max(1, len(w["days"])), 1),
                    "totalMessages": tm,
                    "userMessages": w["user"],
                    "assistantMessages": w["assistant"],
                    "newChats": w["newChats"],
                }
            )

        hr_dist: List[Dict[str, Any]] = []
        peak_hr = 12
        peak_hr_msgs = 0
        for h in range(24):
            tm = hourly_totals[h]["user"] + hourly_totals[h]["assistant"]
            if tm > peak_hr_msgs:
                peak_hr_msgs = tm
                peak_hr = h
            hr_dist.append(
                {
                    "hour": h,
                    "messages": tm,
                    "userMessages": hourly_totals[h]["user"],
                    "assistantMessages": hourly_totals[h]["assistant"],
                }
            )

        db_paths = self._candidate_db_paths()
        db_size = sum(p.stat().st_size for p in db_paths if p.is_file())

        payload = {
            "ok": True,
            "generatedAt": utc_now_iso(now),
            "rangeDays": days,
            "today": today_summary,
            "period": period_summary,
            "allTime": {
                "totalChats": len(all_convos),
                "totalProjects": max(1, len(by_id)),
                "totalSteps": all_steps,
                "totalUserMessages": all_user_msgs,
                "totalAssistantMessages": all_asst_msgs,
                "totalMessages": all_user_msgs + all_asst_msgs,
                "totalAgentTurns": all_agent_turns,
                "totalTokens": all_tokens,
                "trackedDays": len(active_dates_all),
                "currentStreakDays": cur_streak,
                "longestStreakDays": longest_streak,
                "peakHour": peak_hr,
                "peakHourHasData": peak_hr_msgs > 0,
                "busiestWeekday": busiest_wd,
                "busiestWeekdayHasData": busiest_wd_msgs > 0,
            },
            "daily": daily_list,
            "weekdayDistribution": wd_dist,
            "hourlyDistribution": hr_dist,
            "projects": _finalize_projects(proj_stats),
            "topChats": top_chats[:15],
            "storage": {
                "persistedOnMac": True,
                "dbPath": str(db_paths[0]) if db_paths else str(self.cfg.agy_cli_dir / "conversation_summaries.db"),
                "dbSizeBytes": db_size,
                "trackedConversations": len(all_convos),
                "trackedDays": len(active_dates_all),
                "lastSyncedAt": utc_now_iso(now),
                "isDegraded": False,
                "warning": None,
            },
        }
        self._analytics_cache[days] = (now, payload)
        return payload


# ---------------------------------------------------------------------------
# Headless `agy` CLI Stream-JSON Process Manager
# ---------------------------------------------------------------------------

@dataclass
class LiveAgySession:
    chat_id: str
    project_id: str
    project_name: str
    workspace_path: Path
    model_slug: str
    title: str
    phase: str = "running"  # "running" | "waitingForUser" | "completed" | "idle"
    step_count: int = 1
    active_subagents: int = 0
    current_action: str = "Starting agent..."
    action_icon: str = "sparkles"
    started_at_ts: float = field(default_factory=time.time)
    last_modified_ts: float = field(default_factory=time.time)
    last_active_ts: float = field(default_factory=time.time)
    live_thinking: str = ""
    live_tools: List[str] = field(default_factory=list)
    queued_messages: List[Dict[str, str]] = field(default_factory=list)
    pending_questions: List[Dict[str, Any]] = field(default_factory=list)
    agent_error: Optional[Dict[str, Any]] = None
    in_memory_messages: List[Dict[str, Any]] = field(default_factory=list)
    proc: Optional[asyncio.subprocess.Process] = None
    reader_task: Optional[asyncio.Task[None]] = None
    stderr_task: Optional[asyncio.Task[None]] = None
    turn_active: bool = False
    stop_requested: bool = False
    force_interrupt_prompt: Optional[str] = None
    last_prompt: str = ""
    stderr_tail: List[str] = field(default_factory=list)


class AgySessionManager:
    """Manages parallel headless `agy --input-format stream-json --output-format stream-json` processes."""

    def __init__(
        self,
        cfg: BridgeConfig,
        store: BridgeStateStore,
        catalog: AgyWorkspaceCatalog,
        inspector: AgyTranscriptInspector,
        on_state_change: Any,
    ) -> None:
        self.cfg = cfg
        self.store = store
        self.catalog = catalog
        self.inspector = inspector
        self._on_state_change = on_state_change
        self.sessions: Dict[str, LiveAgySession] = {}
        self._answered_question_ts: Dict[str, float] = {}
        self._models_cache: Tuple[float, List[Dict[str, Any]]] = (0.0, list(FALLBACK_MODELS))
        self._account_cache: Tuple[float, Dict[str, Any]] = (0.0, {})
        saved_model = self.store.get_setting("current_model", self.cfg.default_model)
        self.current_model: str = saved_model or self.cfg.default_model
        self._last_broadcast_ts: float = 0.0
        self._trailing_broadcast_task: Optional[asyncio.Task[None]] = None

    def _notify_change(self, immediate: bool = False) -> None:
        now = time.time()
        if immediate or (now - self._last_broadcast_ts) >= 0.16:
            self._last_broadcast_ts = now
            if self._trailing_broadcast_task and not self._trailing_broadcast_task.done():
                self._trailing_broadcast_task.cancel()
            self._on_state_change()
            return
        if self._trailing_broadcast_task is None or self._trailing_broadcast_task.done():
            async def _delayed() -> None:
                await asyncio.sleep(0.18)
                self._last_broadcast_ts = time.time()
                self._on_state_change()

            self._trailing_broadcast_task = asyncio.create_task(_delayed())

    def resolve_model_slug(self, raw_model: Optional[str]) -> str:
        candidate = (raw_model or "").strip()
        if not candidate:
            return self.current_model
        models = self._models_cache[1] or FALLBACK_MODELS
        cand_lower = candidate.lower()
        cand_norm = re.sub(r"[\(\)\[\]·]+", " ", cand_lower)
        cand_norm = re.sub(r"\s+", " ", cand_norm).strip()
        for m in models:
            mid = str(m["id"])
            mname = str(m["name"])
            mname_norm = re.sub(r"[\(\)\[\]·]+", " ", mname.lower())
            mname_norm = re.sub(r"\s+", " ", mname_norm).strip()
            if cand_lower == mid.lower() or cand_lower == mname.lower() or cand_norm == mname_norm:
                return mid
        # Heuristic slug normalization (e.g. "Gemini 4 Carbon High" -> "gemini-4-carbon-high")
        slug_guess = re.sub(r"[^a-z0-9.]+", "-", cand_lower).strip("-")
        for m in models:
            if str(m["id"]).lower() == slug_guess:
                return str(m["id"])
        return candidate

    async def fetch_available_models(self, force_refresh: bool = False) -> Dict[str, Any]:
        now = time.time()
        if not force_refresh and self._models_cache[0] > 0 and (now - self._models_cache[0]) < 300.0:
            return {"ok": True, "currentModel": self.current_model, "models": self._models_cache[1]}

        parsed: List[Dict[str, Any]] = []
        try:
            proc = await asyncio.create_subprocess_exec(
                self.cfg.agy_bin,
                "models",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=self._child_env(),
            )
            out_b, _ = await asyncio.wait_for(proc.communicate(), timeout=12.0)
            if proc.returncode == 0:
                clean = ANSI_ESCAPE_RE.sub("", out_b.decode("utf-8", errors="replace"))
                for raw_line in clean.replace("\r", "\n").splitlines():
                    line = raw_line.strip()
                    if not line or "Fetching available models" in line:
                        continue
                    parts = re.split(r"\t+|\s{2,}", line, maxsplit=1)
                    if len(parts) == 2 and re.match(r"^[a-z0-9][a-z0-9._-]+$", parts[0]):
                        slug, label = parts[0].strip(), parts[1].strip()
                        effort_match = re.search(r"\((Low|Medium|High|XHigh|Max)\)\s*$", label, re.IGNORECASE)
                        effort = effort_match.group(1) if effort_match else None
                        badge = "3P" if ("claude" in slug or "gpt" in slug) else ("Swarm" if "orchestrator" in slug else "Ultra")
                        parsed.append({"id": slug, "name": label, "effort": effort, "badge": badge})
        except Exception:
            pass

        if parsed:
            self._models_cache = (now, parsed)
        elif self._models_cache[0] == 0:
            self._models_cache = (now, list(FALLBACK_MODELS))

        return {"ok": True, "currentModel": self.current_model, "models": self._models_cache[1]}

    def select_model(self, requested_model: str) -> Dict[str, Any]:
        slug = self.resolve_model_slug(requested_model)
        self.current_model = slug
        self.store.set_setting("current_model", slug)
        return {"ok": True, "currentModel": slug}

    async def fetch_account_status(self, force_refresh: bool = False) -> Dict[str, Any]:
        now = time.time()
        if not force_refresh and self._account_cache[0] > 0 and (now - self._account_cache[0]) < 90.0:
            return self._account_cache[1]

        email_str = ""
        auth_method = "Google OAuth"
        try:
            p_login = await asyncio.create_subprocess_exec(
                self.cfg.agy_bin,
                "login",
                "--status",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.STDOUT,
                env=self._child_env(),
            )
            login_b, _ = await asyncio.wait_for(p_login.communicate(), timeout=8.0)
            login_txt = ANSI_ESCAPE_RE.sub("", login_b.decode("utf-8", errors="replace")).strip()
            m = re.search(r"Signed in as\s+([^\s(]+)\s*(?:\(([^)]+)\))?", login_txt)
            if m:
                email_str = m.group(1).strip()
                if m.group(2):
                    auth_method = m.group(2).strip()
        except Exception:
            pass

        quota_groups: List[Dict[str, Any]] = []
        model_quotas: List[Dict[str, Any]] = []
        summary_desc = ""

        try:
            p_usage = await asyncio.create_subprocess_exec(
                self.cfg.agy_bin,
                "usage",
                "--json",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=self._child_env(),
            )
            usage_b, _ = await asyncio.wait_for(p_usage.communicate(), timeout=12.0)
            if p_usage.returncode == 0 and usage_b.strip():
                obj = json.loads(usage_b.decode("utf-8", errors="replace").splitlines()[-1])
                data = ((obj.get("command") or {}).get("data")) or {}
                summary_desc = str(data.get("description") or "")
                for idx, grp in enumerate(data.get("groups") or []):
                    if not isinstance(grp, dict):
                        continue
                    gname = str(grp.get("name") or f"Group {idx + 1}")
                    buckets_out: List[Dict[str, Any]] = []
                    min_frac = 1.0
                    primary_reset: Optional[str] = None
                    for b in grp.get("buckets") or []:
                        if not isinstance(b, dict):
                            continue
                        frac = float(b.get("remaining_fraction", 1.0))
                        pct = int(round(frac * 100))
                        rtime = b.get("reset_time")
                        if frac <= min_frac:
                            min_frac = frac
                            primary_reset = str(rtime) if rtime else primary_reset
                        buckets_out.append(
                            {
                                "id": str(b.get("id") or f"{idx}-{b.get('window', 'w')}"),
                                "name": str(b.get("name") or ""),
                                "displayName": str(b.get("name") or ""),
                                "window": str(b.get("window") or "weekly"),
                                "remainingFraction": frac,
                                "remainingPercent": pct,
                                "resetTime": str(rtime) if rtime else None,
                                "description": str(b.get("description") or ""),
                            }
                        )
                    quota_groups.append(
                        {
                            "id": re.sub(r"[^a-z0-9]+", "-", gname.lower()).strip("-"),
                            "name": gname,
                            "description": str(grp.get("description") or ""),
                            "buckets": buckets_out,
                        }
                    )
                    if "gemini" in gname.lower():
                        for mid, mlabel in (
                            ("carbon", "Gemini 4 Carbon"),
                            ("neon", "Gemini 4 Neon"),
                            ("hydrogen", "Gemini 4 Hydrogen"),
                        ):
                            model_quotas.append(
                                {
                                    "id": mid,
                                    "name": mlabel,
                                    "efforts": ["Low", "Medium", "High", "XHigh"],
                                    "remainingFraction": min_frac,
                                    "remainingPercent": int(round(min_frac * 100)),
                                    "resetTime": primary_reset,
                                    "tagTitle": "Ultra",
                                    "tagDescription": gname,
                                    "isRecommended": mid == "carbon",
                                }
                            )
                    elif "claude" in gname.lower():
                        model_quotas.append(
                            {
                                "id": "claude",
                                "name": "Claude Opus & Sonnet 5.5",
                                "efforts": ["Low", "Medium", "High"],
                                "remainingFraction": min_frac,
                                "remainingPercent": int(round(min_frac * 100)),
                                "resetTime": primary_reset,
                                "tagTitle": "3P",
                                "tagDescription": gname,
                                "isRecommended": False,
                            }
                        )
        except Exception:
            pass

        payload: Dict[str, Any] = {
            "ok": True,
            "account": {
                "name": email_str.split("@")[0] if email_str else self.cfg.host_name,
                "email": email_str,
                "planName": "Google AI Ultra (Headless CLI)",
                "teamsTier": "Ultra",
                "tierName": "Google AI Ultra",
                "tierDescription": f"Authenticated on {self.cfg.host_name} via {auth_method}",
                "features": ["stream-json", "subagents", "24x7-cloud"],
            },
            "modelQuotas": model_quotas,
            "quotaGroups": quota_groups,
            "quotaSummaryDescription": summary_desc,
            "fetchedAt": utc_now_iso(now),
        }
        self._account_cache = (now, payload)
        return payload

    def _child_env(self) -> Dict[str, str]:
        env = os.environ.copy()
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["NO_COLOR"] = "1"
        # Headless Linux systemd services lack SSH_CONNECTION; agy's composite_token_storage.go
        # enables ~/.gemini/antigravity-cli/antigravity-oauth-token-unified file storage when SSH_CONNECTION is set.
        env.setdefault("SSH_CONNECTION", "127.0.0.1 22 127.0.0.1 22")
        uid = os.getuid() if hasattr(os, "getuid") else 1000
        env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        if Path(f"/run/user/{uid}/bus").exists():
            env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")
        return env

    def _build_agy_cmd(self, model_slug: str, resume_chat_id: Optional[str] = None) -> List[str]:
        # CRITICAL: Never pass `-p` / `--print` alongside `--input-format stream-json` (drops stdin / consumes next flag).
        cmd = [
            self.cfg.agy_bin,
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
        ]
        if self.cfg.skip_permissions:
            cmd.append("--dangerously-skip-permissions")
        if model_slug:
            cmd.extend(["--model", model_slug])
        if resume_chat_id:
            cmd.extend(["--conversation", resume_chat_id])
        return cmd

    async def create_chat(
        self,
        project_id: str,
        text: str,
        model: Optional[str] = None,
    ) -> Dict[str, Any]:
        prompt = (text or "").strip()
        if not prompt:
            return {"ok": False, "error": "Prompt text must not be empty"}

        proj = self.catalog.resolve_project(project_id)
        cwd = proj.workspace_path if proj.workspace_path.is_dir() else Path.home()
        model_slug = self.resolve_model_slug(model)
        cmd = self._build_agy_cmd(model_slug=model_slug, resume_chat_id=None)

        try:
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=str(cwd),
                env=self._child_env(),
                start_new_session=True,
                limit=8 * 1024 * 1024,
            )
        except Exception as exc:
            return {"ok": False, "error": f"Failed to launch agy CLI: {exc}"}

        init_future: asyncio.Future[str] = asyncio.get_running_loop().create_future()
        now = time.time()
        temp_id = f"pending-{uuid.uuid4()}"
        title = summarize_title_from_prompt(prompt)

        session = LiveAgySession(
            chat_id=temp_id,
            project_id=proj.project_id,
            project_name=proj.name,
            workspace_path=cwd,
            model_slug=model_slug,
            title=title,
            phase="running",
            step_count=1,
            current_action="Starting agent...",
            action_icon="sparkles",
            started_at_ts=now,
            last_modified_ts=now,
            last_active_ts=now,
            proc=proc,
            turn_active=True,
            last_prompt=prompt,
            in_memory_messages=[{"role": "user", "text": prompt, "timestamp": utc_now_iso(now)}],
        )

        session.stderr_task = asyncio.create_task(self._drain_stderr(session, proc))
        session.reader_task = asyncio.create_task(self._read_stdout_stream(session, proc, init_future))

        # Write first user turn immediately over stdin
        try:
            assert proc.stdin is not None
            payload = json.dumps({"event": "user", "message": {"content": prompt}}, ensure_ascii=False) + "\n"
            proc.stdin.write(payload.encode("utf-8"))
            await proc.stdin.drain()
        except Exception as exc:
            await self._terminate_proc(proc)
            return {"ok": False, "error": f"Failed writing prompt to agy stdin: {exc}"}

        try:
            real_chat_id = await asyncio.wait_for(init_future, timeout=self.cfg.init_timeout_sec)
        except asyncio.TimeoutError:
            await self._terminate_proc(proc)
            err_tail = " ".join(session.stderr_tail[-3:]).strip()
            return {"ok": False, "error": f"agy CLI timed out waiting for init event. {err_tail}".strip()}
        except Exception as exc:
            await self._terminate_proc(proc)
            return {"ok": False, "error": str(exc)}

        self.store.upsert_local_conversation(
            chat_id=real_chat_id,
            title=session.title,
            project_id=session.project_id,
            project_name=session.project_name,
            workspace_path=str(session.workspace_path),
            model_slug=session.model_slug,
            step_count=session.step_count,
            started_at_ts=session.started_at_ts,
            last_modified_ts=session.last_modified_ts,
            last_prompt=prompt,
        )
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": real_chat_id, "text": prompt}

    async def send_message(
        self,
        chat_id: str,
        text: str,
        project_id: str = "",
        model: Optional[str] = None,
        force_send: Optional[bool] = None,
    ) -> Dict[str, Any]:
        prompt = (text or "").strip()
        if not prompt:
            return {"ok": False, "error": "Message text must not be empty"}

        # Auto-reopen Done & seen-completed state when sending a follow-up message (Lesson #25)
        self.store.set_chat_done(chat_id, False)
        self.store.clear_seen_completed(chat_id)

        requested_slug = self.resolve_model_slug(model) if model else None
        session = self.sessions.get(chat_id)
        now = time.time()

        if session is not None:
            session.agent_error = None
            if requested_slug and requested_slug != session.model_slug and not session.turn_active:
                # Close warm idle process so next turn spawns with the newly selected `--model`
                await self._close_warm_proc(session)
                session.model_slug = requested_slug

            if session.turn_active and session.proc is not None and session.proc.returncode is None:
                if force_send:
                    session.force_interrupt_prompt = prompt
                    if requested_slug:
                        session.model_slug = requested_slug
                    await self._interrupt_proc(session.proc)
                    self._notify_change(immediate=True)
                    return {"ok": True, "chatId": chat_id}
                else:
                    session.queued_messages.append({"text": prompt, "timestamp": utc_now_iso(now)})
                    session.last_modified_ts = now
                    self._notify_change(immediate=True)
                    return {"ok": True, "chatId": chat_id, "queued": True}

            # If warm idle process is still open, write straight to stdin
            if session.proc is not None and session.proc.returncode is None and session.proc.stdin is not None:
                return await self._write_turn_to_warm_session(session, prompt)

        # Otherwise resume via `--conversation <chat_id>`
        return await self._spawn_resumed_turn(
            chat_id=chat_id,
            prompt=prompt,
            project_id=project_id,
            model_slug=requested_slug,
        )

    async def _write_turn_to_warm_session(self, session: LiveAgySession, prompt: str) -> Dict[str, Any]:
        now = time.time()
        session.turn_active = True
        session.stop_requested = False
        session.phase = "running"
        session.current_action = "Thinking..."
        session.action_icon = "sparkles"
        session.live_thinking = ""
        session.live_tools = []
        session.pending_questions = []
        session.agent_error = None
        session.last_prompt = prompt
        session.last_modified_ts = now
        session.last_active_ts = now
        session.in_memory_messages.append({"role": "user", "text": prompt, "timestamp": utc_now_iso(now)})

        try:
            assert session.proc is not None and session.proc.stdin is not None
            line = json.dumps({"event": "user", "message": {"content": prompt}}, ensure_ascii=False) + "\n"
            session.proc.stdin.write(line.encode("utf-8"))
            await session.proc.stdin.drain()
        except Exception:
            await self._close_warm_proc(session)
            return await self._spawn_resumed_turn(
                chat_id=session.chat_id,
                prompt=prompt,
                project_id=session.project_id,
                model_slug=session.model_slug,
            )

        self.store.upsert_local_conversation(
            chat_id=session.chat_id,
            title=session.title,
            project_id=session.project_id,
            project_name=session.project_name,
            workspace_path=str(session.workspace_path),
            model_slug=session.model_slug,
            step_count=session.step_count,
            started_at_ts=session.started_at_ts,
            last_modified_ts=now,
            last_prompt=prompt,
        )
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": session.chat_id}

    async def _spawn_resumed_turn(
        self,
        chat_id: str,
        prompt: str,
        project_id: str = "",
        model_slug: Optional[str] = None,
    ) -> Dict[str, Any]:
        existing = self.sessions.get(chat_id)
        local_map = self.store.list_local_conversations()
        db_map = self.inspector.load_db_conversations()
        local_row = local_map.get(chat_id) or {}
        db_row = db_map.get(chat_id) or {}

        eff_pid = project_id or (existing.project_id if existing else "") or str(local_row.get("project_id") or db_row.get("project_id") or "")
        proj = self.catalog.resolve_project(eff_pid)

        cwd = proj.workspace_path
        if existing and existing.workspace_path.is_dir():
            cwd = existing.workspace_path
        elif local_row.get("workspace_path") and Path(str(local_row["workspace_path"])).is_dir():
            cwd = Path(str(local_row["workspace_path"]))
        elif db_row.get("workspace_uris"):
            mapped = self.catalog._remap_uri_to_local_path(str(db_row["workspace_uris"]).split(",")[0])
            if mapped and mapped.is_dir():
                cwd = mapped
        if not cwd.is_dir():
            cwd = Path.home()

        eff_model = model_slug or (existing.model_slug if existing else "") or str(local_row.get("model_slug") or self.current_model)
        title = (
            (existing.title if existing else "")
            or str(db_row.get("title") or local_row.get("title") or "")
            or summarize_title_from_prompt(prompt)
        )
        step_count = max(
            existing.step_count if existing else 1,
            int(db_row.get("step_count") or local_row.get("step_count") or 1),
        )

        cmd = self._build_agy_cmd(model_slug=eff_model, resume_chat_id=chat_id)
        try:
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=str(cwd),
                env=self._child_env(),
                start_new_session=True,
                limit=8 * 1024 * 1024,
            )
        except Exception as exc:
            return {"ok": False, "error": f"Failed to resume agy conversation: {exc}"}

        now = time.time()
        init_future: asyncio.Future[str] = asyncio.get_running_loop().create_future()
        if existing is None:
            session = LiveAgySession(
                chat_id=chat_id,
                project_id=proj.project_id,
                project_name=proj.name,
                workspace_path=cwd,
                model_slug=eff_model,
                title=title,
                step_count=step_count,
                started_at_ts=float(local_row.get("started_at_ts") or db_row.get("last_modified_ts") or now),
            )
            self.sessions[chat_id] = session
        else:
            session = existing
            session.model_slug = eff_model
            session.workspace_path = cwd

        session.proc = proc
        session.turn_active = True
        session.stop_requested = False
        session.phase = "running"
        session.current_action = "Resuming agent..."
        session.action_icon = "sparkles"
        session.live_thinking = ""
        session.live_tools = []
        session.pending_questions = []
        session.agent_error = None
        session.last_prompt = prompt
        session.last_modified_ts = now
        session.last_active_ts = now
        session.in_memory_messages.append({"role": "user", "text": prompt, "timestamp": utc_now_iso(now)})

        session.stderr_task = asyncio.create_task(self._drain_stderr(session, proc))
        session.reader_task = asyncio.create_task(self._read_stdout_stream(session, proc, init_future))

        try:
            assert proc.stdin is not None
            line = json.dumps({"event": "user", "message": {"content": prompt}}, ensure_ascii=False) + "\n"
            proc.stdin.write(line.encode("utf-8"))
            await proc.stdin.drain()
        except Exception as exc:
            await self._terminate_proc(proc)
            return {"ok": False, "error": f"Failed sending message to resumed agy session: {exc}"}

        self.store.upsert_local_conversation(
            chat_id=chat_id,
            title=session.title,
            project_id=session.project_id,
            project_name=session.project_name,
            workspace_path=str(session.workspace_path),
            model_slug=session.model_slug,
            step_count=session.step_count,
            started_at_ts=session.started_at_ts,
            last_modified_ts=now,
            last_prompt=prompt,
        )
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": chat_id}

    async def cancel_queued_message(self, chat_id: str, text: str = "") -> Dict[str, Any]:
        session = self.sessions.get(chat_id)
        if not session or not session.queued_messages:
            return {"ok": True, "chatId": chat_id}
        target = (text or "").strip()
        if target:
            for idx, item in enumerate(session.queued_messages):
                if item.get("text", "").strip() == target:
                    session.queued_messages.pop(idx)
                    break
            else:
                session.queued_messages.pop(0)
        else:
            session.queued_messages.pop(-1)
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": chat_id}

    async def send_queued_now(self, chat_id: str, project_id: str = "", text: str = "") -> Dict[str, Any]:
        session = self.sessions.get(chat_id)
        chosen = (text or "").strip()
        if session and session.queued_messages:
            if chosen:
                for idx, item in enumerate(session.queued_messages):
                    if item.get("text", "").strip() == chosen:
                        session.queued_messages.pop(idx)
                        break
            else:
                chosen = session.queued_messages.pop(0).get("text", "").strip()
        if not chosen:
            return {"ok": False, "error": "No queued message to flush"}
        return await self.send_message(chat_id=chat_id, text=chosen, project_id=project_id, force_send=True)

    async def answer_question(
        self,
        chat_id: str,
        project_id: str,
        answers: List[Dict[str, Any]],
        action: str = "submit",
        question_id: str = "",
    ) -> Dict[str, Any]:
        session = self.sessions.get(chat_id)
        questions = list(session.pending_questions) if session else []
        if not questions:
            inspected = self.inspector.read_transcript_stream(chat_id, limit=6)
            questions = inspected.get("pendingQuestions") or []

        if question_id:
            now = time.time()
            self._answered_question_ts = {
                k: ts for k, ts in self._answered_question_ts.items() if now - ts < ANSWERED_QUESTION_HOLD_SEC
            }
            refusal = question_refusal(
                question_id,
                str(questions[0].get("questionId") or "") if questions else "",
                just_answered=question_id in self._answered_question_ts,
            )
            if refusal:
                return refusal
            # Taken before the first await, so a second tap cannot slip in while this one is sent.
            self._answered_question_ts[question_id] = now

        if action == "skip":
            reply_text = "Skip the question and proceed with your recommended default."
        else:
            lines: List[str] = []
            for idx, ans in enumerate(answers):
                if ans.get("skip"):
                    lines.append(f"Question {idx + 1}: Skipped (use recommended default)")
                    continue
                opts: List[str] = []
                q_obj = questions[idx] if idx < len(questions) else {}
                q_options = q_obj.get("options") or []
                for opt_i in ans.get("optionIndices") or []:
                    if isinstance(opt_i, int) and 0 <= opt_i < len(q_options):
                        opts.append(str(q_options[opt_i]))
                    else:
                        opts.append(f"Option {opt_i + 1}")
                write_in = str(ans.get("writeIn") or "").strip()
                if write_in:
                    opts.append(write_in)
                if opts:
                    prefix = f"{q_obj.get('question')}: " if len(questions) > 1 and q_obj.get("question") else ""
                    lines.append(prefix + ", ".join(opts))
            reply_text = "\n".join(lines).strip() or "Yes, proceed."

        if session:
            session.pending_questions = []
        res = await self.send_message(chat_id=chat_id, text=reply_text, project_id=project_id, force_send=True)
        if question_id and not res.get("ok"):
            # Nothing reached the agent, so the person can answer the same question again.
            self._answered_question_ts.pop(question_id, None)
            if session and not session.pending_questions:
                session.pending_questions = questions
        return res

    async def stop_chat(self, chat_id: str) -> Dict[str, Any]:
        session = self.sessions.get(chat_id)
        if not session:
            return {"ok": True, "chatId": chat_id}
        session.stop_requested = True
        session.queued_messages.clear()
        if session.proc is not None and session.proc.returncode is None:
            await self._interrupt_proc(session.proc)
        session.turn_active = False
        session.phase = "idle"
        session.current_action = "Stopped"
        session.action_icon = "stop.circle"
        session.live_thinking = ""
        session.live_tools = []
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": chat_id}

    async def retry_chat(self, chat_id: str, project_id: str = "") -> Dict[str, Any]:
        session = self.sessions.get(chat_id)
        if session:
            session.agent_error = None
        local_row = self.store.list_local_conversations().get(chat_id) or {}
        inspected = self.inspector.read_transcript_stream(chat_id, limit=4)
        # If conversation failed on step 0 before any assistant message, re-send last_prompt; otherwise resume
        if inspected["all_messages_count"] == 0 and (session and session.last_prompt or local_row.get("last_prompt")):
            retry_prompt = (session.last_prompt if session else "") or str(local_row.get("last_prompt"))
        else:
            retry_prompt = "Continue from where you stopped."
        return await self.send_message(chat_id=chat_id, text=retry_prompt, project_id=project_id, force_send=True)

    async def _drain_stderr(self, session: LiveAgySession, proc: asyncio.subprocess.Process) -> None:
        if proc.stderr is None:
            return
        try:
            while True:
                line = await proc.stderr.readline()
                if not line:
                    break
                txt = ANSI_ESCAPE_RE.sub("", line.decode("utf-8", errors="replace")).strip()
                if txt:
                    session.stderr_tail.append(txt)
                    if len(session.stderr_tail) > 25:
                        session.stderr_tail = session.stderr_tail[-25:]
        except Exception:
            pass

    async def _read_stdout_stream(
        self,
        session: LiveAgySession,
        proc: asyncio.subprocess.Process,
        init_future: asyncio.Future[str],
    ) -> None:
        assert proc.stdout is not None
        response_chunks: List[str] = []
        try:
            while True:
                raw_line = await proc.stdout.readline()
                if not raw_line:
                    break
                line_str = raw_line.decode("utf-8", errors="replace").strip()
                if not line_str:
                    continue
                try:
                    ev = json.loads(line_str)
                except Exception:
                    continue
                if not isinstance(ev, dict):
                    continue

                ev_type = str(ev.get("event") or "")
                now = time.time()
                session.last_modified_ts = now
                session.last_active_ts = now

                if ev_type == "init":
                    cid = str(ev.get("conversation_id") or session.chat_id).strip()
                    if session.chat_id != cid:
                        self.sessions.pop(session.chat_id, None)
                        session.chat_id = cid
                    self.sessions[cid] = session
                    if not init_future.done():
                        init_future.set_result(cid)
                    self._notify_change(immediate=True)

                elif ev_type == "step_update":
                    su = ev.get("step_update") or {}
                    if not isinstance(su, dict):
                        continue
                    s_idx = int(su.get("step_index") or 0)
                    session.step_count = max(session.step_count, s_idx + 1)
                    st_type = str(su.get("step_type") or "")
                    state = str(su.get("state") or "")

                    sub_info = su.get("subagent_info")
                    if isinstance(sub_info, dict):
                        subs = sub_info.get("subagents") or []
                        session.active_subagents = len(subs) if isinstance(subs, list) else 0

                    if st_type == "tool":
                        tname = str(su.get("tool_name") or "")
                        tinfo = su.get("tool_info") if isinstance(su.get("tool_info"), dict) else {}
                        params = (tinfo.get("parameters") if isinstance(tinfo, dict) else None) or {}
                        act, icon = tool_action_presentation(tname, params if isinstance(params, dict) else {})
                        session.current_action = act
                        session.action_icon = icon
                        if state == "ACTIVE":
                            if act not in session.live_tools:
                                session.live_tools = (session.live_tools + [act])[-6:]
                        if tname in ("ask_question", "ask_permission"):
                            qs: List[Dict[str, Any]] = []
                            for idx, q in enumerate((params.get("questions") or []) if isinstance(params, dict) else []):
                                if isinstance(q, dict) and q.get("question"):
                                    qs.append(
                                        {
                                            "index": idx,
                                            "question": str(q["question"]),
                                            "isMultiSelect": bool(q.get("is_multi_select") or q.get("isMultiSelect")),
                                            "options": [str(o) for o in (q.get("options") or [])],
                                        }
                                    )
                            if not qs and tname == "ask_permission":
                                qs = [
                                    {
                                        "index": 0,
                                        "question": str(params.get("description") or "Approve requested tool action?"),
                                        "isMultiSelect": False,
                                        "options": ["Approve", "Deny"],
                                    }
                                ]
                            if qs:
                                session.pending_questions = attach_question_id(
                                    antigravity_question_id(session.chat_id, s_idx, qs), qs
                                )
                                session.phase = "waitingForUser"
                                self._notify_change(immediate=True)
                                continue

                    elif st_type == "agent_response":
                        delta = str(su.get("text_delta") or "")
                        if delta:
                            response_chunks.append(delta)
                            joined = "".join(response_chunks)
                            session.live_thinking = joined[-2400:]
                        session.current_action = "Composing response..."
                        session.action_icon = "sparkles"

                    self._notify_change(immediate=False)

                elif ev_type == "result":
                    res = ev.get("result") or {}
                    if not isinstance(res, dict):
                        res = {}
                    cid = str(res.get("conversation_id") or session.chat_id).strip()
                    if cid and session.chat_id != cid:
                        self.sessions.pop(session.chat_id, None)
                        session.chat_id = cid
                        self.sessions[cid] = session
                    if not init_future.done():
                        init_future.set_result(session.chat_id)

                    status = str(res.get("status") or "SUCCESS").upper()
                    final_resp = str(res.get("response") or "".join(response_chunks)).strip()
                    response_chunks.clear()
                    session.live_thinking = ""
                    session.live_tools = []
                    session.active_subagents = 0
                    session.turn_active = False

                    if final_resp:
                        session.in_memory_messages.append(
                            {"role": "assistant", "text": final_resp, "timestamp": utc_now_iso(now)}
                        )

                    self.store.upsert_local_conversation(
                        chat_id=session.chat_id,
                        title=session.title,
                        project_id=session.project_id,
                        project_name=session.project_name,
                        workspace_path=str(session.workspace_path),
                        model_slug=session.model_slug,
                        step_count=session.step_count,
                        started_at_ts=session.started_at_ts,
                        last_modified_ts=now,
                    )

                    if session.force_interrupt_prompt:
                        urgent = session.force_interrupt_prompt
                        session.force_interrupt_prompt = None
                        asyncio.create_task(
                            self._spawn_resumed_turn(
                                chat_id=session.chat_id,
                                prompt=urgent,
                                project_id=session.project_id,
                                model_slug=session.model_slug,
                            )
                        )
                        return

                    if session.stop_requested or status in ("CANCELED", "INTERRUPTED"):
                        session.phase = "idle"
                        session.current_action = "Stopped"
                        session.action_icon = "stop.circle"
                        self._notify_change(immediate=True)
                        continue

                    if status == "WAITING" or session.pending_questions:
                        session.phase = "waitingForUser"
                        session.current_action = "Waiting for reply"
                        session.action_icon = "questionmark.circle.fill"
                        self._notify_change(immediate=True)
                        continue

                    if status in ("ERROR", "INVALID"):
                        err_txt = str(res.get("error") or " ".join(session.stderr_tail[-2:]) or "Agent terminated due to error").strip()
                        session.agent_error = {
                            "title": "Agent terminated due to error",
                            "message": err_txt,
                            "stepIndex": session.step_count,
                            "timestamp": utc_now_iso(now),
                        }
                        session.phase = "waitingForUser"
                        session.current_action = "Agent terminated due to error"
                        session.action_icon = "exclamationmark.triangle.fill"
                        self._notify_change(immediate=True)
                        continue

                    # SUCCESS: Drain next queued message if any, else mark completed
                    if session.queued_messages:
                        next_item = session.queued_messages.pop(0)
                        next_prompt = str(next_item.get("text") or "").strip()
                        if next_prompt:
                            await self._write_turn_to_warm_session(session, next_prompt)
                            continue

                    session.phase = "completed"
                    session.current_action = "Response ready"
                    session.action_icon = "checkmark.circle.fill"
                    self._notify_change(immediate=True)
        except Exception as exc:
            if not init_future.done():
                init_future.set_exception(exc)
        finally:
            await proc.wait()
            if session.proc is proc:
                session.proc = None
            if not init_future.done():
                err_tail = " ".join(session.stderr_tail[-3:]).strip() or f"agy exited with code {proc.returncode}"
                init_future.set_exception(RuntimeError(err_tail))
            if session.force_interrupt_prompt:
                urgent = session.force_interrupt_prompt
                session.force_interrupt_prompt = None
                asyncio.create_task(
                    self._spawn_resumed_turn(
                        chat_id=session.chat_id,
                        prompt=urgent,
                        project_id=session.project_id,
                        model_slug=session.model_slug,
                    )
                )
            elif session.turn_active:
                session.turn_active = False
                if not session.stop_requested and proc.returncode not in (0, None):
                    err_txt = " ".join(session.stderr_tail[-3:]).strip() or f"agy process exited ({proc.returncode})"
                    session.agent_error = {
                        "title": "Agent terminated due to error",
                        "message": err_txt,
                        "stepIndex": session.step_count,
                        "timestamp": utc_now_iso(),
                    }
                    session.phase = "waitingForUser"
                    session.current_action = "Agent terminated due to error"
                    session.action_icon = "exclamationmark.triangle.fill"
                self._notify_change(immediate=True)

    async def _close_warm_proc(self, session: LiveAgySession) -> None:
        proc = session.proc
        if proc is None or proc.returncode is not None:
            return
        try:
            if proc.stdin is not None:
                proc.stdin.close()
            await asyncio.wait_for(proc.wait(), timeout=2.5)
        except Exception:
            await self._terminate_proc(proc)

    async def _interrupt_proc(self, proc: asyncio.subprocess.Process) -> None:
        if proc.returncode is not None:
            return
        try:
            proc.send_signal(signal.SIGINT)
            await asyncio.wait_for(proc.wait(), timeout=2.0)
            return
        except Exception:
            await self._terminate_proc(proc)

    async def _terminate_proc(self, proc: asyncio.subprocess.Process) -> None:
        if proc.returncode is not None:
            return
        try:
            proc.terminate()
            await asyncio.wait_for(proc.wait(), timeout=2.0)
        except Exception:
            try:
                proc.kill()
                await proc.wait()
            except Exception:
                pass

    async def reap_idle_warm_processes(self) -> None:
        now = time.time()
        for sess in list(self.sessions.values()):
            if (
                not sess.turn_active
                and sess.proc is not None
                and sess.proc.returncode is None
                and (now - sess.last_active_ts) >= self.cfg.idle_process_ttl_sec
            ):
                await self._close_warm_proc(sess)

    async def shutdown_all(self) -> None:
        for sess in list(self.sessions.values()):
            sess.stop_requested = True
            if sess.proc is not None and sess.proc.returncode is None:
                await self._close_warm_proc(sess)


# ---------------------------------------------------------------------------
# Headless Claude Code CLI (`stream-json` + `stdio` Control) Cloud Runtime
# ---------------------------------------------------------------------------

CLAUDE_FALLBACK_CATALOG_MODELS: List[Dict[str, Any]] = [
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
        "description": "Most capable for hardest and longest-running tasks",
        "supportsEffort": True,
        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
    },
    {
        "value": "opus[1m]",
        "displayName": "Opus (1M)",
        "description": "Opus with 1M context for complex tasks",
        "supportsEffort": True,
        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
    },
    {
        "value": "sonnet",
        "displayName": "Sonnet",
        "description": "Balanced and efficient for routine tasks",
        "supportsEffort": True,
        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"],
    },
    {
        "value": "haiku",
        "displayName": "Haiku",
        "description": "Fastest for quick answers",
        "supportsEffort": False,
        "supportedEffortLevels": [],
    },
]

CLAUDE_BUILTIN_COMMANDS: List[Dict[str, Any]] = [
    {
        "id": "cc_cmd:compact",
        "name": "compact",
        "description": "Compact conversation history to free context window.",
        "category": "command",
        "source": "builtin",
        "icon": "arrow.down.right.and.arrow.up.left",
    },
    {
        "id": "cc_cmd:review",
        "name": "review",
        "description": "Review recent code changes and git diff.",
        "category": "command",
        "source": "builtin",
        "icon": "magnifyingglass",
    },
    {
        "id": "cc_cmd:plan",
        "name": "plan",
        "description": "Draft an implementation plan before editing files.",
        "category": "command",
        "source": "builtin",
        "icon": "list.bullet.rectangle",
    },
    {
        "id": "cc_cmd:init",
        "name": "init",
        "description": "Initialize CLAUDE.md project instructions.",
        "category": "command",
        "source": "builtin",
        "icon": "doc.badge.plus",
    },
]


@dataclass
class PendingClaudeControl:
    request_id: str
    kind: str  # "permission" | "question" | "plan"
    tool_use_id: str
    tool_name: str
    tool_input: Dict[str, Any]
    raw_suggestions: List[Dict[str, Any]]
    pending_questions: List[Dict[str, Any]]
    summary_text: str

    def __post_init__(self) -> None:
        self.question_id = claude_question_id(self.request_id, self.tool_use_id)
        self.pending_questions = attach_question_id(self.question_id, self.pending_questions)


@dataclass
class LiveClaudeSession:
    chat_id: str  # "cc:<raw_session_id>"
    raw_session_id: str
    project_id: str
    project_name: str
    workspace_path: Path
    model_slug: str
    effort: str
    permission_mode: str
    title: str
    phase: str = "running"  # "running" | "waitingForUser" | "completed" | "idle"
    step_count: int = 1
    active_subagent_ids: Set[str] = field(default_factory=set)
    current_action: str = "Starting Claude Code..."
    action_icon: str = "chevron.left.forwardslash.chevron.right"
    started_at_ts: float = field(default_factory=time.time)
    last_modified_ts: float = field(default_factory=time.time)
    last_active_ts: float = field(default_factory=time.time)
    live_thinking: str = ""
    live_tools: List[str] = field(default_factory=list)
    streaming_assistant_text: str = ""
    queued_messages: List[Dict[str, Any]] = field(default_factory=list)
    pending_control: Optional[PendingClaudeControl] = None
    agent_error: Optional[Dict[str, Any]] = None
    in_memory_messages: List[Dict[str, Any]] = field(default_factory=list)
    proc: Optional[asyncio.subprocess.Process] = None
    reader_task: Optional[asyncio.Task[None]] = None
    stderr_task: Optional[asyncio.Task[None]] = None
    turn_active: bool = False
    req_counter: int = 0
    last_prompt: str = ""
    stderr_tail: List[str] = field(default_factory=list)
    forced_prompt: Optional[Dict[str, Any]] = None
    interrupt_requested: bool = False


class ClaudeCodeCloudManager:
    """Zero-dependency Python `asyncio` Claude Code (`stream-json` + `stdio`) runtime & transcript store."""

    CHAT_ID_PREFIX = "cc:"
    INLINE_IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp"}
    MAX_INLINE_IMAGE_BYTES = 5 * 1024 * 1024

    def __init__(
        self,
        cfg: BridgeConfig,
        store: BridgeStateStore,
        catalog: AgyWorkspaceCatalog,
        inspector: AgyTranscriptInspector,
        on_state_change: Any,
    ) -> None:
        self.cfg = cfg
        self.store = store
        self.catalog = catalog
        self.inspector = inspector
        self._on_state_change = on_state_change
        self.sessions: Dict[str, LiveClaudeSession] = {}
        self._catalog_cache: Tuple[float, List[Dict[str, Any]], List[Dict[str, Any]]] = (
            0.0,
            list(CLAUDE_FALLBACK_CATALOG_MODELS),
            list(CLAUDE_BUILTIN_COMMANDS),
        )
        self._disk_transcript_cache: Dict[str, Tuple[int, int, Optional[Dict[str, Any]]]] = {}
        self.default_engine: str = self.store.get_setting("default_engine", "antigravity") or "antigravity"
        self.selected_model: str = self.store.get_setting("claude_selected_model", "default") or "default"
        self.selected_effort: str = self.store.get_setting("claude_selected_effort", "high") or "high"
        default_perm = "bypassPermissions" if cfg.skip_permissions else "auto"
        self.permission_mode: str = self.store.get_setting("claude_permission_mode", default_perm) or default_perm
        self._last_broadcast_ts: float = 0.0
        self._trailing_broadcast_task: Optional[asyncio.Task[None]] = None

    @classmethod
    def is_claude_chat_id(cls, chat_id: str) -> bool:
        return (chat_id or "").strip().startswith(cls.CHAT_ID_PREFIX)

    @classmethod
    def make_chat_id(cls, raw_id: str) -> str:
        clean = (raw_id or "").strip()
        return clean if clean.startswith(cls.CHAT_ID_PREFIX) else f"{cls.CHAT_ID_PREFIX}{clean}"

    @classmethod
    def raw_session_id(cls, chat_id: str) -> str:
        clean = (chat_id or "").strip()
        return clean[len(cls.CHAT_ID_PREFIX) :] if clean.startswith(cls.CHAT_ID_PREFIX) else clean

    def resolve_claude_bin(self) -> str:
        if self.cfg.claude_bin and Path(self.cfg.claude_bin).is_file():
            return self.cfg.claude_bin
        candidates = [
            os.environ.get("CLAUDE_BIN", ""),
            os.environ.get("CLAUDE_PATH", ""),
            str(Path.home() / ".local" / "bin" / "claude"),
            shutil.which("claude") or "",
            "/usr/local/bin/claude",
            str(Path.home() / ".npm-global" / "bin" / "claude"),
            "/usr/bin/claude",
        ]
        found = next((c for c in candidates if c and Path(c).is_file()), "")
        if found:
            self.cfg.claude_bin = found
        return found

    def is_available(self) -> bool:
        return bool(self.resolve_claude_bin())

    def set_default_engine(self, raw_engine: str) -> str:
        clean = (raw_engine or "").strip().lower()
        target = "claude_code" if clean in ("claude_code", "claude", "claudecode") else "antigravity"
        self.default_engine = target
        self.store.set_setting("default_engine", target)
        self._notify_change(immediate=True)
        return target

    @staticmethod
    def canonical_effort(raw: Optional[str]) -> str:
        c = (raw or "").strip().lower()
        if c == "low":
            return "low"
        if c in ("med", "medium"):
            return "medium"
        if c in ("xhigh", "extra high", "extra"):
            return "xhigh"
        if c == "max":
            return "max"
        return "high"

    @staticmethod
    def display_effort(raw: str) -> str:
        m = {"low": "Low", "medium": "Medium", "high": "High", "xhigh": "XHigh", "max": "Max"}
        return m.get((raw or "").strip().lower(), (raw or "").capitalize())

    def format_current_model_label(self, catalog_models: Optional[List[Dict[str, Any]]] = None) -> str:
        cat = catalog_models or self._catalog_cache[1] or CLAUDE_FALLBACK_CATALOG_MODELS
        slug = (self.selected_model or "default").strip()
        matched = next(
            (
                m
                for m in cat
                if str(m.get("value", "")).lower() == slug.lower()
                or str(m.get("displayName", "")).lower() == slug.lower()
            ),
            None,
        )
        low_slug = str((matched or {}).get("value") or slug).lower()
        if low_slug in ("", "default") or "opus" in low_slug:
            base = "Opus 1M"
        elif "fable" in low_slug:
            base = "Fable"
        elif "sonnet" in low_slug:
            base = "Sonnet"
        elif "haiku" in low_slug:
            base = "Haiku"
        else:
            base = str(matched["displayName"]) if matched else slug
        sup_eff = bool(matched.get("supportsEffort", True)) if matched else (slug.lower() != "haiku")
        if sup_eff and self.selected_effort:
            return f"{base} ({self.display_effort(self.selected_effort)})"
        return base

    def parse_model_selection(self, spec: str) -> Tuple[str, Optional[str]]:
        working = (spec or "").strip()
        if not working:
            return ("default", None)
        parsed_eff: Optional[str] = None
        m_paren = re.search(r"\((Low|Med|Medium|High|XHigh|Extra High|Max)\)\s*$", working, re.IGNORECASE)
        if m_paren:
            parsed_eff = self.canonical_effort(m_paren.group(1))
            working = working[: m_paren.start()].strip()
        elif "·" in working:
            head, tail = working.rsplit("·", 1)
            if tail.strip().lower() in ("low", "med", "medium", "high", "xhigh", "extra high", "max"):
                parsed_eff = self.canonical_effort(tail)
                working = head.strip()
        else:
            m_space = re.search(r"\s+(Extra High|XHigh|Medium|Med|High|Low|Max)\s*$", working, re.IGNORECASE)
            if m_space:
                parsed_eff = self.canonical_effort(m_space.group(1))
                working = working[: m_space.start()].strip()

        cat = self._catalog_cache[1] or CLAUDE_FALLBACK_CATALOG_MODELS
        low = working.lower()
        for cm in cat:
            if str(cm.get("value", "")).lower() == low or str(cm.get("displayName", "")).lower() == low:
                return (str(cm["value"]), parsed_eff if cm.get("supportsEffort", True) else None)
        if "fable" in low:
            slug = next((str(c["value"]) for c in cat if "fable" in str(c["value"]).lower()), "claude-fable-5-1[1m]")
            return (slug, parsed_eff)
        if "opus" in low:
            slug = next((str(c["value"]) for c in cat if "opus" in str(c["value"]).lower()), "opus[1m]")
            return (slug, parsed_eff)
        if "sonnet" in low:
            slug = next((str(c["value"]) for c in cat if "sonnet" in str(c["value"]).lower()), "sonnet")
            return (slug, parsed_eff)
        if "haiku" in low:
            slug = next((str(c["value"]) for c in cat if "haiku" in str(c["value"]).lower()), "haiku")
            return (slug, None)
        if low == "default" or low.startswith("default "):
            return ("default", parsed_eff)
        return (working, parsed_eff)

    def _notify_change(self, immediate: bool = False) -> None:
        now = time.time()
        if immediate or (now - self._last_broadcast_ts) >= 0.16:
            self._last_broadcast_ts = now
            if self._trailing_broadcast_task and not self._trailing_broadcast_task.done():
                self._trailing_broadcast_task.cancel()
            self._on_state_change()
            return
        if self._trailing_broadcast_task is None or self._trailing_broadcast_task.done():
            async def _delayed() -> None:
                await asyncio.sleep(0.18)
                self._last_broadcast_ts = time.time()
                self._on_state_change()

            self._trailing_broadcast_task = asyncio.create_task(_delayed())

    def _child_env(self) -> Dict[str, str]:
        env = os.environ.copy()
        for k in ("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT"):
            env.pop(k, None)
        env["NO_COLOR"] = "1"
        extra_paths = [
            str(Path.home() / ".local" / "bin"),
            "/usr/local/bin",
            str(Path.home() / ".npm-global" / "bin"),
            "/usr/bin",
            "/bin",
        ]
        cur_paths = [p for p in env.get("PATH", "").split(":") if p]
        merged: List[str] = []
        for p in extra_paths + cur_paths:
            if p and p not in merged:
                merged.append(p)
        env["PATH"] = ":".join(merged)
        return env

    async def fetch_available_models(self, force_refresh: bool = False) -> Dict[str, Any]:
        now = time.time()
        if not force_refresh and self._catalog_cache[0] > 0 and (now - self._catalog_cache[0]) < 600.0:
            return self._build_models_payload(self._catalog_cache[1])

        claude_bin = self.resolve_claude_bin()
        probed_models: List[Dict[str, Any]] = []
        probed_cmds: List[Dict[str, Any]] = []
        if claude_bin:
            proc: Optional[asyncio.subprocess.Process] = None
            try:
                proc = await asyncio.create_subprocess_exec(
                    claude_bin,
                    "--output-format",
                    "stream-json",
                    "--verbose",
                    "--input-format",
                    "stream-json",
                    "--permission-prompt-tool",
                    "stdio",
                    "--permission-mode",
                    "dontAsk",
                    "--no-session-persistence",
                    "--tools",
                    "",
                    "--setting-sources",
                    "",
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    env=self._child_env(),
                    limit=4 * 1024 * 1024,
                )
                assert proc.stdin is not None and proc.stdout is not None
                init_req = json.dumps({"request_id": "probe_1", "type": "control_request", "request": {"subtype": "initialize"}}) + "\n"
                proc.stdin.write(init_req.encode("utf-8"))
                await proc.stdin.drain()
                deadline = time.time() + 7.5
                while time.time() < deadline:
                    line_b = await asyncio.wait_for(proc.stdout.readline(), timeout=max(0.5, deadline - time.time()))
                    if not line_b:
                        break
                    try:
                        obj = json.loads(line_b.decode("utf-8", errors="replace"))
                    except Exception:
                        continue
                    if obj.get("type") == "control_response":
                        payload = ((obj.get("response") or {}).get("response")) or {}
                        for rm in payload.get("models") or []:
                            if not isinstance(rm, dict):
                                continue
                            val = str(rm.get("value") or "").strip()
                            if not val:
                                continue
                            sup_eff = bool(rm.get("supportsEffort", False))
                            effs = rm.get("supportedEffortLevels") or (["low", "medium", "high", "xhigh", "max"] if sup_eff else [])
                            probed_models.append(
                                {
                                    "value": val,
                                    "displayName": str(rm.get("displayName") or val).strip(),
                                    "description": str(rm.get("description") or ""),
                                    "supportsEffort": sup_eff,
                                    "supportedEffortLevels": [str(e) for e in effs],
                                }
                            )
                        seen_c: Set[str] = set()
                        for rc in payload.get("commands") or []:
                            if not isinstance(rc, dict):
                                continue
                            cname = str(rc.get("name") or "").strip().strip("/")
                            if not cname or cname in seen_c:
                                continue
                            seen_c.add(cname)
                            is_mcp = cname.startswith("mcp__")
                            is_builtin = bool(rc.get("builtin"))
                            probed_cmds.append(
                                {
                                    "id": f"cc_cmd:{cname}",
                                    "name": cname,
                                    "description": str(rc.get("description") or ""),
                                    "category": "command" if is_builtin else "skill",
                                    "source": "mcp" if is_mcp else ("builtin" if is_builtin else "skill"),
                                    "icon": "puzzlepiece.extension" if is_mcp else ("command" if is_builtin else "sparkles"),
                                }
                            )
                        break
            except Exception:
                pass
            finally:
                if proc is not None and proc.returncode is None:
                    try:
                        proc.terminate()
                        await asyncio.wait_for(proc.wait(), timeout=1.5)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass

        final_models = probed_models or self._catalog_cache[1] or list(CLAUDE_FALLBACK_CATALOG_MODELS)
        final_cmds = probed_cmds or self._catalog_cache[2] or list(CLAUDE_BUILTIN_COMMANDS)
        self._catalog_cache = (now, final_models, final_cmds)
        return self._build_models_payload(final_models)

    def _build_models_payload(self, cat_models: List[Dict[str, Any]]) -> Dict[str, Any]:
        options: List[Dict[str, Any]] = []
        for m in cat_models:
            effs = m.get("supportedEffortLevels") or []
            if m.get("supportsEffort") and effs:
                for eff in effs:
                    disp = self.display_effort(str(eff))
                    options.append(
                        {
                            "id": f"{m['value']} ({disp})",
                            "name": m["displayName"],
                            "effort": disp,
                            "badge": "Claude",
                        }
                    )
            else:
                options.append(
                    {
                        "id": str(m["value"]),
                        "name": str(m["displayName"]),
                        "badge": "Claude",
                    }
                )
        return {
            "ok": self.is_available() or bool(options),
            "available": self.is_available(),
            "currentModel": self.format_current_model_label(cat_models),
            "permissionMode": self.permission_mode,
            "models": options,
        }

    async def select_model(self, spec: str, permission_mode: Optional[str] = None) -> Dict[str, Any]:
        slug, eff = self.parse_model_selection(spec)
        self.selected_model = slug
        self.store.set_setting("claude_selected_model", slug)
        if eff:
            self.selected_effort = eff
            self.store.set_setting("claude_selected_effort", eff)
        if permission_mode and permission_mode.strip():
            self.permission_mode = permission_mode.strip()
            self.store.set_setting("claude_permission_mode", self.permission_mode)

        for sess in list(self.sessions.values()):
            if sess.proc is not None and sess.proc.returncode is None and sess.proc.stdin is not None:
                if sess.model_slug != self.selected_model:
                    sess.model_slug = self.selected_model
                    await self._send_control_request(
                        sess,
                        {"subtype": "set_model", "model": None if self.selected_model == "default" else self.selected_model},
                    )
                if permission_mode and sess.permission_mode != self.permission_mode:
                    sess.permission_mode = self.permission_mode
                    await self._send_control_request(
                        sess,
                        {"subtype": "set_permission_mode", "mode": self.permission_mode},
                    )

        self._notify_change(immediate=True)
        return {
            "ok": True,
            "engine": "claude_code",
            "currentModel": self.format_current_model_label(),
            "permissionMode": self.permission_mode,
        }

    def discover_slash_commands(self, project_id: Optional[str] = None) -> List[Dict[str, Any]]:
        out: List[Dict[str, Any]] = []
        seen: Set[str] = set()
        for cmd in (self._catalog_cache[2] or CLAUDE_BUILTIN_COMMANDS):
            name = str(cmd.get("name") or "").strip()
            if name and name not in seen:
                seen.add(name)
                out.append(dict(cmd))

        roots: List[Tuple[Path, str]] = [(self.cfg.claude_dir, "user")]
        if project_id:
            proj = self.catalog.resolve_project(project_id)
            if proj.workspace_path.is_dir():
                roots.insert(0, (proj.workspace_path / ".claude", "project"))

        for root_dir, src in roots:
            cmd_dir = root_dir / "commands"
            if cmd_dir.is_dir():
                for md in sorted(cmd_dir.glob("*.md")):
                    name = md.stem.strip()
                    if name and name not in seen:
                        seen.add(name)
                        out.append(
                            {
                                "id": f"cc_cmd:{name}",
                                "name": name,
                                "description": f"Claude {src} command ({name})",
                                "category": "command",
                                "source": src,
                                "icon": "terminal",
                            }
                        )
            skills_dir = root_dir / "skills"
            if skills_dir.is_dir():
                for sk_md in sorted(skills_dir.glob("*/SKILL.md")):
                    name = sk_md.parent.name.strip()
                    if name and name not in seen:
                        seen.add(name)
                        out.append(
                            {
                                "id": f"cc_cmd:{name}",
                                "name": name,
                                "description": f"Claude {src} skill ({name})",
                                "category": "skill",
                                "source": src,
                                "icon": "sparkles",
                            }
                        )
        return out

    # -----------------------------------------------------------------------
    # `~/.claude/projects/*/*.jsonl` O(1) Cached Transcript Discovery & Reader
    # -----------------------------------------------------------------------

    @staticmethod
    def _extract_user_text(msg_obj: Any) -> str:
        if not isinstance(msg_obj, dict):
            return ""
        content = msg_obj.get("content")
        if isinstance(content, str):
            txt = content.strip()
        elif isinstance(content, list):
            # Per block, so a photo caption survives the `[Image: ...]` note sitting next to it.
            parts = [
                str(b.get("text") or "").strip()
                for b in content
                if isinstance(b, dict) and b.get("type") == "text" and b.get("text")
            ]
            txt = "\n".join(p for p in parts if p and not p.startswith(SYNTHETIC_USER_PREFIXES)).strip()
        else:
            txt = ""
        if not txt or txt.startswith(SYNTHETIC_USER_PREFIXES):
            return ""
        return clean_user_prompt_text(txt)

    @staticmethod
    def _extract_assistant_text(msg_obj: Any) -> str:
        if not isinstance(msg_obj, dict):
            return ""
        content = msg_obj.get("content")
        if isinstance(content, str):
            return content.strip()
        if isinstance(content, list):
            parts = [
                str(b.get("text") or "").strip()
                for b in content
                if isinstance(b, dict) and b.get("type") == "text" and b.get("text")
            ]
            return "\n\n".join(p for p in parts if p).strip()
        return ""

    @staticmethod
    def _is_working_note(msg_obj: Any) -> bool:
        """True when an assistant record is commentary on the way to a tool call, not the reply.

        Twin of `AGYAssistantTurn.isWorkingNote` in the macOS HUD.
        """
        if not isinstance(msg_obj, dict):
            return False
        if msg_obj.get("stop_reason") == "tool_use":
            return True
        content = msg_obj.get("content")
        return isinstance(content, list) and any(
            isinstance(b, dict) and str(b.get("type") or "").endswith("tool_use") for b in content
        )

    @staticmethod
    def _streaming_looks_like_note(text: str) -> bool:
        t = text.strip()
        if len(t) > 320 or "\n\n" in t:
            return False
        return not t.startswith(("#", ">", "- ", "* ", "|", "```", "**"))

    @staticmethod
    def _append_assistant_segment(
        messages: List[Dict[str, Any]], text: str, timestamp: str, is_note: bool
    ) -> Dict[str, Any]:
        """Adds one assistant text block, keeping working notes apart from the reply.

        `text` stays the whole bubble for clients that predate the split; `notes` and `answer`
        appear only on turns that have notes. Work resumed after a reply opens a new bubble.
        """
        last = messages[-1] if messages and messages[-1]["role"] == "assistant" else None
        if last is not None:
            notes = last.get("notes") or []
            answer = last.get("answer", "") if notes else last["text"]
            if is_note and answer:
                last = None
        if last is None:
            last = {"role": "assistant", "text": "", "timestamp": timestamp}
            messages.append(last)
            notes, answer = [], ""
        if is_note:
            if not notes or notes[-1]["text"] != text:
                notes = notes + [{"text": text, "timestamp": timestamp}]
        elif not answer:
            answer = text
        elif answer != text:
            answer = f"{answer}\n\n{text}"
        last["text"] = "\n\n".join([n["text"] for n in notes] + ([answer] if answer else []))
        last["timestamp"] = timestamp
        if notes:
            last["notes"] = notes
            last["answer"] = answer
        return last

    def _extract_callouts(self, text: str) -> Tuple[str, str]:
        if not text:
            return "", ""
        summary_text = ""
        action_text = ""
        first_substantive = ""
        for line in text.splitlines():
            s = line.strip()
            if not s or s.startswith("```") or s.startswith("#"):
                continue
            s_un = re.sub(r"^>\s*", "", s).strip()
            s_un = re.sub(r"^[-*•]\s+", "", s_un).strip()
            m_tldr = re.match(r"^(?:\*\*)?TL;DR:?(?:\*\*)?:?\s*(.+)$", s_un, re.IGNORECASE)
            if m_tldr and not summary_text:
                summary_text = self.inspector._clean_outcome_line(m_tldr.group(1))
                continue
            m_act = re.match(r"^(?:\*\*)?(?:От тебя|Action(?:\s+needed)?):?(?:\*\*)?:?\s*(.+)$", s_un, re.IGNORECASE)
            if m_act and not action_text:
                action_text = self.inspector._clean_outcome_line(m_act.group(1))
                continue
            if not first_substantive and len(s_un) >= 12:
                first_substantive = self.inspector._clean_outcome_line(s_un)
        if not summary_text and first_substantive:
            summary_text = first_substantive[:220]
        return summary_text, action_text

    def _parse_transcript_summary(self, path: Path, mtime_ns: int, size: int) -> Optional[Dict[str, Any]]:
        raw_sid = path.stem
        if not raw_sid or raw_sid.startswith("agent-"):
            return None
        key = str(path)
        cached = self._disk_transcript_cache.get(key)
        if cached is not None and cached[0] == mtime_ns and cached[1] == size:
            return cached[2]

        custom_title = ""
        ai_title = ""
        first_user_title = ""
        fallback_att_title = ""
        cwd = ""
        is_auto = ("claude-sidecars" in path.parent.name) or ("scheduled-tasks" in path.parent.name)
        classified_opening = False
        started_ts = 0.0
        step_count = 0
        last_assistant_txt = ""
        has_user_turn = False
        # Turn-in-flight tracking: a turn stays open while records keep landing after the newest
        # assistant reply, which is the only running signal a session this bridge never spawned has.
        last_record_ts = 0.0
        last_reply_ts = 0.0
        last_prompt_ts = 0.0
        last_interrupt_ts = 0.0
        last_tool_name = ""

        def _is_placeholder_att_title(txt: str) -> bool:
            low = txt.strip().lower()
            return (
                low in ("inspect the attached file.", "inspect the attached file", "inspect attached file")
                or (low.startswith("[") and "image" in low and low.endswith("attached]"))
            )

        def _looks_agent_launched(obj: Dict[str, Any], clean_txt: str) -> bool:
            origin = obj.get("origin")
            if isinstance(origin, dict):
                kind = str(origin.get("kind") or "")
                if kind == "human":
                    return False
                if (
                    kind == "task-notification"
                    or str(origin.get("subkind") or "") == "scheduled-trigger"
                    or str(origin.get("fireReason") or "") == "scheduled"
                ):
                    return True
            psrc = str(obj.get("promptSource") or "")
            if psrc == "system":
                return True
            ep = str(obj.get("entrypoint") or "")
            if psrc != "sdk" and not ep.startswith("sdk-"):
                return False
            trimmed = clean_txt.strip()
            head = trimmed[:450]
            if (
                head.startswith("[Automated")
                or head.startswith("<automation")
                or head.startswith("<scheduled-task")
                or "waiting_external deferred follow-up" in head
                or "sidecar_precheck_gate" in head
                or re.search(r"(^|\n)\s*Task ID:\s*[0-9a-fA-F-]{8,}", head)
            ):
                return True
            if len(trimmed) < 120:
                return False
            return bool(
                re.match(
                    r"^You (run|are|write|report|execute|handle|operate|monitor|act|serve|manage|review|check|audit|triage|prepare|produce|draft|maintain|own|work)\b",
                    head,
                )
            )

        try:
            with path.open("rb") as fh:
                head_bytes = fh.read(min(size, 65536))
                # Photo-first messages embed a 200KB..1.5MB base64 JPEG on the opening `user` JSONL line.
                if size > 65536 and b'"type":"user"' in head_bytes and head_bytes.count(b"\n") < 4:
                    extra = fh.read(min(size, 2_097_152) - len(head_bytes))
                    last_nl = extra.rfind(b"\n")
                    head_bytes += extra[: last_nl + 1] if (last_nl >= 0 and len(head_bytes) + len(extra) < size) else extra
                tail_bytes = b""
                if size > len(head_bytes):
                    fh.seek(max(0, size - 49152))
                    tail_bytes = fh.read(49152)
                    nl = tail_bytes.find(b"\n")
                    if nl >= 0:
                        tail_bytes = tail_bytes[nl + 1 :]
        except OSError:
            return None

        for raw_line in head_bytes.splitlines():
            if not raw_line.strip():
                continue
            try:
                obj = json.loads(raw_line.decode("utf-8", errors="replace"))
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            if not cwd and isinstance(obj.get("cwd"), str) and obj["cwd"]:
                cwd = obj["cwd"]
                if "claude-sidecars" in cwd or "/sidecars/" in cwd or "scheduled-tasks" in cwd:
                    is_auto = True
            rec_ts = parse_iso_timestamp(obj["timestamp"]) if isinstance(obj.get("timestamp"), str) else 0.0
            if started_ts <= 0 and rec_ts > 0:
                started_ts = rec_ts
            last_record_ts = max(last_record_ts, rec_ts)
            t = str(obj.get("type") or "")
            if t == "custom-title" and isinstance(obj.get("customTitle"), str) and obj["customTitle"].strip():
                custom_title = obj["customTitle"].strip()
            elif t == "ai-title" and isinstance(obj.get("aiTitle"), str) and obj["aiTitle"].strip():
                ai_title = obj["aiTitle"].strip()
            elif t == "user":
                msg = obj.get("message")
                # Only the record that opens the session names its spawner. A background shell
                # finishing reports back as a `task-notification` user turn mid-conversation, so
                # reading any such record as proof of an automation retagged live human chats and
                # dropped them out of the phone's Recent feed.
                opens_session = not obj.get("parentUuid")
                if opens_session:
                    if str(obj.get("promptSource") or "") == "system":
                        is_auto = True
                    origin = obj.get("origin")
                    if isinstance(origin, dict) and (
                        origin.get("kind") == "task-notification"
                        or origin.get("subkind") == "scheduled-trigger"
                        or origin.get("fireReason") == "scheduled"
                    ):
                        is_auto = True
                if opens_session and isinstance(msg, dict):
                    mc = msg.get("content")
                    if isinstance(mc, str) and "<scheduled-task " in mc:
                        is_auto = True
                    elif isinstance(mc, list) and any(
                        isinstance(b, dict) and "<scheduled-task " in str(b.get("text") or "") for b in mc
                    ):
                        is_auto = True
                # Every user record reopens the turn, the person's and the harness's alike: a Stop
                # hook that sends the answer back for another pass is still work in progress.
                last_prompt_ts = max(last_prompt_ts, rec_ts)
                raw_content = msg.get("content") if isinstance(msg, dict) else None
                if isinstance(raw_content, str) and raw_content.startswith("[Request interrupted by user"):
                    last_interrupt_ts = max(last_interrupt_ts, rec_ts)
                u_txt = "" if is_harness_authored_user_record(obj) else self._extract_user_text(msg)
                if not u_txt and opens_session:
                    # A machine opened this one (scheduled run, task notification). It is still a real
                    # session, it just has no human bubble to take its title from.
                    has_user_turn = True
                if u_txt:
                    has_user_turn = True
                    step_count += 1
                    cand_title = summarize_title_from_prompt(u_txt)
                    if not first_user_title:
                        if _is_placeholder_att_title(cand_title):
                            if not fallback_att_title:
                                fallback_att_title = cand_title
                        else:
                            first_user_title = cand_title
                    if not classified_opening and not obj.get("isMeta"):
                        classified_opening = True
                        if raw_sid not in self.sessions and _looks_agent_launched(obj, u_txt):
                            is_auto = True
            elif t == "assistant":
                step_count += 1
                a_msg = obj.get("message")
                a_txt = self._extract_assistant_text(a_msg)
                if a_txt:
                    last_assistant_txt = a_txt
                    last_reply_ts = max(last_reply_ts, rec_ts)
                if isinstance(a_msg, dict) and isinstance(a_msg.get("content"), list):
                    for b in a_msg["content"]:
                        if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name"):
                            last_tool_name = str(b["name"])

        for raw_line in tail_bytes.splitlines():
            if not raw_line.strip():
                continue
            try:
                obj = json.loads(raw_line.decode("utf-8", errors="replace"))
            except Exception:
                continue
            if not isinstance(obj, dict):
                continue
            rec_ts = parse_iso_timestamp(obj["timestamp"]) if isinstance(obj.get("timestamp"), str) else 0.0
            last_record_ts = max(last_record_ts, rec_ts)
            t = str(obj.get("type") or "")
            if t == "custom-title" and isinstance(obj.get("customTitle"), str) and obj["customTitle"].strip():
                custom_title = obj["customTitle"].strip()
            elif t == "user":
                last_prompt_ts = max(last_prompt_ts, rec_ts)
                u_msg = obj.get("message")
                raw_content = u_msg.get("content") if isinstance(u_msg, dict) else None
                if isinstance(raw_content, str) and raw_content.startswith("[Request interrupted by user"):
                    last_interrupt_ts = max(last_interrupt_ts, rec_ts)
                if not is_harness_authored_user_record(obj) and self._extract_user_text(u_msg):
                    has_user_turn = True
                    step_count += 1
            elif t == "assistant":
                step_count += 1
                a_msg = obj.get("message")
                a_txt = self._extract_assistant_text(a_msg)
                if a_txt:
                    last_assistant_txt = a_txt
                    last_reply_ts = max(last_reply_ts, rec_ts)
                if isinstance(a_msg, dict) and isinstance(a_msg.get("content"), list):
                    for b in a_msg["content"]:
                        if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name"):
                            last_tool_name = str(b["name"])

        if not has_user_turn and not custom_title:
            self._disk_transcript_cache[key] = (mtime_ns, size, None)
            return None

        clean_ai_title = ai_title if (ai_title and not _is_placeholder_att_title(ai_title)) else ""
        mod_ts = mtime_ns / 1_000_000_000.0
        sum_txt, act_txt = self._extract_callouts(last_assistant_txt)

        # A turn is still open while the transcript records work past the newest reply: a prompt with
        # no answer yet, tool calls after the last paragraph, a Stop hook pushing the answer back for
        # another pass. When the newest record *is* that reply, or the person pressed stop, it is done.
        turn_open_ts = 0.0
        if last_record_ts > 0 and (last_record_ts - last_reply_ts) > 1.0:
            if (last_record_ts - last_interrupt_ts) > 1.0:
                turn_open_ts = last_prompt_ts or last_reply_ts or started_ts or last_record_ts
        parsed: Dict[str, Any] = {
            "chat_id": self.make_chat_id(raw_sid),
            "raw_session_id": raw_sid,
            "transcript_path": str(path),
            "title": custom_title or first_user_title or clean_ai_title or fallback_att_title or ai_title or "Claude Code session",
            "cwd": cwd,
            "is_automation": is_auto,
            "produced_visible_output": bool(last_assistant_txt.strip()),
            "step_count": max(step_count, 1),
            "started_at_ts": started_ts or mod_ts,
            "last_modified_ts": mod_ts,
            "summary_text": sum_txt,
            "action_needed_text": act_txt,
            "turn_open_ts": turn_open_ts,
            "current_action_hint": action_hint_for_claude_tool(last_tool_name) if turn_open_ts else "",
        }
        if len(self._disk_transcript_cache) > 2048:
            self._disk_transcript_cache.clear()
        self._disk_transcript_cache[key] = (mtime_ns, size, parsed)
        return parsed

    def load_disk_conversations(self) -> Dict[str, Dict[str, Any]]:
        projects_dir = self.cfg.claude_dir / "projects"
        out: Dict[str, Dict[str, Any]] = {}
        if not projects_dir.is_dir():
            return out
        try:
            for sub in projects_dir.iterdir():
                if not sub.is_dir():
                    continue
                for jf in sub.glob("*.jsonl"):
                    try:
                        st = jf.stat()
                    except OSError:
                        continue
                    if st.st_size <= 2:
                        continue
                    rec = self._parse_transcript_summary(jf, st.st_mtime_ns, st.st_size)
                    if rec:
                        cid = rec["chat_id"]
                        prev = out.get(cid)
                        if prev is None or rec["last_modified_ts"] > prev["last_modified_ts"]:
                            out[cid] = rec
        except OSError:
            pass
        return out

    def find_transcript_path(self, chat_id: str) -> Optional[Path]:
        raw_sid = self.raw_session_id(chat_id)
        projects_dir = self.cfg.claude_dir / "projects"
        if not projects_dir.is_dir():
            return None
        best: Optional[Tuple[int, Path]] = None
        try:
            for sub in projects_dir.iterdir():
                if not sub.is_dir():
                    continue
                cand = sub / f"{raw_sid}.jsonl"
                if cand.is_file():
                    st = cand.stat()
                    if best is None or st.st_mtime_ns > best[0]:
                        best = (st.st_mtime_ns, cand)
        except OSError:
            pass
        return best[1] if best else None

    def read_transcript_stream(self, chat_id: str, limit: int = 14) -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        t_path = self.find_transcript_path(cid)
        messages: List[Dict[str, Any]] = []
        disk_segments: Set[Tuple[str, str]] = set()
        if t_path and t_path.is_file():
            try:
                raw_lines = t_path.read_text(encoding="utf-8", errors="replace").splitlines()
                for line in raw_lines:
                    if not line.strip():
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    if not isinstance(obj, dict) or obj.get("parent_tool_use_id") is not None:
                        continue
                    t = str(obj.get("type") or "")
                    ts_str = str(obj.get("timestamp") or utc_now_iso())
                    if t == "user":
                        # Hook feedback, compaction continuations and skill preambles are the harness
                        # talking to the model. As a bubble they read as the user's own last message,
                        # which is what made a working chat look stalled on the phone.
                        if is_harness_authored_user_record(obj):
                            continue
                        u_txt = self._extract_user_text(obj.get("message"))
                        if u_txt:
                            messages.append({"role": "user", "text": u_txt, "timestamp": ts_str})
                    elif t == "assistant":
                        a_txt = self._extract_assistant_text(obj.get("message"))
                        if a_txt:
                            disk_segments.add(("assistant", a_txt))
                            self._append_assistant_segment(
                                messages, a_txt, ts_str, self._is_working_note(obj.get("message"))
                            )
            except OSError:
                pass

        sess = self.sessions.get(cid)
        if sess:
            # Compare block by block: a bubble joins several blocks, so matching whole bubbles
            # let every note already on disk come back as a second copy.
            existing_keys = {(m["role"], m["text"].strip()) for m in messages}
            existing_keys |= disk_segments
            for mem_m in sess.in_memory_messages:
                mem_txt = mem_m["text"].strip()
                k = (mem_m["role"], mem_txt)
                if k in existing_keys:
                    continue
                existing_keys.add(k)
                if mem_m["role"] == "assistant":
                    self._append_assistant_segment(
                        messages,
                        mem_txt,
                        mem_m["timestamp"],
                        sess.turn_active and self._streaming_looks_like_note(mem_txt),
                    )
                else:
                    messages.append(dict(mem_m))
            if sess.streaming_assistant_text.strip():
                live = self._append_assistant_segment(
                    messages,
                    sess.streaming_assistant_text,
                    utc_now_iso(sess.last_modified_ts),
                    self._streaming_looks_like_note(sess.streaming_assistant_text),
                )
                live["isStreaming"] = True

        messages = messages[-limit:]
        queued_msgs = (
            ([sess.forced_prompt] if (sess and sess.forced_prompt) else []) + list(sess.queued_messages)
            if sess
            else []
        )
        pending_qs = list(sess.pending_control.pending_questions) if (sess and sess.pending_control) else []
        cc_err: Optional[Dict[str, Any]] = (
            sess.agent_error if (sess and sess.agent_error and not sess.turn_active) else None
        )
        if cc_err is None:
            t_mtime = 0.0
            if t_path and t_path.is_file():
                try:
                    t_mtime = t_path.stat().st_mtime
                except OSError:
                    t_mtime = 0.0
            disk_meta = self.load_disk_conversations().get(cid) or {}
            is_working = bool(
                (sess and sess.turn_active)
                or disk_meta.get("transcript_turn_open")
            )
            cc_err = unanswered_idle_turn_error(
                is_running_now=is_working,
                has_pending_questions=bool(pending_qs),
                has_queued_messages=bool(queued_msgs),
                has_existing_error=False,
                last_message_role=messages[-1].get("role") if messages else None,
                last_message_timestamp=str(messages[-1].get("timestamp") or "") if messages else "",
                fallback_mtime_ts=t_mtime,
            )
        return {
            "messages": messages,
            "liveThinking": sess.live_thinking if sess else "",
            "liveTools": list(sess.live_tools) if sess else [],
            "queuedMessages": queued_msgs,
            "pendingQuestions": pending_qs,
            "agentError": cc_err,
        }

    def read_transcript_texts(
        self,
        chat_id: str,
        max_bytes: int = SEARCH_MAX_FILE_BYTES,
    ) -> Tuple[List[str], int, bool]:
        """Byte-capped plain-text view of a Claude Code JSONL transcript for `GET /api/search`.

        Returns `(message_texts, bytes_read, clipped)`. Reuses the same user/assistant
        extraction as `read_transcript_stream` but skips live session merging so it can
        run off the event loop.
        """
        t_path = self.find_transcript_path(self.make_chat_id(self.raw_session_id(chat_id)))
        if not t_path or not t_path.is_file():
            return [], 0, False
        try:
            size = t_path.stat().st_size
            with t_path.open("rb") as fh:
                raw = fh.read(max(0, min(size, max_bytes)))
        except OSError:
            return [], 0, False

        clipped = size > len(raw)
        if clipped:
            nl = raw.rfind(b"\n")
            raw = raw[: nl + 1] if nl >= 0 else b""

        texts: List[str] = []
        for raw_line in raw.splitlines():
            if not raw_line.strip():
                continue
            try:
                obj = json.loads(raw_line.decode("utf-8", errors="replace"))
            except Exception:
                continue
            if not isinstance(obj, dict) or obj.get("parent_tool_use_id") is not None:
                continue
            t = str(obj.get("type") or "")
            if t == "user":
                txt = self._extract_user_text(obj.get("message"))
            elif t == "assistant":
                txt = self._extract_assistant_text(obj.get("message"))
            else:
                continue
            if txt:
                texts.append(txt)
        return texts, len(raw), clipped

    # -----------------------------------------------------------------------
    # Live Subprocess Orchestration (`claude --input-format stream-json`)
    # -----------------------------------------------------------------------

    def _build_claude_cmd(self, session: LiveClaudeSession, is_resume: bool) -> List[str]:
        claude_bin = self.resolve_claude_bin()
        cmd = [
            claude_bin,
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--include-partial-messages",
            "--permission-prompt-tool",
            "stdio",
            "--setting-sources",
            "user,project,local",
        ]
        mode = session.permission_mode or ("bypassPermissions" if self.cfg.skip_permissions else "auto")
        cmd.extend(["--permission-mode", mode])
        if mode == "bypassPermissions":
            cmd.append("--allow-dangerously-skip-permissions")
        if session.model_slug and session.model_slug != "default":
            cmd.extend(["--model", session.model_slug])
        if session.effort and session.model_slug.lower() != "haiku":
            cmd.extend(["--effort", self.canonical_effort(session.effort)])
        if is_resume:
            cmd.extend(["--resume", session.raw_session_id])
        else:
            cmd.extend(["--session-id", session.raw_session_id])
        return cmd

    async def _write_json_line(self, session: LiveClaudeSession, payload: Dict[str, Any]) -> bool:
        if session.proc is None or session.proc.returncode is not None or session.proc.stdin is None:
            return False
        try:
            data = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
            session.proc.stdin.write(data)
            await session.proc.stdin.drain()
            return True
        except Exception:
            return False

    async def _send_control_request(self, session: LiveClaudeSession, req: Dict[str, Any]) -> bool:
        session.req_counter += 1
        return await self._write_json_line(
            session,
            {
                "request_id": f"agy_cloud_cc_{session.req_counter}",
                "type": "control_request",
                "request": req,
            },
        )

    async def _send_control_success(self, session: LiveClaudeSession, request_id: str, payload: Dict[str, Any]) -> bool:
        return await self._write_json_line(
            session,
            {
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": request_id,
                    "response": payload,
                },
            },
        )

    @classmethod
    def _build_message_content(cls, text: str, attachment_paths: Optional[List[str]] = None) -> Any:
        paths = [p for p in (attachment_paths or []) if p]
        if not paths:
            return text
        import base64

        blocks: List[Dict[str, Any]] = []
        file_refs: List[str] = []
        for raw_p in paths:
            p = Path(raw_p)
            ext = p.suffix.lower()
            if ext in cls.INLINE_IMAGE_EXTS and p.is_file():
                try:
                    raw_b = p.read_bytes()
                    if 0 < len(raw_b) <= cls.MAX_INLINE_IMAGE_BYTES:
                        mime = "image/jpeg" if ext in (".jpg", ".jpeg") else f"image/{ext.lstrip('.')}"
                        blocks.append(
                            {
                                "type": "image",
                                "source": {
                                    "type": "base64",
                                    "media_type": mime,
                                    "data": base64.b64encode(raw_b).decode("ascii"),
                                },
                            }
                        )
                        continue
                except OSError:
                    pass
            file_refs.append(f"Attached file: {raw_p}")

        combined = (text or "").strip()
        if file_refs:
            refs_txt = "\n".join(file_refs)
            combined = f"{combined}\n\n{refs_txt}".strip() if combined else refs_txt
        if combined:
            blocks.append({"type": "text", "text": combined})
        return blocks or text

    async def create_chat(
        self,
        project_id: str,
        text: str,
        model: Optional[str] = None,
        permission_mode: Optional[str] = None,
        attachment_paths: Optional[List[str]] = None,
    ) -> Dict[str, Any]:
        prompt = (text or "").strip()
        if not prompt:
            return {"ok": False, "error": "Prompt text must not be empty"}
        if not self.is_available():
            return {"ok": False, "error": "Claude Code CLI is not installed on this Cloud server"}

        proj = self.catalog.resolve_project(project_id)
        cwd = proj.workspace_path if proj.workspace_path.is_dir() else Path.home()

        model_slug = self.selected_model
        effort = self.selected_effort
        if model and model.strip():
            m_slug, m_eff = self.parse_model_selection(model)
            model_slug = m_slug
            if m_eff:
                effort = m_eff
        eff_perm = (permission_mode or "").strip() or self.permission_mode

        raw_sid = str(uuid.uuid4()).lower()
        chat_id = self.make_chat_id(raw_sid)
        now = time.time()
        title = summarize_title_from_prompt(prompt)

        session = LiveClaudeSession(
            chat_id=chat_id,
            raw_session_id=raw_sid,
            project_id=proj.project_id,
            project_name=proj.name,
            workspace_path=cwd,
            model_slug=model_slug,
            effort=effort,
            permission_mode=eff_perm,
            title=title,
            phase="running",
            step_count=1,
            current_action="Starting Claude Code...",
            started_at_ts=now,
            last_modified_ts=now,
            last_active_ts=now,
            turn_active=True,
            last_prompt=prompt,
            in_memory_messages=[{"role": "user", "text": prompt, "timestamp": utc_now_iso(now)}],
        )

        started_err = await self._launch_process(session, is_resume=False)
        if started_err:
            return {"ok": False, "error": started_err}

        self.sessions[chat_id] = session
        ok_write = await self._write_json_line(
            session,
            {
                "type": "user",
                "message": {
                    "role": "user",
                    "content": self._build_message_content(prompt, attachment_paths),
                },
            },
        )
        if not ok_write:
            await self._close_proc(session)
            self.sessions.pop(chat_id, None)
            return {"ok": False, "error": "Failed writing prompt to Claude Code stdin"}

        self.store.upsert_local_conversation(
            chat_id=chat_id,
            title=session.title,
            project_id=session.project_id,
            project_name=session.project_name,
            workspace_path=str(session.workspace_path),
            model_slug=session.model_slug,
            step_count=session.step_count,
            started_at_ts=session.started_at_ts,
            last_modified_ts=now,
            last_prompt=prompt,
        )
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": chat_id, "engine": "claude_code", "text": prompt}

    async def _launch_process(self, session: LiveClaudeSession, is_resume: bool) -> Optional[str]:
        cmd = self._build_claude_cmd(session, is_resume=is_resume)
        try:
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                cwd=str(session.workspace_path),
                env=self._child_env(),
                start_new_session=True,
                limit=8 * 1024 * 1024,
            )
        except Exception as exc:
            return f"Failed to launch Claude Code CLI: {exc}"

        session.proc = proc
        session.stderr_tail.clear()
        session.stderr_task = asyncio.create_task(self._drain_stderr(session, proc))
        session.reader_task = asyncio.create_task(self._read_stdout_stream(session, proc))
        await self._send_control_request(session, {"subtype": "initialize"})
        return None

    async def send_message(
        self,
        chat_id: str,
        text: str,
        project_id: str = "",
        model: Optional[str] = None,
        force_send: Optional[bool] = None,
        attachment_paths: Optional[List[str]] = None,
    ) -> Dict[str, Any]:
        prompt = (text or "").strip()
        if not prompt:
            return {"ok": False, "error": "Message text must not be empty"}
        if not self.is_available():
            return {"ok": False, "error": "Claude Code CLI is not installed on this Cloud server"}

        cid = self.make_chat_id(self.raw_session_id(chat_id))
        raw_sid = self.raw_session_id(cid)
        self.store.set_chat_done(cid, False)
        self.store.clear_seen_completed(cid)

        req_slug: Optional[str] = None
        req_eff: Optional[str] = None
        if model and model.strip():
            req_slug, req_eff = self.parse_model_selection(model)

        session = self.sessions.get(cid)
        now = time.time()

        if session is not None and session.proc is not None and session.proc.returncode is None:
            if req_slug and req_slug != session.model_slug:
                session.model_slug = req_slug
                await self._send_control_request(
                    session,
                    {"subtype": "set_model", "model": None if req_slug == "default" else req_slug},
                )
            if req_eff:
                session.effort = req_eff

            if session.turn_active:
                if force_send:
                    # The turn is still mid tool call. Hold this prompt until the aborted turn's
                    # `result` frame lands: a user frame written into the abort window is dropped.
                    held = {
                        "id": str(uuid.uuid4()),
                        "text": prompt,
                        "attachments": list(attachment_paths or []),
                        "timestamp": utc_now_iso(now),
                    }
                    session.forced_prompt = held
                    session.last_modified_ts = now
                    await self._interrupt_turn(session, keep_queue=True)
                    asyncio.create_task(self._forced_prompt_watchdog(session, str(held["id"])))
                    self._notify_change(immediate=True)
                    return {"ok": True, "chatId": cid, "engine": "claude_code", "interrupting": True}
                else:
                    session.queued_messages.append(
                        {
                            "id": str(uuid.uuid4()),
                            "text": prompt,
                            "attachments": list(attachment_paths or []),
                            "timestamp": utc_now_iso(now),
                        }
                    )
                    session.last_modified_ts = now
                    self._notify_change(immediate=True)
                    return {"ok": True, "chatId": cid, "engine": "claude_code", "queued": True}

            return await self._dispatch_user_turn(session, prompt, attachment_paths)

        # Resume from disk or local_conversations
        disk_map = self.load_disk_conversations()
        local_map = self.store.list_local_conversations()
        disk_row = disk_map.get(cid) or {}
        local_row = local_map.get(cid) or {}

        eff_pid = project_id or (session.project_id if session else "") or str(local_row.get("project_id") or "")
        proj = self.catalog.resolve_project(eff_pid)
        cwd = proj.workspace_path
        if session and session.workspace_path.is_dir():
            cwd = session.workspace_path
        elif disk_row.get("cwd") and Path(str(disk_row["cwd"])).is_dir():
            cwd = Path(str(disk_row["cwd"]))
        elif local_row.get("workspace_path") and Path(str(local_row["workspace_path"])).is_dir():
            cwd = Path(str(local_row["workspace_path"]))
        if not cwd.is_dir():
            cwd = Path.home()

        title = (
            (session.title if session else "")
            or str(disk_row.get("title") or local_row.get("title") or "")
            or summarize_title_from_prompt(prompt)
        )
        step_cnt = max(
            session.step_count if session else 1,
            int(disk_row.get("step_count") or local_row.get("step_count") or 1),
        )

        if session is None:
            session = LiveClaudeSession(
                chat_id=cid,
                raw_session_id=raw_sid,
                project_id=proj.project_id,
                project_name=proj.name,
                workspace_path=cwd,
                model_slug=req_slug or self.selected_model,
                effort=req_eff or self.selected_effort,
                permission_mode=self.permission_mode,
                title=title,
                step_count=step_cnt,
                started_at_ts=float(disk_row.get("started_at_ts") or local_row.get("started_at_ts") or now),
            )
            self.sessions[cid] = session
        else:
            session.workspace_path = cwd
            if req_slug:
                session.model_slug = req_slug
            if req_eff:
                session.effort = req_eff

        has_existing_transcript = bool(disk_row) or bool(self.find_transcript_path(cid))
        err = await self._launch_process(session, is_resume=has_existing_transcript)
        if err:
            return {"ok": False, "error": err}

        return await self._dispatch_user_turn(session, prompt, attachment_paths)

    async def _dispatch_user_turn(
        self,
        session: LiveClaudeSession,
        prompt: str,
        attachment_paths: Optional[List[str]] = None,
    ) -> Dict[str, Any]:
        now = time.time()
        session.turn_active = True
        session.phase = "running"
        session.current_action = "Thinking..."
        session.action_icon = "chevron.left.forwardslash.chevron.right"
        session.live_thinking = ""
        session.live_tools = []
        session.streaming_assistant_text = ""
        session.pending_control = None
        session.agent_error = None
        session.interrupt_requested = False
        session.last_prompt = prompt
        session.step_count += 1
        session.last_modified_ts = now
        session.last_active_ts = now
        session.in_memory_messages.append({"role": "user", "text": prompt, "timestamp": utc_now_iso(now)})
        if len(session.in_memory_messages) > 8:
            session.in_memory_messages = session.in_memory_messages[-8:]

        ok_w = await self._write_json_line(
            session,
            {
                "type": "user",
                "message": {
                    "role": "user",
                    "content": self._build_message_content(prompt, attachment_paths),
                },
            },
        )
        if not ok_w:
            await self._close_proc(session)
            return {"ok": False, "error": "Failed writing message to Claude Code session"}

        self.store.upsert_local_conversation(
            chat_id=session.chat_id,
            title=session.title,
            project_id=session.project_id,
            project_name=session.project_name,
            workspace_path=str(session.workspace_path),
            model_slug=session.model_slug,
            step_count=session.step_count,
            started_at_ts=session.started_at_ts,
            last_modified_ts=now,
            last_prompt=prompt,
        )
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": session.chat_id, "engine": "claude_code"}

    async def answer_question(
        self,
        chat_id: str,
        answers: List[Dict[str, Any]],
        action: str = "submit",
        question_id: str = "",
    ) -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        session = self.sessions.get(cid)
        pending_id = session.pending_control.question_id if (session and session.pending_control) else ""
        refusal = question_refusal(question_id, pending_id)
        if refusal:
            return refusal
        if not session or not session.pending_control:
            return {"ok": False, "error": "No pending permission or question in this Claude Code session"}

        pending = session.pending_control
        session.pending_control = None
        session.phase = "running"
        session.current_action = "Working..."
        session.last_active_ts = time.time()
        session.last_modified_ts = session.last_active_ts

        first_ans = answers[0] if answers else {}
        is_skip = (action or "").lower() == "skip" or bool(first_ans.get("skip"))

        if pending.kind == "question":
            if is_skip:
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "deny",
                        "message": "The user skipped this question. Continue with reasonable defaults.",
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_reject",
                    },
                )
            else:
                ans_map: Dict[str, str] = {}
                for idx, qd in enumerate(pending.pending_questions):
                    q_txt = str(qd.get("question") or f"Question {idx + 1}")
                    opts = [str(o) for o in (qd.get("options") or [])]
                    a_item = answers[idx] if idx < len(answers) else first_ans
                    picked: List[str] = []
                    for oi in (a_item.get("optionIndices") or []):
                        if isinstance(oi, int) and 0 <= oi < len(opts):
                            picked.append(opts[oi].split(" · ", 1)[0])
                    wi = str(a_item.get("writeIn") or "").strip()
                    if wi:
                        picked.append(wi)
                    if picked:
                        ans_map[q_txt] = ", ".join(picked)
                updated_in = dict(pending.tool_input)
                updated_in["answers"] = ans_map
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "allow",
                        "updatedInput": updated_in,
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_temporary",
                    },
                )
        elif pending.kind == "plan":
            wi = str(first_ans.get("writeIn") or "").strip()
            indices = first_ans.get("optionIndices") or []
            chosen = indices[0] if (indices and isinstance(indices[0], int)) else (0 if not wi else 2)
            if is_skip or chosen == 2 or (wi and not indices):
                msg = (
                    "The user did not approve the plan yet. Stay in plan mode and ask what should change."
                    if not wi
                    else f"The user requested changes to the plan: {wi}"
                )
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "deny",
                        "message": msg,
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_reject",
                    },
                )
            else:
                t_mode = "acceptEdits" if chosen == 1 else "auto"
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "allow",
                        "updatedInput": pending.tool_input,
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_temporary",
                        "updatedPermissions": [{"type": "setMode", "mode": t_mode, "destination": "session"}],
                    },
                )
        else:
            wi = str(first_ans.get("writeIn") or "").strip()
            indices = first_ans.get("optionIndices") or []
            total_opts = 1 + len(pending.raw_suggestions) + 1
            deny_idx = total_opts - 1
            chosen = indices[0] if (indices and isinstance(indices[0], int)) else (0 if not wi else deny_idx)
            if is_skip or chosen == deny_idx:
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "deny",
                        "message": wi or "The user denied this tool action.",
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_reject",
                    },
                )
            elif 1 <= chosen and (chosen - 1) < len(pending.raw_suggestions):
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "allow",
                        "updatedInput": pending.tool_input,
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_permanent",
                        "updatedPermissions": [pending.raw_suggestions[chosen - 1]],
                    },
                )
            else:
                await self._send_control_success(
                    session,
                    pending.request_id,
                    {
                        "behavior": "allow",
                        "updatedInput": pending.tool_input,
                        "toolUseID": pending.tool_use_id,
                        "decisionClassification": "user_temporary",
                    },
                )

        self._notify_change(immediate=True)
        return {"ok": True, "chatId": cid}

    async def _forced_prompt_watchdog(self, session: LiveClaudeSession, held_id: str, delay: float = 6.0) -> None:
        """An `interrupt` is normally answered with a terminal `result` frame in well under a second.

        If that frame never arrives, send the held prompt anyway instead of stranding it.
        """
        await asyncio.sleep(delay)
        held = session.forced_prompt
        if held is None or str(held.get("id") or "") != held_id:
            return
        if session.proc is None or session.proc.returncode is not None:
            return
        session.forced_prompt = None
        session.interrupt_requested = False
        await self._dispatch_user_turn(session, str(held.get("text") or ""), held.get("attachments"))

    async def _interrupt_turn(self, session: LiveClaudeSession, keep_queue: bool = False) -> None:
        pending = session.pending_control
        session.pending_control = None
        session.interrupt_requested = True
        if not keep_queue:
            session.queued_messages.clear()
            session.forced_prompt = None
        session.current_action = "Stopping..."
        if pending:
            await self._send_control_success(
                session,
                pending.request_id,
                {
                    "behavior": "deny",
                    "message": "Interrupted by user.",
                    "toolUseID": pending.tool_use_id,
                },
            )
        await self._send_control_request(session, {"subtype": "interrupt"})

    async def stop_chat(self, chat_id: str) -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        session = self.sessions.get(cid)
        if session and session.proc is not None and session.proc.returncode is None:
            await self._interrupt_turn(session, keep_queue=False)
            session.turn_active = False
            session.phase = "idle"
            self._notify_change(immediate=True)
        return {"ok": True, "chatId": cid}

    async def retry_chat(self, chat_id: str, project_id: str = "") -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        session = self.sessions.get(cid)
        prompt = (session.last_prompt if session else "") or "Continue and finish the task."
        return await self.send_message(chat_id=cid, text=prompt, project_id=project_id, force_send=True)

    async def cancel_queued_message(self, chat_id: str, text: str = "") -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        session = self.sessions.get(cid)
        if not session or not session.queued_messages:
            return {"ok": True, "chatId": cid}
        target = (text or "").strip()
        if target:
            for idx, q in enumerate(session.queued_messages):
                if str(q.get("text") or "").strip() == target:
                    session.queued_messages.pop(idx)
                    break
            else:
                session.queued_messages.pop(0)
        else:
            session.queued_messages.pop(-1)
        self._notify_change(immediate=True)
        return {"ok": True, "chatId": cid}

    async def send_queued_now(self, chat_id: str, project_id: str = "", text: str = "") -> Dict[str, Any]:
        cid = self.make_chat_id(self.raw_session_id(chat_id))
        session = self.sessions.get(cid)
        if not session or not session.queued_messages:
            return {"ok": False, "error": "No queued messages"}
        target = (text or "").strip()
        chosen_item = None
        for idx, q in enumerate(session.queued_messages):
            if not target or str(q.get("text") or "").strip() == target:
                chosen_item = session.queued_messages.pop(idx)
                break
        if chosen_item is None:
            chosen_item = session.queued_messages.pop(0)
        return await self.send_message(
            chat_id=cid,
            text=str(chosen_item.get("text") or ""),
            project_id=project_id,
            force_send=True,
            attachment_paths=chosen_item.get("attachments"),
        )

    @staticmethod
    def _human_tool_label(tool_name: str, tool_input: Optional[Dict[str, Any]], cwd: Path) -> str:
        inp = tool_input or {}

        def _rel(raw: Any) -> str:
            s = str(raw or "").strip()
            if not s:
                return ""
            cwd_s = str(cwd)
            if cwd_s and s.startswith(cwd_s + "/"):
                return s[len(cwd_s) + 1 :]
            return Path(s).name

        if tool_name == "Bash":
            desc = str(inp.get("description") or "").strip()
            if desc:
                return f"Bash: {desc[:64]}"
            cmd = str(inp.get("command") or "").strip().splitlines()
            return f"Bash: {cmd[0][:56]}" if cmd else "Running command"
        if tool_name == "Read":
            p = _rel(inp.get("file_path"))
            return f"Read {p}" if p else "Reading file"
        if tool_name in ("Edit", "MultiEdit"):
            p = _rel(inp.get("file_path"))
            return f"Edit {p}" if p else "Editing file"
        if tool_name == "Write":
            p = _rel(inp.get("file_path"))
            return f"Write {p}" if p else "Writing file"
        if tool_name in ("Grep", "Glob"):
            pat = str(inp.get("pattern") or "").strip()
            return f"{tool_name} {pat[:36]}" if pat else f"Running {tool_name}"
        if tool_name in ("Agent", "Task"):
            desc = str(inp.get("description") or "").strip()
            return f"Subagent: {desc[:48]}" if desc else "Running subagent"
        if tool_name.startswith("mcp__"):
            return ": ".join(tool_name[5:].split("__"))
        return tool_name or "Working..."

    @classmethod
    def _build_pending_control(cls, req_id: str, req: Dict[str, Any], cwd: Path) -> PendingClaudeControl:
        tool_name = str(req.get("tool_name") or "Tool")
        tool_use_id = str(req.get("tool_use_id") or req_id)
        inp = req.get("input") if isinstance(req.get("input"), dict) else {}

        if tool_name == "AskUserQuestion" and isinstance(inp.get("questions"), list) and inp["questions"]:
            pq_list: List[Dict[str, Any]] = []
            for idx, q in enumerate(inp["questions"]):
                if not isinstance(q, dict):
                    continue
                opts: List[str] = []
                for o in (q.get("options") or []):
                    if isinstance(o, dict) and str(o.get("label") or "").strip():
                        lbl = str(o["label"]).strip()
                        desc = str(o.get("description") or "").strip()
                        opts.append(f"{lbl} · {desc}" if desc else lbl)
                pq_list.append(
                    {
                        "index": idx,
                        "question": str(q.get("question") or "Question"),
                        "isMultiSelect": bool(q.get("multiSelect")),
                        "options": opts,
                    }
                )
            first_q = str(pq_list[0]["question"]) if pq_list else "Question from Claude Code"
            return PendingClaudeControl(req_id, "question", tool_use_id, tool_name, inp, [], pq_list, first_q)

        if tool_name == "ExitPlanMode":
            plan_txt = str(inp.get("plan") or "").strip()
            preview = (
                "Claude Code finished drafting a plan. Approve to start execution?"
                if not plan_txt
                else f"Approve plan?\n\n{plan_txt[:900]}"
            )
            pq = {
                "index": 0,
                "question": preview,
                "isMultiSelect": False,
                "options": [
                    "Approve plan (Auto mode)",
                    "Approve plan (Accept file edits)",
                    "Request changes",
                ],
            }
            return PendingClaudeControl(req_id, "plan", tool_use_id, tool_name, inp, [], [pq], "Plan ready for approval")

        summary = cls._human_tool_label(tool_name, inp, cwd)
        reason = str(req.get("decision_reason") or "").strip()
        raw_suggs = [s for s in (req.get("permission_suggestions") or []) if isinstance(s, dict)][:3]
        sugg_labels = [f"Always allow ({s.get('type', 'rule')})" for s in raw_suggs]
        options = ["Allow once"] + sugg_labels + ["Deny"]
        q_prompt = f"Allow Claude Code to run {summary}? ({reason})" if reason else f"Allow Claude Code to run {summary}?"
        pq = {"index": 0, "question": q_prompt, "isMultiSelect": False, "options": options}
        return PendingClaudeControl(
            req_id,
            "permission",
            tool_use_id,
            tool_name,
            inp,
            raw_suggs,
            [pq],
            f"Permission needed: {summary}",
        )

    async def _drain_stderr(self, session: LiveClaudeSession, proc: asyncio.subprocess.Process) -> None:
        if proc.stderr is None:
            return
        try:
            while True:
                line = await proc.stderr.readline()
                if not line:
                    break
                txt = line.decode("utf-8", errors="replace").strip()
                if txt:
                    session.stderr_tail = (session.stderr_tail + [txt])[-12:]
        except Exception:
            pass

    async def _read_stdout_stream(self, session: LiveClaudeSession, proc: asyncio.subprocess.Process) -> None:
        if proc.stdout is None:
            return
        try:
            while True:
                line_b = await proc.stdout.readline()
                if not line_b:
                    break
                raw = line_b.decode("utf-8", errors="replace").strip()
                if not raw:
                    continue
                try:
                    obj = json.loads(raw)
                except Exception:
                    continue
                if not isinstance(obj, dict):
                    continue
                await self._handle_stdout_event(session, obj)
        except Exception:
            pass
        finally:
            rc = proc.returncode
            if rc is None:
                try:
                    rc = await asyncio.wait_for(proc.wait(), timeout=1.0)
                except Exception:
                    rc = -1
            if session.turn_active:
                session.turn_active = False
                session.pending_control = None
                session.interrupt_requested = False
                if session.forced_prompt is not None:
                    session.queued_messages.insert(0, session.forced_prompt)
                    session.forced_prompt = None
                session.active_subagent_ids.clear()
                session.streaming_assistant_text = ""
                if rc not in (0, None) and not session.agent_error:
                    err_msg = " ".join(session.stderr_tail[-3:]).strip() or f"Claude Code exited with status {rc}"
                    session.agent_error = {"title": "Claude Code terminated due to error", "message": err_msg}
                    session.phase = "waitingForUser"
                    session.current_action = err_msg[:120]
                else:
                    session.phase = "completed"
                    session.current_action = "Response ready"
                session.last_modified_ts = time.time()
                self._notify_change(immediate=True)

    async def _handle_stdout_event(self, session: LiveClaudeSession, obj: Dict[str, Any]) -> None:
        ev_type = str(obj.get("type") or "")
        now = time.time()
        session.last_active_ts = now

        if ev_type == "stream_event":
            if obj.get("parent_tool_use_id") is not None:
                return
            ev = obj.get("event") if isinstance(obj.get("event"), dict) else {}
            sub = str(ev.get("type") or "")
            if sub == "content_block_start":
                cb = ev.get("content_block") if isinstance(ev.get("content_block"), dict) else {}
                cbt = str(cb.get("type") or "")
                if cbt == "thinking":
                    session.current_action = "Thinking..."
                elif cbt == "text":
                    session.current_action = "Writing..."
                elif cbt.endswith("tool_use") and cb.get("name"):
                    session.current_action = self._human_tool_label(str(cb["name"]), None, session.workspace_path)
            elif sub == "content_block_delta":
                delta = ev.get("delta") if isinstance(ev.get("delta"), dict) else {}
                dt_type = str(delta.get("type") or "")
                if dt_type == "text_delta" and delta.get("text"):
                    session.streaming_assistant_text += str(delta["text"])
                    session.current_action = "Writing..."
                elif dt_type == "thinking_delta" and delta.get("thinking"):
                    session.live_thinking = (session.live_thinking + str(delta["thinking"]))[-6000:]
                    session.current_action = "Thinking..."
            session.last_modified_ts = now
            self._notify_change(immediate=False)
            return

        if ev_type == "assistant":
            parent_id = obj.get("parent_tool_use_id")
            msg = obj.get("message") if isinstance(obj.get("message"), dict) else {}
            blocks = msg.get("content") if isinstance(msg.get("content"), list) else []
            full_texts: List[str] = []
            for b in blocks:
                if not isinstance(b, dict):
                    continue
                bt = str(b.get("type") or "")
                if bt == "tool_use":
                    tname = str(b.get("name") or "Tool")
                    tid = str(b.get("id") or "")
                    tinp = b.get("input") if isinstance(b.get("input"), dict) else None
                    summary = self._human_tool_label(tname, tinp, session.workspace_path)
                    if tname in ("Agent", "Task") and tid:
                        session.active_subagent_ids.add(tid)
                    if parent_id is None:
                        session.current_action = summary
                    if summary not in session.live_tools:
                        session.live_tools = (session.live_tools + [summary])[-8:]
                    session.step_count += 1
                elif bt == "text" and parent_id is None and b.get("text"):
                    full_texts.append(str(b["text"]).strip())
                    session.streaming_assistant_text = ""
            if full_texts:
                joined = "\n\n".join(t for t in full_texts if t)
                session.in_memory_messages.append({"role": "assistant", "text": joined, "timestamp": utc_now_iso(now)})
                if len(session.in_memory_messages) > 10:
                    session.in_memory_messages = session.in_memory_messages[-10:]
            session.last_modified_ts = now
            self._notify_change(immediate=True)
            return

        if ev_type == "user":
            msg = obj.get("message") if isinstance(obj.get("message"), dict) else {}
            for b in (msg.get("content") or []) if isinstance(msg.get("content"), list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("tool_use_id"):
                    session.active_subagent_ids.discard(str(b["tool_use_id"]))
            return

        if ev_type == "control_request":
            req_id = str(obj.get("request_id") or "")
            req = obj.get("request") if isinstance(obj.get("request"), dict) else {}
            if req_id and req.get("subtype") == "can_use_tool":
                built = self._build_pending_control(req_id, req, session.workspace_path)
                session.pending_control = built
                session.phase = "waitingForUser"
                session.current_action = built.summary_text
                session.last_modified_ts = now
                self._notify_change(immediate=True)
            return

        if ev_type == "control_cancel_request":
            cancel_id = str(obj.get("request_id") or "")
            if session.pending_control and session.pending_control.request_id == cancel_id:
                session.pending_control = None
                session.phase = "running"
                self._notify_change(immediate=True)
            return

        if ev_type == "result":
            is_err = bool(obj.get("is_error")) or str(obj.get("subtype") or "").startswith("error")
            err_txt = ""
            if is_err:
                raw_errors = [str(e) for e in obj["errors"]] if isinstance(obj.get("errors"), list) else []
                visible_errors = [e for e in raw_errors if not is_internal_cli_diagnostic(e)]
                if isinstance(obj.get("result"), str) and obj["result"].strip():
                    err_txt = obj["result"].strip()
                elif visible_errors:
                    err_txt = "; ".join(visible_errors)
                elif not raw_errors:
                    err_txt = f"Claude Code reported an error ({obj.get('subtype', 'error')})"
            elif isinstance(obj.get("result"), str) and obj["result"].strip():
                res_txt = obj["result"].strip()
                if not any(m["role"] == "assistant" and m["text"].strip() == res_txt for m in session.in_memory_messages):
                    session.in_memory_messages.append({"role": "assistant", "text": res_txt, "timestamp": utc_now_iso(now)})

            session.pending_control = None
            session.active_subagent_ids.clear()
            session.streaming_assistant_text = ""
            session.live_thinking = ""
            session.live_tools = []
            session.last_modified_ts = now

            if session.interrupt_requested:
                # The turn was aborted on purpose, so the abort report is not a failure to show.
                session.interrupt_requested = False
                err_txt = ""
            is_err = bool(err_txt)

            held = session.forced_prompt
            if held is not None:
                session.forced_prompt = None
                await self._dispatch_user_turn(session, str(held.get("text") or ""), held.get("attachments"))
                return

            if session.queued_messages and not is_err:
                nxt = session.queued_messages.pop(0)
                await self._dispatch_user_turn(session, str(nxt.get("text") or ""), nxt.get("attachments"))
                return

            session.turn_active = False
            if is_err:
                session.agent_error = {"title": "Claude Code terminated due to error", "message": err_txt}
                session.phase = "waitingForUser"
                session.current_action = "Claude Code error"
                session.action_icon = "exclamationmark.triangle.fill"
            else:
                session.agent_error = None
                session.phase = "completed"
                session.current_action = "Response ready"
                session.action_icon = "checkmark.circle.fill"

            self.store.upsert_local_conversation(
                chat_id=session.chat_id,
                title=session.title,
                project_id=session.project_id,
                project_name=session.project_name,
                workspace_path=str(session.workspace_path),
                model_slug=session.model_slug,
                step_count=session.step_count,
                started_at_ts=session.started_at_ts,
                last_modified_ts=now,
                last_prompt=session.last_prompt,
            )
            self._notify_change(immediate=True)

    async def _close_proc(self, session: LiveClaudeSession) -> None:
        proc = session.proc
        session.proc = None
        if proc is not None and proc.returncode is None:
            try:
                proc.terminate()
                await asyncio.wait_for(proc.wait(), timeout=2.0)
            except Exception:
                try:
                    proc.kill()
                    await proc.wait()
                except Exception:
                    pass

    async def reap_idle_warm_processes(self) -> None:
        now = time.time()
        for sess in list(self.sessions.values()):
            if (
                not sess.turn_active
                and not sess.pending_control
                and not sess.queued_messages
                and not sess.forced_prompt
                and sess.proc is not None
                and sess.proc.returncode is None
                and (now - sess.last_active_ts) >= self.cfg.idle_process_ttl_sec
            ):
                await self._close_proc(sess)

    async def shutdown_all(self) -> None:
        for sess in list(self.sessions.values()):
            sess.turn_active = False
            await self._close_proc(sess)


# ---------------------------------------------------------------------------
# Linux Local Port & Quick Tunnel Helper
# ---------------------------------------------------------------------------

class LinuxDevTunnelManager:
    """Discovers listening Linux dev ports (`ss -ltn`) and manages optional `cloudflared` quick tunnels."""

    SYSTEM_PORTS = {22, 53, 80, 443, 631, 5432, 6379, 17389, 17420, 17435}

    def __init__(self, reserved_port: int = 17389) -> None:
        self.reserved_port = reserved_port
        self.tunnels: Dict[int, Tuple[str, asyncio.subprocess.Process]] = {}
        self._ports_cache: Dict[bool, Tuple[float, List[Dict[str, Any]]]] = {}

    def list_ports(self, include_system: bool = False, force: bool = False) -> List[Dict[str, Any]]:
        now_mono = time.monotonic()
        if not force:
            cached = self._ports_cache.get(include_system)
            if cached is not None and (now_mono - cached[0]) < 12.0:
                return cached[1]
        ports: List[Dict[str, Any]] = []
        seen: Set[int] = set()
        try:
            res = subprocess.run(["ss", "-ltnp"], capture_output=True, text=True, timeout=2.5, check=False)
            for line in res.stdout.splitlines()[1:]:
                cols = line.split()
                if len(cols) < 4:
                    continue
                local_addr = cols[3]
                if ":" not in local_addr:
                    continue
                host_part, port_str = local_addr.rsplit(":", 1)
                if not port_str.isdigit():
                    continue
                port = int(port_str)
                if port in seen:
                    continue
                seen.add(port)
                is_sys = port < 1024 or port in self.SYSTEM_PORTS or port == self.reserved_port
                if is_sys and not include_system:
                    continue
                proc_name = "server"
                pid = 0
                m = re.search(r'\("([^"]+)",pid=(\d+)', line)
                if m:
                    proc_name = m.group(1)
                    pid = int(m.group(2))
                tun = self.tunnels.get(port)
                tun_url = tun[0] if (tun and tun[1].returncode is None) else None
                ports.append(
                    {
                        "port": port,
                        "pid": pid,
                        "processName": proc_name,
                        "displayName": f"{proc_name} (:{port})",
                        "commandLine": proc_name,
                        "workingDirectory": None,
                        "projectName": None,
                        "bindAddress": host_part.strip("[]") or "127.0.0.1",
                        "isSystem": is_sys,
                        "localURL": f"http://127.0.0.1:{port}",
                        "tunnelURL": tun_url,
                        "isTunnelStarting": False,
                    }
                )
        except Exception:
            pass
        ports.sort(key=lambda x: x["port"])
        self._ports_cache[include_system] = (now_mono, ports)
        return ports

    def active_tunnels(self) -> List[Dict[str, Any]]:
        out: List[Dict[str, Any]] = []
        for port, (url, proc) in sorted(list(self.tunnels.items())):
            if proc.returncode is not None:
                self.tunnels.pop(port, None)
                continue
            out.append({"port": port, "url": url})
        return out

    async def open_tunnel(self, port: int) -> Dict[str, Any]:
        if port <= 0 or port > 65535 or port == self.reserved_port:
            return {"ok": False, "error": f"Invalid or reserved port {port}"}
        existing = self.tunnels.get(port)
        if existing and existing[1].returncode is None:
            return {"ok": True, "port": port, "url": existing[0]}
        cf_bin = shutil.which("cloudflared")
        if not cf_bin:
            return {"ok": False, "error": "cloudflared is not installed on this server"}
        proc = await asyncio.create_subprocess_exec(
            cf_bin,
            "tunnel",
            "--url",
            f"http://127.0.0.1:{port}",
            "--no-autoupdate",
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
        )
        assert proc.stdout is not None
        url_re = re.compile(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com")
        deadline = time.time() + 18.0
        while time.time() < deadline:
            try:
                line_b = await asyncio.wait_for(proc.stdout.readline(), timeout=2.0)
            except asyncio.TimeoutError:
                if proc.returncode is not None:
                    break
                continue
            if not line_b:
                break
            m = url_re.search(line_b.decode("utf-8", errors="replace"))
            if m:
                url = m.group(0)
                self.tunnels[port] = (url, proc)
                return {"ok": True, "port": port, "url": url}
        try:
            proc.terminate()
        except Exception:
            pass
        return {"ok": False, "error": f"Timed out starting cloudflared for localhost:{port}"}

    async def close_tunnel(self, port: int) -> None:
        entry = self.tunnels.pop(port, None)
        if entry and entry[1].returncode is None:
            try:
                entry[1].terminate()
                await asyncio.wait_for(entry[1].wait(), timeout=2.0)
            except Exception:
                pass

    async def shutdown_all(self) -> None:
        for p in list(self.tunnels.keys()):
            await self.close_tunnel(p)


# ---------------------------------------------------------------------------
# Fast Local Multilingual Voice Transcription (Parakeet TDT v3 INT8 + Whisper)
# ---------------------------------------------------------------------------

class CloudVoiceTranscriber:
    """
    Multilingual local speech-to-text engine for 24/7 headless Linux Cloud runtime:
      1. Warm in-process `onnx-asr` `nemo-parakeet-tdt-0.6b-v3` (INT8 ONNX, ~0.4-1.2s on CPU,
         automatic RU/EN/25-language detection matching macOS `Parakeet Ultra`).
      2. Warm in-process `faster-whisper` (`CTranslate2` INT8, auto-language detection).
      3. Dedicated `~/.local/share/agy-voice-venv/bin/python` subprocess fallback (when venv
         Python minor version differs from system `/usr/bin/python3`).
      4. Standalone `whisper` (`openai-whisper` / shim) or `whisper-cli` (`whisper.cpp`) CLI.
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._parakeet_model: Any = None
        self._parakeet_failed = False
        self._faster_whisper_model: Any = None
        self._faster_whisper_name = ""
        self._faster_whisper_failed = False
        self._last_used_mono = 0.0

    @staticmethod
    def _voice_venv_dir() -> Path:
        override = os.environ.get("AGY_VOICE_VENV_DIR", "").strip()
        if override:
            return Path(override).expanduser()
        return Path.home() / ".local" / "share" / "agy-voice-venv"

    def _inject_venv_site_packages(self) -> None:
        venv = self._voice_venv_dir()
        py_tag = f"python{sys.version_info.major}.{sys.version_info.minor}"
        for rel in (
            venv / "lib" / py_tag / "site-packages",
            venv / "lib64" / py_tag / "site-packages",
        ):
            if rel.is_dir():
                s = str(rel)
                if s not in sys.path:
                    sys.path.insert(0, s)

    @staticmethod
    def _decode_pcm16k_f32_bytes(audio_path: Path) -> Optional[bytes]:
        ffmpeg_bin = shutil.which("ffmpeg") or "/usr/bin/ffmpeg"
        if not Path(ffmpeg_bin).is_file():
            return None
        try:
            proc = subprocess.run(
                [
                    ffmpeg_bin,
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-i",
                    str(audio_path),
                    "-ar",
                    "16000",
                    "-ac",
                    "1",
                    "-f",
                    "f32le",
                    "-",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=30.0,
                check=False,
            )
            if proc.returncode == 0 and proc.stdout:
                return proc.stdout
        except Exception:
            pass
        return None

    @staticmethod
    def _slice_pcm_at_valleys(pcm: Any, sample_rate: int = 16000, max_sec: int = 22, min_sec: int = 14) -> List[Any]:
        import numpy as np  # type: ignore

        max_samples = max_sec * sample_rate
        min_samples = min_sec * sample_rate
        win = max(1, sample_rate // 50)  # 20ms energy window
        total = int(pcm.shape[0])
        if total <= max_samples:
            return [pcm]

        chunks: List[Any] = []
        offset = 0
        while offset < total:
            rem = total - offset
            if rem <= max_samples:
                chunks.append(pcm[offset:])
                break
            lo = offset + min_samples
            hi = min(total, offset + max_samples)
            best_split = hi
            best_energy: Optional[float] = None
            pos = lo
            while pos + win <= hi:
                seg = pcm[pos : pos + win]
                energy = float(np.mean(seg * seg))
                if best_energy is None or energy < best_energy:
                    best_energy = energy
                    best_split = pos + (win // 2)
                pos += win
            if best_split <= offset:
                best_split = hi
            chunks.append(pcm[offset:best_split])
            offset = best_split
        return chunks

    def _transcribe_inprocess_sync(self, audio_path: Path, lang: str) -> Tuple[Optional[str], bool]:
        """Returns `(transcript_or_none, engine_was_available)`."""
        self._inject_venv_site_packages()
        engine_pref = os.environ.get("AGY_VOICE_ENGINE", "auto").strip().lower()
        cpu_threads = max(2, min(8, os.cpu_count() or 4))

        with self._lock:
            self._last_used_mono = time.monotonic()

            # 1. Primary: Parakeet TDT 0.6B v3 INT8 ONNX (~10x faster than Whisper Turbo on CPU)
            if engine_pref in ("auto", "parakeet", "parakeet_ultra") and not self._parakeet_failed:
                try:
                    import numpy as np  # type: ignore
                    import onnx_asr  # type: ignore

                    if self._parakeet_model is None:
                        model_id = os.environ.get("AGY_PARAKEET_MODEL", "nemo-parakeet-tdt-0.6b-v3")
                        self._parakeet_model = onnx_asr.load_model(model_id, quantization="int8")
                    pcm_bytes = self._decode_pcm16k_f32_bytes(audio_path)
                    if pcm_bytes:
                        usable = (len(pcm_bytes) // 4) * 4
                        pcm = np.frombuffer(pcm_bytes[:usable], dtype=np.float32)
                        if pcm.size > 0:
                            parts: List[str] = []
                            for chunk in self._slice_pcm_at_valleys(pcm):
                                piece = str(self._parakeet_model.recognize(chunk, sample_rate=16000) or "").strip()
                                if piece:
                                    parts.append(piece)
                            joined = " ".join(parts).strip()
                            return (joined if joined else None), True
                except ImportError:
                    self._parakeet_failed = True
                except Exception:
                    # Fall through to faster-whisper on unexpected ONNX decode errors
                    pass

            # 2. Fallback: faster-whisper CTranslate2 INT8 (multilingual auto-detect)
            if engine_pref in ("auto", "whisper", "faster_whisper", "parakeet", "parakeet_ultra") and not self._faster_whisper_failed:
                try:
                    import faster_whisper  # type: ignore

                    model_name = os.environ.get("AGY_WHISPER_MODEL", "small").strip() or "small"
                    if self._faster_whisper_model is None or self._faster_whisper_name != model_name:
                        self._faster_whisper_model = faster_whisper.WhisperModel(
                            model_name,
                            device="cpu",
                            compute_type="int8",
                            cpu_threads=cpu_threads,
                        )
                        self._faster_whisper_name = model_name
                    force_lang = os.environ.get("AGY_WHISPER_FORCE_LANG", "0").strip() == "1"
                    lang_arg: Optional[str] = None
                    if force_lang and lang:
                        low = lang.lower()
                        lang_arg = "ru" if low.startswith("ru") else ("es" if low.startswith("es") else "en")
                    segments, _ = self._faster_whisper_model.transcribe(
                        str(audio_path),
                        language=lang_arg,
                        beam_size=1,
                        vad_filter=True,
                        without_timestamps=True,
                    )
                    txt = " ".join(s.text.strip() for s in segments if getattr(s, "text", "").strip()).strip()
                    return (txt if txt else None), True
                except ImportError:
                    self._faster_whisper_failed = True
                except Exception:
                    return None, True

        return None, False

    async def _transcribe_via_venv_subprocess(self, venv_py: Path, audio_path: Path) -> Tuple[Optional[str], bool]:
        code = (
            "import os, subprocess, sys\n"
            "p = sys.argv[1]\n"
            "try:\n"
            "    import numpy as np, onnx_asr\n"
            "    r = subprocess.run(['ffmpeg','-nostdin','-hide_banner','-loglevel','error','-i',p,'-ar','16000','-ac','1','-f','f32le','-'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)\n"
            "    if r.returncode == 0 and r.stdout:\n"
            "        m = onnx_asr.load_model(os.environ.get('AGY_PARAKEET_MODEL','nemo-parakeet-tdt-0.6b-v3'), quantization='int8')\n"
            "        pcm = np.frombuffer(r.stdout[:(len(r.stdout)//4)*4], dtype=np.float32)\n"
            "        print(str(m.recognize(pcm, sample_rate=16000) or '').strip())\n"
            "        sys.exit(0)\n"
            "except Exception:\n"
            "    pass\n"
            "import faster_whisper\n"
            "m = faster_whisper.WhisperModel(os.environ.get('AGY_WHISPER_MODEL','small'), device='cpu', compute_type='int8')\n"
            "segs, _ = m.transcribe(p, language=None, beam_size=1, vad_filter=True, without_timestamps=True)\n"
            "print(' '.join(s.text.strip() for s in segs if s.text.strip()).strip())\n"
        )
        try:
            proc = await asyncio.create_subprocess_exec(
                str(venv_py),
                "-c",
                code,
                str(audio_path),
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            out_b, _ = await asyncio.wait_for(proc.communicate(), timeout=55.0)
            if proc.returncode == 0:
                txt = out_b.decode("utf-8", errors="replace").strip()
                return (txt if txt else None), True
        except Exception:
            pass
        return None, False

    async def transcribe_audio_bytes(self, audio_bytes: bytes, ext: str, lang: str) -> Tuple[Optional[str], Optional[str]]:
        if not audio_bytes:
            return None, "Empty audio file"

        clean_ext = re.sub(r"[^a-zA-Z0-9]", "", ext or "m4a") or "m4a"
        with tempfile.TemporaryDirectory(prefix="agy_voice_") as tmpdir:
            audio_path = Path(tmpdir) / f"input.{clean_ext}"
            audio_path.write_bytes(audio_bytes)

            # 1 & 2. Warm in-process Parakeet TDT v3 INT8 / faster-whisper INT8
            txt, had_engine = await asyncio.to_thread(self._transcribe_inprocess_sync, audio_path, lang)
            if txt:
                return txt, None

            # 3. Cross-Python `~/.local/share/agy-voice-venv/bin/python` subprocess fallback
            if not had_engine:
                venv_py = self._voice_venv_dir() / "bin" / "python"
                if venv_py.is_file():
                    txt_sub, had_sub = await self._transcribe_via_venv_subprocess(venv_py, audio_path)
                    if txt_sub:
                        return txt_sub, None
                    had_engine = had_engine or had_sub

            # 4. Classic CLI fallback (`whisper` or `whisper-cli`)
            whisper_bin = (
                shutil.which("whisper")
                or shutil.which("whisper-cli")
                or str(Path.home() / ".local" / "bin" / "whisper")
            )
            if Path(whisper_bin).is_file():
                had_engine = True
                if Path(whisper_bin).name == "whisper-cli":
                    ggml_candidates = [
                        os.environ.get("AGY_WHISPER_CPP_MODEL", ""),
                        str(Path.home() / ".cache" / "whisper" / "ggml-small.bin"),
                        str(Path.home() / ".cache" / "whisper" / "ggml-base.bin"),
                        "/usr/local/share/whisper-cpp/ggml-base.bin",
                    ]
                    model_file = next((p for p in ggml_candidates if p and Path(p).is_file()), "")
                    if model_file:
                        proc = await asyncio.create_subprocess_exec(
                            whisper_bin,
                            "-m",
                            model_file,
                            "-l",
                            "auto",
                            "-nt",
                            "-f",
                            str(audio_path),
                            stdout=asyncio.subprocess.PIPE,
                            stderr=asyncio.subprocess.PIPE,
                        )
                        out_b, _ = await asyncio.wait_for(proc.communicate(), timeout=50.0)
                        if proc.returncode == 0:
                            cli_txt = out_b.decode("utf-8", errors="replace").strip()
                            if cli_txt:
                                return cli_txt, None
                else:
                    args = [
                        whisper_bin,
                        str(audio_path),
                        "--model",
                        os.environ.get("AGY_WHISPER_MODEL", "small"),
                        "--output_format",
                        "txt",
                        "--output_dir",
                        tmpdir,
                        "--fp16",
                        "False",
                    ]
                    if os.environ.get("AGY_WHISPER_FORCE_LANG", "0").strip() == "1" and lang:
                        low = lang.lower()
                        lang_code = "ru" if low.startswith("ru") else ("es" if low.startswith("es") else "en")
                        args.extend(["--language", lang_code])
                    proc = await asyncio.create_subprocess_exec(
                        *args,
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.PIPE,
                    )
                    await asyncio.wait_for(proc.communicate(), timeout=55.0)
                    txt_file = Path(tmpdir) / "input.txt"
                    if proc.returncode == 0 and txt_file.is_file():
                        cli_txt = txt_file.read_text(encoding="utf-8", errors="replace").strip()
                        if cli_txt:
                            return cli_txt, None

            if not had_engine:
                return None, "Local speech engine is not installed on server (install onnx-asr / faster-whisper or whisper CLI)"
            return None, "Speech not recognized"


CLOUD_VOICE_TRANSCRIBER = CloudVoiceTranscriber()


# ---------------------------------------------------------------------------
# Unified Bridge Application & Asyncio HTTP/SSE Server
# ---------------------------------------------------------------------------

HttpResult = Tuple[int, str, bytes, str, Optional[str], Optional[str]]


class IdempotencyLedger:
    """Remembers recent `Idempotency-Key` values, so a send that the phone repeats runs once.

    Mirrors `antigravity-hud/src/BridgeRequestGuard.swift`: a repeat gets the first result, also while
    the first is still running, and only successful results are kept, so Retry after a failure runs
    again. The Mac keeps its own ledger. A message that reached both runtimes cannot be recognized
    here, which is why the client never sends an unconfirmed message to the other one.
    """

    def __init__(self, lifetime: float = 600.0, capacity: int = 256, clock: Callable[[], float] = time.monotonic) -> None:
        self.lifetime = lifetime
        self.capacity = capacity
        self._clock = clock
        # id -> [action, future, finished_at or None], oldest first.
        self._entries: Dict[str, List[Any]] = {}

    @staticmethod
    def scope(method: str, path: str, key: str) -> Optional[Tuple[str, str]]:
        """`(id, action)`, or `None` without a usable key, which is every older app build."""
        if method != "POST" or not 8 <= len(key) <= 128 or not all(0x20 < ord(c) < 0x7F for c in key):
            return None
        return f"{path}\n{key}", key.split(".", 1)[0]

    @staticmethod
    def is_success(result: HttpResult) -> bool:
        if not 200 <= result[0] < 300:
            return False
        try:
            obj = json.loads(result[2])
        except ValueError:
            return True
        return not (isinstance(obj, dict) and obj.get("ok") is False)

    async def run(self, scope: Tuple[str, str], operation: Callable[[], Awaitable[HttpResult]]) -> HttpResult:
        entry_id, action = scope
        now = self._clock()
        self._entries = {k: e for k, e in self._entries.items() if e[2] is None or now - e[2] < self.lifetime}
        known = self._entries.get(entry_id)
        if known is not None:
            return await asyncio.shield(known[1])

        future: "asyncio.Future[HttpResult]" = asyncio.get_running_loop().create_future()
        entry: List[Any] = [action, future, None]
        self._entries[entry_id] = entry
        try:
            result = await operation()
        except BaseException as exc:
            self._forget(entry_id, action)
            failure = exc if isinstance(exc, Exception) else RuntimeError("The first request was interrupted")
            future.set_exception(failure)
            future.exception()  # Nobody may be waiting, and that is fine.
            raise
        if self.is_success(result):
            entry[2] = self._clock()
            finished = sorted((e[2], k) for k, e in self._entries.items() if e[2] is not None)
            for _, oldest in finished[: max(0, len(self._entries) - self.capacity)]:
                del self._entries[oldest]
        else:
            self._forget(entry_id, action)
        future.set_result(result)
        return result

    def _forget(self, entry_id: str, action: str) -> None:
        """A failed last file also spends the files staged before it, so a retry stages them again."""
        self._entries = {
            k: e for k, e in self._entries.items() if k != entry_id and (e[0] != action or e[2] is None)
        }


class AntigravityLinuxBridge:
    """Implements the full `WatchBridgeServer.swift` REST + SSE API on Linux."""

    def __init__(self, cfg: BridgeConfig) -> None:
        self.cfg = cfg
        self.store = BridgeStateStore(cfg.data_dir / "bridge_state.sqlite")
        self.catalog = AgyWorkspaceCatalog(cfg)
        self.inspector = AgyTranscriptInspector(cfg, self.catalog)
        self.dev_tunnels = LinuxDevTunnelManager(reserved_port=cfg.port)
        self.sessions = AgySessionManager(
            cfg=cfg,
            store=self.store,
            catalog=self.catalog,
            inspector=self.inspector,
            on_state_change=self.schedule_sse_broadcast,
        )
        self.claude = ClaudeCodeCloudManager(
            cfg=cfg,
            store=self.store,
            catalog=self.catalog,
            inspector=self.inspector,
            on_state_change=self.schedule_sse_broadcast,
        )
        self._send_ledger = IdempotencyLedger()
        self._staged_claude_new_uploads: List[str] = []
        self._staged_claude_chat_uploads: Dict[str, List[str]] = {}
        self.status_seq: int = 0
        self._sse_clients: Set[asyncio.StreamWriter] = set()
        self._server: Optional[asyncio.AbstractServer] = None
        self._bg_tasks: List[asyncio.Task[Any]] = []
        self._walk_talk_active: bool = False
        self._walk_talk_seq: int = 0
        self._walk_talk_events: List[Dict[str, Any]] = []
        self._phone_open_seq: int = 0
        self._latest_phone_open_req: Optional[Dict[str, Any]] = None
        self._latest_phone_open_at_ms: int = 0
        # Frozen row slot per active chat so same-phase rows never trade places on the phone.
        self._active_row_slots: Dict[str, Tuple[int, float]] = {}
        self._next_active_row_slot: int = 0
        # Short-lived `GET /api/search` cache keyed by query + filters (read-only, never a store write).
        self._search_cache: Dict[str, Tuple[float, Dict[str, Any]]] = {}

    def schedule_sse_broadcast(self) -> None:
        if not self._sse_clients:
            return
        asyncio.create_task(self._broadcast_status_async())

    async def _broadcast_status_async(self) -> None:
        if not self._sse_clients:
            return
        payload = self.build_status_payload()
        frame = f"event: status\ndata: {json.dumps(payload, ensure_ascii=False, separators=(',', ':'))}\n\n".encode("utf-8")
        stale: List[asyncio.StreamWriter] = []
        for w in list(self._sse_clients):
            try:
                w.write(frame)
                await asyncio.wait_for(w.drain(), timeout=3.0)
            except Exception:
                stale.append(w)
        for w in stale:
            self._sse_clients.discard(w)
            try:
                w.close()
            except Exception:
                pass

    # -----------------------------------------------------------------------
    #Unified Conversation Merging & Status Serialization
    # -----------------------------------------------------------------------

    def _collect_all_chats(self) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], Dict[str, ProjectEntry]]:
        """Return `(non_archived_chats, archived_chats, projects_by_id)` across both Antigravity & Claude Code."""
        by_id, by_ws = self.catalog.load_projects()
        db_convos = self.inspector.load_db_conversations()
        cc_disk_convos = self.claude.load_disk_conversations()
        local_convos = self.store.list_local_conversations()
        colors, _ = self.store.get_colors()
        done_map, _ = self.store.get_done_states()
        pinned_ids, archived_ids, deleted_ids, seen_completed_ts = self.store.get_all_flags()

        agy_ids = (set(db_convos.keys()) | set(self.sessions.sessions.keys()) | {
            k for k in local_convos.keys() if not ClaudeCodeCloudManager.is_claude_chat_id(k)
        })
        cc_ids = (set(cc_disk_convos.keys()) | set(self.claude.sessions.keys()) | {
            k for k in local_convos.keys() if ClaudeCodeCloudManager.is_claude_chat_id(k)
        })

        non_archived: List[Dict[str, Any]] = []
        archived_list: List[Dict[str, Any]] = []
        now_ts = time.time()

        for cid in agy_ids:
            if cid.startswith("pending-") or cid in deleted_ids:
                continue
            sess = self.sessions.sessions.get(cid)
            db_r = db_convos.get(cid) or {}
            loc_r = local_convos.get(cid) or {}

            pid = (
                (sess.project_id if sess else "")
                or str(loc_r.get("project_id") or "")
                or str(db_r.get("project_id") or "")
            )
            proj_entry = by_id.get(pid)
            if not proj_entry:
                ws_cand = (
                    (str(sess.workspace_path) if sess else "")
                    or str(loc_r.get("workspace_path") or "")
                    or str(db_r.get("workspace_uris") or "").split(",")[0].strip()
                )
                _, key_str = self.catalog.remap_uri_cached(ws_cand)
                if key_str:
                    proj_entry = by_ws.get(key_str)
            if proj_entry:
                pid = proj_entry.project_id
                pname = proj_entry.name
            else:
                pname = str(loc_r.get("project_name") or pid or "Global")
                pid = pid or "global"

            title = (
                str(db_r.get("title") or "").strip()
                or (sess.title if sess else "")
                or str(loc_r.get("title") or "").strip()
                or "Conversation"
            )
            step_count = max(
                int(db_r.get("step_count") or 0),
                int(loc_r.get("step_count") or 0),
                sess.step_count if sess else 0,
                1,
            )
            mod_ts = (
                max(
                    float(db_r.get("last_modified_ts") or 0.0),
                    float(loc_r.get("last_modified_ts") or 0.0),
                    sess.last_modified_ts if sess else 0.0,
                    sess.started_at_ts if sess else 0.0,
                )
                or now_ts
            )
            started_ts = float(
                (sess.started_at_ts if sess else 0.0)
                or loc_r.get("started_at_ts")
                or db_r.get("last_user_input_ts")
                or mod_ts
            )

            phase = "idle"
            current_action = ""
            action_icon = "bubble.left"
            active_subagents = 0
            pending_q_text = ""
            pending_q_options: List[str] = []
            pending_q_list: List[Dict[str, Any]] = []
            error_text = ""

            if sess and sess.turn_active:
                phase = sess.phase if sess.phase in ("running", "waitingForUser", "backgroundTask") else "running"
                current_action = sess.current_action
                action_icon = sess.action_icon
                active_subagents = sess.active_subagents
                if sess.pending_questions:
                    pending_q_list = sess.pending_questions
                    q0 = sess.pending_questions[0]
                    pending_q_text = str(q0.get("question") or "")
                    pending_q_options = [str(o) for o in (q0.get("options") or [])]
            elif sess and sess.agent_error:
                phase = "waitingForUser"
                error_text = str(sess.agent_error.get("message") or "Agent terminated due to error")
                current_action = "Agent terminated due to error"
                action_icon = "exclamationmark.triangle.fill"
            elif sess and sess.pending_questions:
                phase = "waitingForUser"
                pending_q_list = sess.pending_questions
                q0 = sess.pending_questions[0]
                pending_q_text = str(q0.get("question") or "")
                pending_q_options = [str(o) for o in (q0.get("options") or [])]
                current_action = "Waiting for reply"
                action_icon = "questionmark.circle.fill"
            elif sess and sess.phase == "completed":
                seen_ts = seen_completed_ts.get(cid, 0.0)
                if mod_ts > seen_ts:
                    phase = "completed"
                    current_action = "Response ready"
                    action_icon = "checkmark.circle.fill"
                else:
                    phase = "idle"
            elif str(db_r.get("status") or "").endswith("_RUNNING") and (now_ts - mod_ts) < 900.0:
                phase = "running"
                current_action = "Working..."
                action_icon = "sparkles"
            elif (
                (cid in local_convos or bool(db_r.get("is_cli_db")))
                and (now_ts - mod_ts) < 7200.0
                and mod_ts > seen_completed_ts.get(cid, 0.0)
            ):
                phase = "completed"
                current_action = "Response ready"
                action_icon = "checkmark.circle.fill"

            item: Dict[str, Any] = {
                "id": cid,
                "engine": "antigravity",
                "title": title,
                "projectName": pname,
                "projectId": pid,
                "stepCount": step_count,
                "activeSubagents": active_subagents,
                "currentAction": current_action,
                "actionIcon": action_icon,
                "phase": phase,
                "startedAt": utc_now_iso(started_ts) if started_ts > 0 else "",
                "lastModifiedAt": utc_now_iso(mod_ts),
                "pendingQuestionText": pending_q_text,
                "pendingQuestionOptions": pending_q_options,
                **pending_question_fields(pending_q_list),
                "errorText": error_text,
                "isPinned": cid in pinned_ids,
                "colorTag": colors.get(cid, ""),
                "isDone": bool(done_map.get(cid, False)),
                "_mod_ts": mod_ts,
                "_app_data_dir": str(db_r.get("app_data_dir") or self.cfg.agy_cli_dir),
            }
            if cid in archived_ids:
                archived_list.append(item)
            else:
                non_archived.append(item)

        # Merge Claude Code (`cc:<uuid>`) conversations into unified feed
        for cid in cc_ids:
            if cid in deleted_ids:
                continue
            cc_sess = self.claude.sessions.get(cid)
            cc_r = cc_disk_convos.get(cid) or {}
            loc_r = local_convos.get(cid) or {}

            pid = (
                (cc_sess.project_id if cc_sess else "")
                or str(loc_r.get("project_id") or "")
            )
            proj_entry = by_id.get(pid)
            ws_cand = (
                (str(cc_sess.workspace_path) if cc_sess else "")
                or str(cc_r.get("cwd") or "")
                or str(loc_r.get("workspace_path") or "")
            )
            if not proj_entry and ws_cand:
                _, key_str = self.catalog.remap_uri_cached(ws_cand)
                if key_str:
                    proj_entry = by_ws.get(key_str)
            is_auto_cc = bool(cc_r.get("is_automation")) or ("claude-sidecars" in ws_cand)
            if proj_entry:
                pid = proj_entry.project_id
                pname = proj_entry.name
            elif is_auto_cc:
                pid = "claude-sidecars"
                pname = "claude-sidecars"
            elif ws_cand:
                folder = Path(ws_cand).name or "Global"
                pid = folder.lower()
                pname = folder
            else:
                pname = str(loc_r.get("project_name") or pid or "Global")
                pid = pid or "global"

            title = (
                str(cc_r.get("title") or "").strip()
                or (cc_sess.title if cc_sess else "")
                or str(loc_r.get("title") or "").strip()
                or "Claude Code session"
            )
            step_count = max(
                int(cc_r.get("step_count") or 0),
                int(loc_r.get("step_count") or 0),
                cc_sess.step_count if cc_sess else 0,
                1,
            )
            mod_ts = (
                max(
                    float(cc_r.get("last_modified_ts") or 0.0),
                    float(loc_r.get("last_modified_ts") or 0.0),
                    cc_sess.last_modified_ts if cc_sess else 0.0,
                    cc_sess.started_at_ts if cc_sess else 0.0,
                )
                or now_ts
            )
            started_ts = float(
                (cc_sess.started_at_ts if cc_sess else 0.0)
                or cc_r.get("started_at_ts")
                or loc_r.get("started_at_ts")
                or mod_ts
            )

            phase = "idle"
            current_action = ""
            action_icon = "chevron.left.forwardslash.chevron.right"
            active_subagents = len(cc_sess.active_subagent_ids) if cc_sess else 0
            pending_q_text = ""
            pending_q_options = []
            pending_q_list = []
            error_text = ""

            if cc_sess and cc_sess.pending_control:
                phase = "waitingForUser"
                pqs = cc_sess.pending_control.pending_questions
                pending_q_list = pqs
                if pqs:
                    pending_q_text = str(pqs[0].get("question") or "")
                    pending_q_options = [str(o) for o in (pqs[0].get("options") or [])]
                current_action = cc_sess.pending_control.summary_text
                action_icon = "questionmark.circle.fill"
            elif cc_sess and cc_sess.turn_active:
                phase = "running"
                current_action = cc_sess.current_action or "Working..."
                action_icon = cc_sess.action_icon
            elif cc_sess and cc_sess.agent_error:
                phase = "waitingForUser"
                error_text = str(cc_sess.agent_error.get("message") or "Claude Code error")
                current_action = "Claude Code error"
                action_icon = "exclamationmark.triangle.fill"
            elif cc_sess and cc_sess.phase == "completed":
                if mod_ts > seen_completed_ts.get(cid, 0.0):
                    phase = "completed"
                    current_action = "Response ready"
                    action_icon = "checkmark.circle.fill"
                else:
                    phase = "idle"
            elif float(cc_r.get("turn_open_ts") or 0.0) > 0.0 and (now_ts - mod_ts) < CLAUDE_TRANSCRIPT_TURN_STALE_SEC:
                # Nothing above knows about a session this bridge never spawned, so a terminal chat
                # mid-answer sat in Recent looking finished. Its transcript still says it is working.
                phase = "running"
                current_action = str(cc_r.get("current_action_hint") or "") or "Working..."
                action_icon = "sparkles"
            elif cid in local_convos and (now_ts - mod_ts) < 7200.0 and mod_ts > seen_completed_ts.get(cid, 0.0):
                phase = "completed"
                current_action = "Response ready"
                action_icon = "checkmark.circle.fill"

            cc_item: Dict[str, Any] = {
                "id": cid,
                "engine": "claude_code",
                "title": title,
                "projectName": pname,
                "projectId": pid,
                "stepCount": step_count,
                "activeSubagents": active_subagents,
                "currentAction": current_action,
                "actionIcon": action_icon,
                "phase": phase,
                "startedAt": utc_now_iso(started_ts) if started_ts > 0 else "",
                "lastModifiedAt": utc_now_iso(mod_ts),
                "pendingQuestionText": pending_q_text,
                "pendingQuestionOptions": pending_q_options,
                **pending_question_fields(pending_q_list),
                "errorText": error_text,
                "summaryText": str(cc_r.get("summary_text") or ""),
                "actionNeededText": str(cc_r.get("action_needed_text") or ""),
                "isPinned": cid in pinned_ids,
                "colorTag": colors.get(cid, ""),
                "isDone": bool(done_map.get(cid, False)),
                "_mod_ts": mod_ts,
                "_is_automation": is_auto_cc,
                "_cwd": ws_cand,
                "_app_data_dir": "",
            }
            if cid in archived_ids:
                archived_list.append(cc_item)
            else:
                non_archived.append(cc_item)

        non_archived.sort(key=lambda c: (c["_mod_ts"], c["id"]), reverse=True)
        archived_list.sort(key=lambda c: (c["_mod_ts"], c["id"]), reverse=True)
        return non_archived, archived_list, by_id

    @staticmethod
    def _strip_internal_fields(chat: Dict[str, Any]) -> Dict[str, Any]:
        return {k: v for k, v in chat.items() if not k.startswith("_")}

    def _assign_active_row_slots(self, active_chats: List[Dict[str, Any]]) -> Dict[str, int]:
        """Give every active chat a row slot it keeps for as long as it stays active.

        A running chat bumps `_mod_ts` on every tool step, so ordering same-phase rows by it
        made the phone list reshuffle several times a second and taps landed on the wrong chat.
        Slots survive a 30 minute absence, so a chat that blinks out of Active and back keeps
        its row instead of jumping to the bottom.
        """
        now = time.time()
        # Newcomers enter newest-first, so a fresh bridge start still reads chronologically.
        for ch in sorted(active_chats, key=lambda c: (-c["_mod_ts"], c["id"])):
            cid = str(ch["id"])
            known = self._active_row_slots.get(cid)
            if known is None:
                self._active_row_slots[cid] = (self._next_active_row_slot, now)
                self._next_active_row_slot += 1
            else:
                self._active_row_slots[cid] = (known[0], now)
        self._active_row_slots = {
            cid: entry for cid, entry in self._active_row_slots.items() if now - entry[1] < 1800.0
        }
        return {cid: entry[0] for cid, entry in self._active_row_slots.items()}

    @staticmethod
    def _is_recent_visible_idle(chat: Dict[str, Any]) -> bool:
        if chat.get("phase") != "idle":
            return False
        if chat.get("engine") != "claude_code":
            return True
        if chat.get("_is_automation"):
            return False
        if chat.get("isPinned") or chat.get("colorTag"):
            return True
        sum_txt = str(chat.get("summaryText") or "").strip()
        if int(chat.get("stepCount") or 0) <= 1 and sum_txt.startswith("There's an issue with the selected model"):
            return False
        return True

    @staticmethod
    def _adaptive_recent_prefix(idle_chats: List[Dict[str, Any]], base_limit: int = 24, min_per_engine: int = 12, max_limit: int = 60) -> List[Dict[str, Any]]:
        total = len(idle_chats)
        take = min(base_limit, total)
        if min_per_engine <= 0 or take >= total:
            return idle_chats[:take]
        cap = min(max_limit, total)
        window = idle_chats[:cap]
        target_agy = min(min_per_engine, sum(1 for c in window if c.get("engine") != "claude_code"))
        target_cc = min(min_per_engine, sum(1 for c in window if c.get("engine") == "claude_code"))
        agy_seen = sum(1 for c in idle_chats[:take] if c.get("engine") != "claude_code")
        cc_seen = sum(1 for c in idle_chats[:take] if c.get("engine") == "claude_code")
        while take < cap and (agy_seen < target_agy or cc_seen < target_cc):
            if idle_chats[take].get("engine") == "claude_code":
                cc_seen += 1
            else:
                agy_seen += 1
            take += 1
        return idle_chats[:take]

    # -----------------------------------------------------------------------
    # Chat Search (`GET /api/search`)
    # -----------------------------------------------------------------------

    def invalidate_search_cache(self) -> None:
        """Drop cached search pages after a flag change moves a chat between live and vault."""
        self._search_cache.clear()

    def _build_search_candidates(self, engine_filter: str, source_filter: str) -> Tuple[List[Dict[str, Any]], bool]:
        """Collect searchable chat headers, newest first, plus a missing-source flag.

        `live` means the conversation can still be resumed on this host: it lives in the
        headless `agy` CLI store, in an in-flight session, or in a local Claude Code
        transcript. `vault` is read-only history: archived chats and the mirrored macOS
        `conversation_summaries.db` snapshot, if you copied one to this host,
        which has no brain transcript here and therefore cannot be opened live.
        """
        non_archived, archived_list, _ = self._collect_all_chats()
        db_convos = self.inspector.load_db_conversations()
        local_convos = self.store.list_local_conversations()

        candidates: List[Dict[str, Any]] = []
        for chat, is_archived in [(c, False) for c in non_archived] + [(c, True) for c in archived_list]:
            cid = str(chat.get("id") or "")
            if not cid:
                continue
            is_cc = chat.get("engine") == "claude_code"
            db_row = db_convos.get(cid) or {}
            resumable = (
                is_cc
                or bool(db_row.get("is_cli_db"))
                or cid in self.sessions.sessions
                or cid in local_convos
            )
            source = "live" if (resumable and not is_archived) else "vault"
            if source_filter in ("live", "vault") and source != source_filter:
                continue
            if engine_filter == "claude_code" and not is_cc:
                continue
            if engine_filter == "antigravity" and is_cc:
                continue

            summary = " ".join(
                part
                for part in (
                    str(chat.get("summaryText") or ""),
                    str(chat.get("actionNeededText") or ""),
                    str(db_row.get("preview") or ""),
                )
                if part
            )
            candidates.append(
                {
                    "chatId": cid,
                    "engine": "claude_code" if is_cc else "antigravity",
                    "title": str(chat.get("title") or ""),
                    "projectId": str(chat.get("projectId") or ""),
                    "projectName": str(chat.get("projectName") or ""),
                    "updatedAt": str(chat.get("lastModifiedAt") or ""),
                    "modTs": float(chat.get("_mod_ts") or 0.0),
                    "appDataDir": str(chat.get("_app_data_dir") or ""),
                    "summary": summary,
                    "source": source,
                    "openable": source == "live",
                }
            )

        candidates.sort(key=lambda c: (c["modTs"], c["chatId"]), reverse=True)

        # Claude Code history is not mirrored to the cloud host.
        # When that store is absent the answer is honestly partial rather than empty.
        missing_source = engine_filter in ("all", "claude_code") and not (self.cfg.claude_dir / "projects").is_dir()
        return candidates, missing_source

    def _scan_search_candidates(
        self,
        candidates: List[Dict[str, Any]],
        phrase: str,
        terms: List[str],
        limit: int,
    ) -> Tuple[List[Dict[str, Any]], bool]:
        """Rank candidates by relevance blended with recency. Runs off the event loop."""
        now = time.time()
        scanned_chats = 0
        scanned_bytes = 0
        budget_spent = False
        ranked: List[Dict[str, Any]] = []

        for cand in candidates:
            title_score, title_hit = score_search_field(cand["title"], phrase, terms, SEARCH_TITLE_WEIGHT)
            summary_score, summary_hit = score_search_field(cand["summary"], phrase, terms, SEARCH_SUMMARY_WEIGHT)

            message_score = 0.0
            message_hit = ""
            message_text = ""
            if scanned_chats >= SEARCH_MAX_SCANNED_CHATS or scanned_bytes >= SEARCH_MAX_SCANNED_BYTES:
                budget_spent = True
            else:
                scanned_chats += 1
                if cand["engine"] == "claude_code":
                    texts, used, clipped = self.claude.read_transcript_texts(cand["chatId"])
                else:
                    texts, used, clipped = self.inspector.read_transcript_texts(cand["chatId"], cand["appDataDir"])
                scanned_bytes += used
                if clipped:
                    budget_spent = True
                for text in texts:
                    hit_score, hit_term = score_search_field(text, phrase, terms, SEARCH_MESSAGE_WEIGHT)
                    if hit_score > message_score:
                        message_score, message_hit, message_text = hit_score, hit_term, text
                    if message_score >= SEARCH_MESSAGE_WEIGHT * SEARCH_PHRASE_BONUS:
                        break

            total = title_score + summary_score + message_score
            if total <= 0.0:
                continue

            if title_score >= summary_score and title_score >= message_score:
                matched_in, needle, snippet_src = "title", title_hit, cand["title"]
            elif summary_score >= message_score:
                matched_in, needle, snippet_src = "summary", summary_hit, cand["summary"]
            else:
                matched_in, needle, snippet_src = "message", message_hit, message_text

            age_days = max(0.0, (now - cand["modTs"]) / 86400.0) if cand["modTs"] > 0 else 3650.0
            total += SEARCH_RECENCY_WEIGHT / (1.0 + age_days / SEARCH_RECENCY_HALF_LIFE_DAYS)

            ranked.append(
                {
                    "chatId": cand["chatId"],
                    "engine": cand["engine"],
                    "title": flatten_search_text(cand["title"]),
                    "projectId": cand["projectId"],
                    "projectName": cand["projectName"],
                    "updatedAt": cand["updatedAt"],
                    "source": cand["source"],
                    "matchedIn": matched_in,
                    "snippet": build_search_snippet(snippet_src, needle),
                    "score": round(total, 2),
                    "openable": cand["openable"],
                    "_mod_ts": cand["modTs"],
                }
            )

        ranked.sort(key=lambda r: (r["score"], r["_mod_ts"], r["chatId"]), reverse=True)
        truncated = budget_spent or len(ranked) > limit
        return [self._strip_internal_fields(r) for r in ranked[:limit]], truncated

    async def search_chats(self, raw_query: str, limit: int, engine: str, source: str) -> Dict[str, Any]:
        """Serve `GET /api/search` over the stores this host genuinely holds."""
        started = time.monotonic()
        display_query = flatten_search_text(raw_query)[:SEARCH_MAX_QUERY_CHARS]
        phrase, terms = parse_search_terms(raw_query)
        if not terms:
            return {"ok": True, "query": display_query, "tookMs": 0, "truncated": False, "results": []}

        cache_key = "\x1f".join((phrase, str(limit), engine, source))
        cached = self._search_cache.get(cache_key)
        now = time.time()
        if cached is not None and (now - cached[0]) < SEARCH_CACHE_TTL_SEC:
            payload = dict(cached[1])
            payload["results"] = [dict(r) for r in cached[1]["results"]]
            payload["tookMs"] = int((time.monotonic() - started) * 1000)
            return payload

        candidates, missing_source = self._build_search_candidates(engine, source)
        results, truncated = await asyncio.to_thread(
            self._scan_search_candidates, candidates, phrase, terms, limit
        )
        payload = {
            "ok": True,
            "query": display_query,
            "tookMs": int((time.monotonic() - started) * 1000),
            "truncated": bool(truncated or missing_source),
            "results": results,
        }
        if len(self._search_cache) >= SEARCH_CACHE_MAX_ENTRIES:
            oldest = min(self._search_cache.items(), key=lambda kv: kv[1][0])[0]
            self._search_cache.pop(oldest, None)
        self._search_cache[cache_key] = (now, payload)
        return payload

    def build_status_payload(self, lite: bool = False) -> Dict[str, Any]:
        non_archived, archived_list, by_id = self._collect_all_chats()
        colors, _ = self.store.get_colors()
        done_map, _ = self.store.get_done_states()

        # Priority ordering per Lesson #11: waitingForUser -> completed -> running -> backgroundTask
        phase_rank = {"waitingForUser": 0, "completed": 1, "running": 2, "backgroundTask": 3}
        active_chats_raw = [c for c in non_archived if c["phase"] != "idle"]
        row_slots = self._assign_active_row_slots(active_chats_raw)
        active_chats_raw.sort(
            key=lambda c: (phase_rank.get(c["phase"], 9), row_slots.get(c["id"], 1 << 30), c["id"])
        )

        idle_chats_raw = [c for c in non_archived if self._is_recent_visible_idle(c)]
        recent_slice = (
            idle_chats_raw[:4]
            if lite
            else self._adaptive_recent_prefix(idle_chats_raw, base_limit=24, min_per_engine=12, max_limit=60)
        )
        recent_cap = len(recent_slice)

        # Enrich visible active/completed + top recent chats with O(1) cached TL;DR & Action outcome summaries
        for ch in active_chats_raw:
            if ch["phase"] == "completed":
                if ch.get("engine") == "claude_code":
                    sum_txt = str(ch.get("summaryText") or "")
                    act_txt = str(ch.get("actionNeededText") or "")
                else:
                    sum_txt, act_txt = self.inspector.resolve_outcome_summary(
                        ch["id"],
                        str(ch.get("_app_data_dir") or ""),
                        float(ch.get("_mod_ts") or 0.0),
                        int(ch.get("stepCount") or 1),
                    )
                if sum_txt:
                    ch["summaryText"] = sum_txt
                if act_txt:
                    ch["actionNeededText"] = act_txt
                    ch["currentAction"] = "Action needed"
                elif sum_txt:
                    ch["currentAction"] = "TL;DR ready"
        for ch in idle_chats_raw[:recent_cap]:
            if ch.get("engine") == "claude_code":
                continue
            sum_txt, act_txt = self.inspector.resolve_outcome_summary(
                ch["id"],
                str(ch.get("_app_data_dir") or ""),
                float(ch.get("_mod_ts") or 0.0),
                int(ch.get("stepCount") or 1),
            )
            if sum_txt:
                ch["summaryText"] = sum_txt
            if act_txt:
                ch["actionNeededText"] = act_txt

        running_cnt = sum(1 for c in active_chats_raw if c["phase"] in ("running", "backgroundTask"))
        waiting_cnt = sum(1 for c in active_chats_raw if c["phase"] == "waitingForUser")
        completed_cnt = sum(1 for c in active_chats_raw if c["phase"] == "completed")

        if lite:
            lite_payload: Dict[str, Any] = {
                "ok": True,
                "lite": True,
                "seq": self.status_seq,
                "hostName": self.cfg.host_name,
                "timestamp": utc_now_iso(),
                "activeCount": running_cnt + waiting_cnt,
                "runningCount": running_cnt,
                "waitingCount": waiting_cnt,
                "completedCount": completed_cnt,
                "localPortsCount": len(self.dev_tunnels.list_ports(include_system=False)),
                "activeDevTunnelsCount": len(self.dev_tunnels.active_tunnels()),
                "tunnelURL": self.cfg.public_url,
                "runtimeRole": "cloud",
                "runtimeMode": "hetzner-linux-bridge",
                "isCloudRuntime": True,
                "cloudFallbackURL": self.cfg.public_url,
                "unavailableMacTools": [
                    "Social Chrome :9222",
                    "Xcode & iPhone USB",
                    "Mac CoreAudio & Apple Silicon ML",
                    "macOS Keychain",
                ],
                "claudeCodeAvailable": self.claude.is_available(),
                "defaultEngine": self.claude.default_engine,
                "claudeCurrentModel": self.claude.format_current_model_label(),
                "claudePermissionMode": self.claude.permission_mode,
                "chats": [self._strip_internal_fields(c) for c in active_chats_raw],
                "recentChats": [self._strip_internal_fields(c) for c in idle_chats_raw[:recent_cap]],
                "walkTalkActive": self._walk_talk_active,
                "walkTalkSeq": self._walk_talk_seq,
            }
            now_ms = int(time.time() * 1000)
            if self._latest_phone_open_req and (now_ms - self._latest_phone_open_at_ms) < 30_000:
                lite_payload["phoneOpenRequest"] = self._latest_phone_open_req
            return lite_payload

        today_prefix = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
        today_idle = [self._strip_internal_fields(c) for c in idle_chats_raw if c["lastModifiedAt"].startswith(today_prefix)]
        pinned_chats = [self._strip_internal_fields(c) for c in non_archived if c["isPinned"]]
        labeled_chats = [self._strip_internal_fields(c) for c in non_archived if c["colorTag"]]

        chats_by_pid: Dict[str, List[Dict[str, Any]]] = {}
        for c in non_archived:
            chats_by_pid.setdefault(c["projectId"], []).append(c)

        projects_payload: List[Dict[str, Any]] = []
        seen_pids: Set[str] = set()
        for pid, pentry in by_id.items():
            seen_pids.add(pid)
            p_chats = chats_by_pid.get(pid) or []
            # Keep active + pinned + color-tagged + top 12 recent (Lesson #12)
            vis: List[Dict[str, Any]] = []
            for idx, ch in enumerate(p_chats):
                if idx < 12 or ch["phase"] != "idle" or ch["isPinned"] or ch["colorTag"]:
                    vis.append(self._strip_internal_fields(ch))
            act_cnt = sum(1 for ch in p_chats if ch["phase"] in ("running", "waitingForUser", "backgroundTask"))
            latest_ts = p_chats[0]["_mod_ts"] if p_chats else pentry.mtime
            projects_payload.append(
                {
                    "id": pid,
                    "name": pentry.name,
                    "projectId": pid,
                    "isAutomation": pentry.is_automation,
                    "activeCount": act_cnt,
                    "totalCount": len(p_chats),
                    "chats": vis,
                    "_sort_ts": latest_ts,
                }
            )

        for pid, p_chats in chats_by_pid.items():
            if pid in seen_pids:
                continue
            vis = [
                self._strip_internal_fields(ch)
                for idx, ch in enumerate(p_chats)
                if idx < 12 or ch["phase"] != "idle" or ch["isPinned"] or ch["colorTag"]
            ]
            act_cnt = sum(1 for ch in p_chats if ch["phase"] in ("running", "waitingForUser", "backgroundTask"))
            is_auto_group = any(bool(ch.get("_is_automation")) for ch in p_chats)
            projects_payload.append(
                {
                    "id": pid,
                    "name": p_chats[0]["projectName"] if p_chats else pid,
                    "projectId": pid,
                    "isAutomation": is_auto_group,
                    "activeCount": act_cnt,
                    "totalCount": len(p_chats),
                    "chats": vis,
                    "_sort_ts": p_chats[0]["_mod_ts"] if p_chats else 0.0,
                }
            )

        # User projects before automation projects, ordered by latest activity (Lesson #14)
        projects_payload.sort(key=lambda p: (1 if p["isAutomation"] else 0, -p["_sort_ts"], p["name"].lower()))
        for p in projects_payload:
            p.pop("_sort_ts", None)

        self.status_seq += 1
        payload: Dict[str, Any] = {
            "ok": True,
            "seq": self.status_seq,
            "hostName": self.cfg.host_name,
            "timestamp": utc_now_iso(),
            "activeCount": running_cnt + waiting_cnt,
            "runningCount": running_cnt,
            "waitingCount": waiting_cnt,
            "completedCount": completed_cnt,
            "localPortsCount": len(self.dev_tunnels.list_ports(include_system=False)),
            "activeDevTunnelsCount": len(self.dev_tunnels.active_tunnels()),
            "tunnelURL": self.cfg.public_url,
            "runtimeRole": "cloud",
            "runtimeMode": "hetzner-linux-bridge",
            "isCloudRuntime": True,
            "cloudFallbackURL": self.cfg.public_url,
            "unavailableMacTools": [
                "Social Chrome :9222",
                "Xcode & iPhone USB",
                "Mac CoreAudio & Apple Silicon ML",
                "macOS Keychain",
            ],
            "claudeCodeAvailable": self.claude.is_available(),
            "defaultEngine": self.claude.default_engine,
            "claudeCurrentModel": self.claude.format_current_model_label(),
            "claudePermissionMode": self.claude.permission_mode,
            "chats": [self._strip_internal_fields(c) for c in active_chats_raw],
            "recentChats": [self._strip_internal_fields(c) for c in recent_slice],
            "todayChats": today_idle[:40],
            "pinnedChats": pinned_chats,
            "labeledChats": labeled_chats,
            "recentChatsTotal": len(idle_chats_raw),
            "antigravityRecentChatsTotal": sum(1 for c in idle_chats_raw if c.get("engine") != "claude_code"),
            "claudeRecentChatsTotal": sum(1 for c in idle_chats_raw if c.get("engine") == "claude_code"),
            "archivedChatsTotal": len(archived_list),
            "projects": projects_payload,
            "chatColors": colors,
            "chatDone": done_map,
            "walkTalkActive": self._walk_talk_active,
            "walkTalkSeq": self._walk_talk_seq,
        }
        now_ms = int(time.time() * 1000)
        if self._latest_phone_open_req and (now_ms - self._latest_phone_open_at_ms) < 30_000:
            payload["phoneOpenRequest"] = self._latest_phone_open_req
        return payload

    # -----------------------------------------------------------------------
    # Authentication & Proxy Safety
    # -----------------------------------------------------------------------

    def _is_authorized(
        self,
        headers: Dict[str, str],
        query: Dict[str, str],
        peer_ip: str,
    ) -> bool:
        expected = self.cfg.auth_token
        if not expected:
            return False

        auth_hdr = headers.get("authorization", "")
        if auth_hdr.lower().startswith("bearer "):
            tok = auth_hdr[7:].strip()
            if constant_time_equals(tok, expected):
                return True

        x_tok = headers.get("x-bridge-token", "").strip()
        if x_tok and constant_time_equals(x_tok, expected):
            return True

        q_tok = query.get("token", "").strip()
        if q_tok and constant_time_equals(q_tok, expected):
            return True

        # Optional loopback trust ONLY when direct (zero reverse-proxy headers)
        has_proxy_hdr = any(
            h in headers
            for h in ("x-forwarded-for", "x-real-ip", "forwarded", "cf-connecting-ip", "cf-ray", "x-forwarded-host")
        )
        if self.cfg.trust_loopback_without_token and not has_proxy_hdr and peer_ip in ("127.0.0.1", "::1"):
            host_hdr = headers.get("host", "").split(":", 1)[0].strip().lower()
            if host_hdr in ("", "localhost", "127.0.0.1", "[::1]"):
                return True
        return False

    # -----------------------------------------------------------------------
    # Git Diff & Voice Helpers
    # -----------------------------------------------------------------------

    async def _compute_git_diff(self, chat_id: str, project_id: str) -> Dict[str, Any]:
        ws: Optional[Path] = None
        if ClaudeCodeCloudManager.is_claude_chat_id(chat_id):
            cc_s = self.claude.sessions.get(chat_id)
            if cc_s and cc_s.workspace_path.is_dir():
                ws = cc_s.workspace_path
            else:
                cc_disk = self.claude.load_disk_conversations().get(chat_id)
                if cc_disk and cc_disk.get("cwd") and Path(str(cc_disk["cwd"])).is_dir():
                    ws = Path(str(cc_disk["cwd"]))
        else:
            sess = self.sessions.sessions.get(chat_id)
            ws = sess.workspace_path if sess else None
        if ws is None or not ws.is_dir():
            loc = self.store.list_local_conversations().get(chat_id)
            if loc and loc.get("workspace_path") and Path(str(loc["workspace_path"])).is_dir():
                ws = Path(str(loc["workspace_path"]))
        if ws is None or not ws.is_dir():
            proj = self.catalog.resolve_project(project_id)
            ws = proj.workspace_path
        if not ws.is_dir():
            return {"ok": False, "error": "Workspace directory not found"}

        async def _git(*args: str) -> Tuple[int, str]:
            p = await asyncio.create_subprocess_exec(
                "git",
                "-C",
                str(ws),
                *args,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            out_b, _ = await asyncio.wait_for(p.communicate(), timeout=8.0)
            return p.returncode or 0, out_b.decode("utf-8", errors="replace")

        rc, branch_out = await _git("rev-parse", "--abbrev-ref", "HEAD")
        if rc != 0:
            return {"ok": False, "workspacePath": str(ws), "error": "Not a git repository"}

        _, porcelain = await _git("status", "--porcelain")
        files: List[Dict[str, str]] = []
        for line in porcelain.splitlines():
            if len(line) >= 4:
                st = line[:2].strip() or "M"
                path = line[3:].strip()
                files.append({"status": st, "path": path})

        _, stat_out = await _git("diff", "--stat", "HEAD")
        _, diff_out = await _git("diff", "HEAD")
        if len(diff_out) > 180_000:
            diff_out = diff_out[:180_000] + "\n... [diff truncated at 180 KB] ...\n"

        return {
            "ok": True,
            "branch": branch_out.strip(),
            "workspacePath": str(ws),
            "files": files,
            "stat": stat_out.strip(),
            "diff": diff_out,
        }

    async def _transcribe_audio_bytes(self, audio_bytes: bytes, ext: str, lang: str) -> Tuple[Optional[str], Optional[str]]:
        return await CLOUD_VOICE_TRANSCRIBER.transcribe_audio_bytes(audio_bytes, ext, lang)

    def _save_upload(self, raw_filename: str, body: bytes) -> Tuple[Path, str]:
        safe_name = Path(urllib.parse.unquote(raw_filename or "attachment.bin")).name
        safe_name = safe_name.replace("/", "_").replace("..", "_") or "attachment.bin"
        uploads_dir = self.cfg.data_dir / "uploads"
        uploads_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(uploads_dir, 0o700)
        except OSError:
            pass
        dest = uploads_dir / f"{int(time.time())}_{uuid.uuid4().hex[:6]}_{safe_name}"
        dest.write_bytes(body)
        try:
            os.chmod(dest, 0o600)
        except OSError:
            pass
        return dest, safe_name

    # -----------------------------------------------------------------------
    # HTTP Request Router
    # -----------------------------------------------------------------------

    async def route_http_once(
        self,
        method: str,
        path: str,
        query: Dict[str, str],
        headers: Dict[str, str],
        body: bytes,
        peer_ip: str,
    ) -> HttpResult:
        """`route_http`, but a repeated send gets the first result, see `IdempotencyLedger`."""

        async def operation() -> HttpResult:
            return await self.route_http(
                method=method, path=path, query=query, headers=headers, body=body, peer_ip=peer_ip
            )

        scope = IdempotencyLedger.scope(method, path, headers.get("idempotency-key", ""))
        if scope is None or not self._is_authorized(headers, query, peer_ip):
            return await operation()
        return await self._send_ledger.run(scope, operation)

    async def route_http(
        self,
        method: str,
        path: str,
        query: Dict[str, str],
        headers: Dict[str, str],
        body: bytes,
        peer_ip: str,
    ) -> Tuple[int, str, bytes, str, Optional[str], Optional[str]]:
        """Return `(status_code, status_text, body_bytes, content_type, etag, cache_control)`."""

        def _json(obj: Any, code: int = 200, text: str = "OK", enable_etag: bool = False) -> Tuple[int, str, bytes, str, Optional[str], Optional[str]]:
            raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            tag = compute_fnv1a_etag(raw) if enable_etag else None
            return (code, text, raw, "application/json; charset=utf-8", tag, None)

        if method == "OPTIONS":
            return (204, "No Content", b"", "text/plain; charset=utf-8", None, None)

        if method == "GET" and path in ("/", "/index.html"):
            return (200, "OK", MOBILE_WEB_DASHBOARD_HTML.encode("utf-8"), "text/html; charset=utf-8", None, "no-cache")

        if not self._is_authorized(headers, query, peer_ip):
            return _json(
                {"ok": False, "error": "Authorization required (provide valid Bearer token)"},
                401,
                "Unauthorized",
            )

        # GET /api/health (and /health) matching WatchBridgeServer
        if method == "GET" and path in ("/api/health", "/health"):
            return _json(
                {
                    "ok": True,
                    "service": "agy-linux-bridge",
                    "port": int(self.cfg.port),
                    "pid": os.getpid(),
                    "hostName": self.cfg.host_name,
                    "runtimeRole": "cloud",
                    "isCloudRuntime": True,
                    "sseClients": len(self._sse_clients),
                    "timestampMs": int(time.time() * 1000),
                }
            )

        # GET /api/ping
        if method == "GET" and path == "/api/ping":
            return _json(
                {
                    "ok": True,
                    "hostName": self.cfg.host_name,
                    "tunnelURL": self.cfg.public_url,
                    "mode": "hetzner-linux-bridge",
                    "runtimeRole": "cloud",
                    "isCloudRuntime": True,
                    "cloudFallbackURL": self.cfg.public_url,
                    "timestamp": utc_now_iso(),
                }
            )

        # POST /api/live-activity/token (Register iOS ActivityKit APNs push-to-update token)
        if method == "POST" and path == "/api/live-activity/token":
            try:
                payload = json.loads(body.decode("utf-8") or "{}")
            except Exception:
                payload = {}
            raw_tok = str(payload.get("token") or "").strip()
            if len(raw_tok) < 32:
                return _json({"ok": False, "error": "Missing valid Live Activity token"}, 400, "Bad Request")
            tok_file = Path(self.cfg.data_dir) / "live_activity_tokens.json"
            tok_file.parent.mkdir(parents=True, exist_ok=True)
            try:
                existing = json.loads(tok_file.read_text(encoding="utf-8")) if tok_file.exists() else {}
            except Exception:
                existing = {}
            existing[raw_tok] = {
                "token": raw_tok,
                "bundleId": str(payload.get("bundleId") or "com.solotounicorn.AntigravityRemote"),
                "env": str(payload.get("env") or "production"),
                "updatedAt": utc_now_iso(),
            }
            tok_file.write_text(json.dumps(existing, indent=2), encoding="utf-8")
            try:
                os.chmod(tok_file, 0o600)
            except Exception:
                pass
            return _json({"ok": True, "registered": True})

        # GET /api/status (supports ?lite=1 for <3 KB Watch & Widget timeline fetches)
        if method == "GET" and path == "/api/status":
            is_lite = str(query.get("lite") or "").lower() in ("1", "true")
            return _json(self.build_status_payload(lite=is_lite))

        # POST /api/phone/open-chat
        if method == "POST" and path == "/api/phone/open-chat":
            payload = self._json_body(body)
            chat_id = str(payload.get("chatId") or "").strip()
            if not chat_id:
                return _json({"ok": False, "error": "Missing chatId"}, status=400)
            now_ms = int(time.time() * 1000)
            self._phone_open_seq += 1
            self._latest_phone_open_req = {
                "seq": self._phone_open_seq,
                "chatId": chat_id,
                "projectId": str(payload.get("projectId") or ""),
                "title": str(payload.get("title") or ""),
                "category": str(payload.get("category") or ""),
                "badge": str(payload.get("badge") or ""),
                "tsMs": now_ms,
            }
            self._latest_phone_open_at_ms = now_ms
            self.schedule_sse_broadcast()
            return _json({"ok": True, "seq": self._phone_open_seq})

        # GET /api/chat-colors
        if method == "GET" and path == "/api/chat-colors":
            colors, ts_map = self.store.get_colors()
            return _json({"ok": True, "colors": colors, "updatedAtMs": ts_map})

        # GET /api/chat-done
        if method == "GET" and path == "/api/chat-done":
            done_map, ts_map = self.store.get_done_states()
            return _json({"ok": True, "done": done_map, "updatedAtMs": ts_map})

        # GET /api/recent-chats?offset=0&limit=40&q=...&engine=antigravity|claude_code
        if method == "GET" and path == "/api/recent-chats":
            offset = max(0, int(query.get("offset", "0") or 0))
            limit = max(1, min(int(query.get("limit", "40") or 40), 200))
            q = (query.get("q") or "").strip().lower()
            raw_eng = (query.get("engine") or "").strip().lower()
            eng_filter = "antigravity" if raw_eng in ("antigravity", "agy") else ("claude_code" if raw_eng in ("claude_code", "claude") else "")
            non_archived, _, _ = self._collect_all_chats()
            idle = [
                c
                for c in non_archived
                if (c["phase"] == "idle" if q else self._is_recent_visible_idle(c))
            ]
            if eng_filter:
                idle = [
                    c
                    for c in idle
                    if ((c.get("engine") == "claude_code") if eng_filter == "claude_code" else (c.get("engine") != "claude_code"))
                ]
            if q:
                idle = [c for c in idle if q in c["title"].lower() or q in c["projectName"].lower()]
            page = [self._strip_internal_fields(c) for c in idle[offset : offset + limit]]
            return _json(
                {
                    "ok": True,
                    "chats": page,
                    "total": len(idle),
                    "offset": offset,
                    "limit": limit,
                    "hasMore": (offset + len(page)) < len(idle),
                }
            )

        # GET /api/archived-chats?offset=0&limit=40&q=...&engine=antigravity|claude_code
        if method == "GET" and path == "/api/archived-chats":
            offset = max(0, int(query.get("offset", "0") or 0))
            limit = max(1, min(int(query.get("limit", "40") or 40), 200))
            q = (query.get("q") or "").strip().lower()
            raw_eng = (query.get("engine") or "").strip().lower()
            eng_filter = "antigravity" if raw_eng in ("antigravity", "agy") else ("claude_code" if raw_eng in ("claude_code", "claude") else "")
            _, archived_list, _ = self._collect_all_chats()
            if eng_filter:
                archived_list = [
                    c
                    for c in archived_list
                    if ((c.get("engine") == "claude_code") if eng_filter == "claude_code" else (c.get("engine") != "claude_code"))
                ]
            if q:
                archived_list = [c for c in archived_list if q in c["title"].lower() or q in c["projectName"].lower()]
            page = [self._strip_internal_fields(c) for c in archived_list[offset : offset + limit]]
            return _json(
                {
                    "ok": True,
                    "chats": page,
                    "total": len(archived_list),
                    "offset": offset,
                    "limit": limit,
                    "hasMore": (offset + len(page)) < len(archived_list),
                }
            )

        # GET /api/search?q=...&limit=40&engine=all|antigravity|claude_code&source=all|live|vault
        if method == "GET" and path == "/api/search":
            raw_q = query.get("q", query.get("query", ""))
            try:
                s_limit = max(1, min(int(query.get("limit", "40") or 40), SEARCH_MAX_RESULTS))
            except ValueError:
                s_limit = 40
            raw_eng = (query.get("engine") or "all").strip().lower()
            s_engine = (
                "claude_code"
                if raw_eng in ("claude_code", "claude")
                else ("antigravity" if raw_eng in ("antigravity", "agy") else "all")
            )
            raw_src = (query.get("source") or "all").strip().lower()
            s_source = raw_src if raw_src in ("live", "vault") else "all"
            # No ETag: `tookMs` is measured per call, so every body would hash differently anyway.
            return _json(await self.search_chats(raw_q, s_limit, s_engine, s_source))

        # GET /api/commands?projectId=...&engine=...
        if method == "GET" and path == "/api/commands":
            pid = query.get("projectId")
            eng = (query.get("engine") or "").strip().lower()
            if eng in ("claude_code", "claude"):
                return _json({"ok": True, "engine": "claude_code", "commands": self.claude.discover_slash_commands(pid)})
            return _json(
                {
                    "ok": True,
                    "engine": "antigravity",
                    "commands": self.catalog.discover_slash_commands(pid),
                    "claudeCommands": self.claude.discover_slash_commands(pid),
                }
            )

        # GET /api/models?engine=...
        if method == "GET" and path == "/api/models":
            force = query.get("refresh") == "1"
            eng = (query.get("engine") or "").strip().lower()
            if eng in ("claude_code", "claude"):
                cc_res = await self.claude.fetch_available_models(force_refresh=force)
                return _json(
                    {
                        "ok": bool(cc_res.get("ok", True)),
                        "engine": "claude_code",
                        "currentModel": cc_res["currentModel"],
                        "permissionMode": cc_res["permissionMode"],
                        "models": cc_res["models"],
                    }
                )
            agy_res, cc_res = await asyncio.gather(
                self.sessions.fetch_available_models(force_refresh=force),
                self.claude.fetch_available_models(force_refresh=force),
            )
            merged = dict(agy_res)
            merged["claudeAvailable"] = self.claude.is_available()
            merged["claudeCurrentModel"] = cc_res["currentModel"]
            merged["claudePermissionMode"] = cc_res["permissionMode"]
            merged["claudeModels"] = cc_res["models"]
            return _json(merged)

        # POST /api/engine/select
        if method == "POST" and path == "/api/engine/select":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                obj = {}
            raw_eng = str(obj.get("engine") or "").strip()
            if not raw_eng:
                return _json({"ok": False, "error": "Expected JSON {engine}"}, 400, "Bad Request")
            chosen = self.claude.set_default_engine(raw_eng)
            return _json({"ok": True, "defaultEngine": chosen})

        # POST /api/model/select
        if method == "POST" and path == "/api/model/select":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                obj = {}
            model = str(obj.get("model") or "").strip()
            if not model:
                return _json({"ok": False, "error": "Expected JSON {model}"}, 400, "Bad Request")
            eng = str(obj.get("engine") or query.get("engine") or "").strip().lower()
            perm_mode = obj.get("permissionMode") if isinstance(obj.get("permissionMode"), str) else None
            if eng in ("claude_code", "claude"):
                return _json(await self.claude.select_model(model, permission_mode=perm_mode))
            res = self.sessions.select_model(model)
            res["engine"] = "antigravity"
            return _json(res)

        # GET /api/account
        if method == "GET" and path == "/api/account":
            force = query.get("refresh") == "1"
            return _json(await self.sessions.fetch_account_status(force_refresh=force))

        # GET /api/analytics
        if method == "GET" and path == "/api/analytics":
            days = int(query.get("days", "7") or 7)
            force = query.get("refresh") == "1"
            payload = self.inspector.build_analytics_payload(
                days=days,
                local_convos=self.store.list_local_conversations(),
                force_refresh=force,
            )
            return _json(payload)

        # GET /api/analytics/export
        if method == "GET" and path == "/api/analytics/export":
            days = int(query.get("days", "30") or 30)
            fmt = (query.get("format") or "json").lower()
            payload = self.inspector.build_analytics_payload(
                days=days,
                local_convos=self.store.list_local_conversations(),
                force_refresh=True,
            )
            if fmt == "csv":
                lines = ["date,weekday,newChats,activeChats,userMessages,assistantMessages,totalMessages,toolSteps,totalTokens"]
                for d in payload.get("daily") or []:
                    lines.append(
                        f"{d['date']},{d['weekday']},{d['newChats']},{d['activeChats']},"
                        f"{d['userMessages']},{d['assistantMessages']},{d['totalMessages']},{d['toolSteps']},{d['totalTokens']}"
                    )
                return (200, "OK", ("\n".join(lines) + "\n").encode("utf-8"), "text/csv; charset=utf-8", None, None)
            return _json(payload)

        # Local Ports & Dev Preview Tunnels
        if method == "GET" and path == "/api/local-ports":
            inc_sys = query.get("all") in ("1", "true")
            ports = self.dev_tunnels.list_ports(include_system=inc_sys)
            dev_ports = self.dev_tunnels.list_ports(include_system=False)
            return _json(
                {
                    "ok": True,
                    "ports": ports,
                    "devCount": len(dev_ports),
                    "totalCount": len(ports),
                    "activeTunnelCount": len(self.dev_tunnels.active_tunnels()),
                    "timestamp": utc_now_iso(),
                }
            )

        if method == "GET" and path == "/api/dev-tunnels":
            return _json({"ok": True, "tunnels": self.dev_tunnels.active_tunnels()})

        if method == "POST" and path == "/api/dev-tunnel":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
                port = int(obj.get("port"))
            except Exception:
                return _json({"ok": False, "error": "Missing or invalid port"}, 400, "Bad Request")
            res = await self.dev_tunnels.open_tunnel(port)
            return _json(res, 200 if res.get("ok") else 502, "OK" if res.get("ok") else "Bad Gateway")

        if method == "POST" and path == "/api/dev-tunnel/stop":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
                port = int(obj.get("port"))
            except Exception:
                return _json({"ok": False, "error": "Missing or invalid port"}, 400, "Bad Request")
            await self.dev_tunnels.close_tunnel(port)
            return _json({"ok": True, "port": port})

        # Apple Shortcuts Endpoints
        if method == "GET" and path == "/api/shortcuts/list":
            non_archived, _, _ = self._collect_all_chats()
            out_dict: Dict[str, str] = {}
            icons = {"waitingForUser": "🟠", "running": "🔵", "backgroundTask": "🟣", "completed": "🟢", "idle": "⚪"}
            for idx, c in enumerate(non_archived[:12]):
                ic = icons.get(c["phase"], "⚪")
                short_t = (c["title"][:34] + "...") if len(c["title"]) > 34 else c["title"]
                lbl = f"{ic} [{c['projectName']}] {short_t}"
                if lbl in out_dict:
                    lbl += f" ({idx + 1})"
                out_dict[lbl] = f"{c['id']}|{c['projectId']}"
            if not out_dict:
                out_dict["💤 No available chats"] = ""
            return _json(out_dict)

        if method == "POST" and path == "/api/shortcuts/send":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                obj = {}
            target = str(obj.get("target") or "")
            txt = str(obj.get("text") or "")
            if not target or not txt:
                return _json({"ok": False, "message": "Invalid request format"}, 400, "Bad Request")
            parts = target.split("|", 1)
            cid = parts[0].strip()
            pid = parts[1].strip() if len(parts) > 1 else ""
            if ClaudeCodeCloudManager.is_claude_chat_id(cid):
                res = await self.claude.send_message(chat_id=cid, text=txt, project_id=pid)
            else:
                res = await self.sessions.send_message(chat_id=cid, text=txt, project_id=pid)
            if res.get("ok"):
                return _json({"ok": True, "message": "Sent to Antigravity Cloud"})
            return _json({"ok": False, "message": f"Error: {res.get('error', 'unknown')}"}, 500, "Internal Server Error")

        # Walk-and-Talk Multi-Idea Dispatcher Endpoints
        if method == "GET" and path == "/api/walk-talk/state":
            after_seq = int(query.get("after", "0") or 0)
            events = [e for e in self._walk_talk_events if e["seq"] > after_seq]
            return _json(
                {
                    "ok": True,
                    "active": self._walk_talk_active,
                    "seq": self._walk_talk_seq,
                    "events": events,
                }
            )

        if method == "POST" and path == "/api/walk-talk/start":
            self._walk_talk_active = True
            self.schedule_sse_broadcast()
            return _json({"ok": True, "active": True, "seq": self._walk_talk_seq})

        if method == "POST" and path == "/api/walk-talk/stop":
            self._walk_talk_active = False
            self.schedule_sse_broadcast()
            return _json({"ok": True, "active": False, "seq": self._walk_talk_seq})

        if method == "POST" and path == "/api/walk-talk/turn":
            ctype = headers.get("content-type", "").lower()
            text_val = ""
            if "application/json" in ctype:
                try:
                    text_val = str((json.loads(body.decode("utf-8")) or {}).get("text") or "").strip()
                except Exception:
                    text_val = ""
            elif body:
                ext = "wav" if "wav" in ctype else "m4a"
                t_res, t_err = await self._transcribe_audio_bytes(body, ext, query.get("lang", "en-US"))
                if not t_res:
                    return _json({"ok": False, "error": t_err or "Speech not recognized"}, 422, "Unprocessable Entity")
                text_val = t_res
            if not text_val:
                return _json({"ok": False, "error": "Empty utterance"}, 422, "Unprocessable Entity")
            res = await self.sessions.create_chat(project_id="", text=text_val)
            self._walk_talk_seq += 1
            ev = {"seq": self._walk_talk_seq, "text": text_val, "chatId": res.get("chatId", ""), "timestamp": utc_now_iso()}
            self._walk_talk_events = (self._walk_talk_events + [ev])[-30:]
            return _json({"ok": bool(res.get("ok")), "seq": self._walk_talk_seq, "chatId": res.get("chatId"), "transcript": text_val})

        if (method in ("GET", "POST")) and path == "/api/voice/summon":
            return _json({"ok": True, "message": "Cloud bridge is headless; use mobile voice or Walk-and-Talk"})

        if method == "POST" and path == "/api/voice/new-chat":
            txt = ""
            try:
                txt = str((json.loads(body.decode("utf-8")) or {}).get("text") or "").strip()
            except Exception:
                txt = body.decode("utf-8", errors="replace").strip()
            if not txt:
                return _json({"ok": False, "error": "Empty voice prompt"}, 422, "Unprocessable Entity")
            res = await self.sessions.create_chat(project_id="", text=txt)
            if res.get("ok"):
                return _json({"ok": True, "project": "Global", "chatId": res.get("chatId"), "text": txt})
            return _json({"ok": False, "error": res.get("error", "Failed")}, 422, "Unprocessable Entity")

        # POST /api/chat/new & Alias POST /api/project/{pid}/create-chat
        if method == "POST" and path == "/api/chat/new":
            try:
                obj = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                return _json({"ok": False, "error": "Invalid JSON body, expected {text, projectId}"}, 400, "Bad Request")
            if not isinstance(obj, dict) or not isinstance(obj.get("text"), str):
                return _json({"ok": False, "error": "Invalid JSON body, expected {text, projectId}"}, 400, "Bad Request")
            pid = str(obj.get("projectId") or "")
            model = obj.get("model") if isinstance(obj.get("model"), str) else None
            raw_eng = str(obj.get("engine") or query.get("engine") or "").strip().lower()
            perm_mode = obj.get("permissionMode") if isinstance(obj.get("permissionMode"), str) else None
            use_claude = raw_eng in ("claude_code", "claude") or (not raw_eng and self.claude.default_engine == "claude_code")
            if use_claude:
                res = await self.claude.create_chat(project_id=pid, text=obj["text"], model=model, permission_mode=perm_mode)
            else:
                res = await self.sessions.create_chat(project_id=pid, text=obj["text"], model=model)
                if res.get("ok"):
                    res["engine"] = "antigravity"
            return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

        if method == "POST" and path == "/api/chat/new/voice":
            if not body:
                return _json({"ok": False, "error": "Empty audio file"}, 400, "Bad Request")
            txt, err = await self._transcribe_audio_bytes(body, "m4a", query.get("lang", "en-US"))
            if not txt:
                return _json({"ok": False, "error": err or "Speech not recognized"}, 422, "Unprocessable Entity")
            raw_eng = (query.get("engine") or "").strip().lower()
            use_claude = raw_eng in ("claude_code", "claude") or (not raw_eng and self.claude.default_engine == "claude_code")
            if use_claude:
                res = await self.claude.create_chat(project_id=query.get("projectId", ""), text=txt)
            else:
                res = await self.sessions.create_chat(project_id=query.get("projectId", ""), text=txt)
                if res.get("ok"):
                    res["engine"] = "antigravity"
            return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

        if method == "POST" and path == "/api/chat/new/upload":
            if not body:
                return _json({"ok": False, "error": "Empty file"}, 400, "Bad Request")
            dest, final_name = self._save_upload(query.get("filename", "attachment.bin"), body)
            caption = (query.get("caption") or "").strip()
            auto_send = query.get("autoSend", "1") != "0"
            reset_new = query.get("reset", "1") != "0"
            raw_eng = (query.get("engine") or "").strip().lower()
            use_claude = raw_eng in ("claude_code", "claude") or (not raw_eng and self.claude.default_engine == "claude_code")
            if use_claude:
                if reset_new:
                    self._staged_claude_new_uploads.clear()
                self._staged_claude_new_uploads.append(str(dest))
                if not auto_send:
                    return _json({"ok": True, "engine": "claude_code", "staged": True, "filename": final_name})
                all_paths = list(self._staged_claude_new_uploads)
                self._staged_claude_new_uploads.clear()
                res = await self.claude.create_chat(
                    project_id=query.get("projectId", ""),
                    text=caption or "Inspect the attached file.",
                    model=query.get("model") or None,
                    attachment_paths=all_paths,
                )
                if res.get("ok"):
                    return _json({"ok": True, "chatId": res.get("chatId", ""), "engine": "claude_code", "filename": final_name})
                return _json({"ok": False, "error": res.get("error", "Failed to attach file in Claude Code")}, 500, "Internal Server Error")

            prompt = f"{caption}\n\nAttached file saved on server at: `{dest}` (inspect with `read_file`).".strip()
            res = await self.sessions.create_chat(
                project_id=query.get("projectId", ""),
                text=prompt,
                model=query.get("model") or None,
            )
            if res.get("ok"):
                return _json({"ok": True, "chatId": res.get("chatId", ""), "engine": "antigravity", "filename": final_name})
            return _json({"ok": False, "error": res.get("error", "Failed to attach file")}, 500, "Internal Server Error")

        # POST /api/chats/read-all
        if method == "POST" and path == "/api/chats/read-all":
            now = time.time()
            non_archived, _, _ = self._collect_all_chats()
            for ch in non_archived:
                if ch.get("phase") == "completed":
                    self.store.mark_seen_completed(str(ch["id"]), now)
            for cid, sess in self.sessions.sessions.items():
                if sess.phase == "completed":
                    sess.phase = "idle"
                self.store.mark_seen_completed(cid, now)
            for cid, cc_s in self.claude.sessions.items():
                if cc_s.phase == "completed":
                    cc_s.phase = "idle"
                self.store.mark_seen_completed(cid, now)
            self.schedule_sse_broadcast()
            st = self.build_status_payload()
            return _json(
                {
                    "ok": True,
                    "activeCount": st["activeCount"],
                    "waitingCount": st["waitingCount"],
                    "completedCount": st["completedCount"],
                }
            )

        # Routes under /api/chat/{id}/{action}
        segments = [s for s in path.split("/") if s]
        if len(segments) == 4 and segments[0] == "api" and segments[1] == "chat":
            chat_id = urllib.parse.unquote(segments[2])
            action = segments[3]
            is_claude_chat = ClaudeCodeCloudManager.is_claude_chat_id(chat_id)

            # POST /api/chat/{id}/handoff — 1-Tap Fallback Handoff ("Continue in Claude Code" <-> "Continue in Antigravity")
            if method == "POST" and action == "handoff":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                req_pid = str(obj.get("projectId") or query.get("projectId") or "")
                raw_target = str(obj.get("targetEngine") or query.get("targetEngine") or "").strip().lower()
                extra = str(obj.get("text") or obj.get("prompt") or "").strip()
                model_ov = obj.get("model") if isinstance(obj.get("model"), str) else None

                if raw_target in ("claude_code", "claude"):
                    to_claude = True
                elif raw_target in ("antigravity", "agy"):
                    to_claude = False
                else:
                    to_claude = not is_claude_chat

                non_archived, archived_list, _ = self._collect_all_chats()
                src_chat = next((c for c in (non_archived + archived_list) if c["id"] == chat_id), None)
                eff_pid = req_pid or (str(src_chat.get("projectId") or "") if src_chat else "")
                src_title = (str(src_chat.get("title") or "") if src_chat else "") or "Task continuation"

                if is_claude_chat:
                    src_stream = self.claude.read_transcript_stream(chat_id, limit=8)
                else:
                    app_dir = str(src_chat.get("_app_data_dir") or "") if src_chat else ""
                    src_stream = self.inspector.read_transcript_stream(chat_id, app_data_dir=app_dir, limit=8)
                    s_agy = self.sessions.sessions.get(chat_id)
                    if s_agy:
                        ex_keys = {(m["role"], m["text"].strip()) for m in src_stream["messages"]}
                        for mm in s_agy.in_memory_messages:
                            k = (mm["role"], mm["text"].strip())
                            if k not in ex_keys:
                                src_stream["messages"].append(mm)
                                ex_keys.add(k)
                        if s_agy.agent_error and not src_stream.get("agentError"):
                            src_stream["agentError"] = s_agy.agent_error

                excerpts: List[str] = []
                for m in (src_stream.get("messages") or [])[-8:]:
                    role_lbl = "User" if m.get("role") == "user" else "Previous Agent"
                    raw_t = str(m.get("text") or "").strip()
                    if not raw_t:
                        continue
                    clipped = (raw_t[:900] + "...") if len(raw_t) > 900 else raw_t
                    excerpts.append(f"[{role_lbl}]:\n{clipped}")

                src_engine_lbl = "Claude Code" if is_claude_chat else "Antigravity"
                parts_out = [
                    f'Continue this task seamlessly from the previous {src_engine_lbl} session ("{src_title}").',
                    "Inspect the current workspace state / git diff first so you do not redo already-completed edits.",
                ]
                err_dict = src_stream.get("agentError")
                if isinstance(err_dict, dict) and err_dict.get("message"):
                    parts_out.append(f"Note: the previous runtime stopped with: {str(err_dict['message'])[:280]}")
                if excerpts:
                    parts_out.append("Recent conversation context:\n" + "\n\n".join(excerpts))
                if extra:
                    parts_out.append(f"User instruction:\n{extra}")
                else:
                    parts_out.append("Pick up right where the previous session left off and finish the requested outcome.")
                handoff_prompt = "\n\n".join(parts_out)

                target_eng_str = "claude_code" if to_claude else "antigravity"
                if to_claude:
                    h_res = await self.claude.create_chat(project_id=eff_pid, text=handoff_prompt, model=model_ov)
                else:
                    h_res = await self.sessions.create_chat(project_id=eff_pid, text=handoff_prompt, model=model_ov)
                if h_res.get("ok"):
                    return _json(
                        {
                            "ok": True,
                            "chatId": h_res.get("chatId", ""),
                            "engine": target_eng_str,
                            "sourceChatId": chat_id,
                        }
                    )
                return _json(
                    {
                        "ok": False,
                        "engine": target_eng_str,
                        "error": h_res.get("error", "Failed to hand off conversation"),
                    },
                    500,
                    "Internal Server Error",
                )

            if method == "GET" and action == "messages":
                if query.get("prefetch") != "1":
                    self.store.mark_seen_completed(chat_id)
                    if is_claude_chat:
                        cc_hit = self.claude.sessions.get(chat_id)
                        if cc_hit and cc_hit.phase == "completed":
                            cc_hit.phase = "idle"
                            self.schedule_sse_broadcast()
                    else:
                        sess_hit = self.sessions.sessions.get(chat_id)
                        if sess_hit and sess_hit.phase == "completed":
                            sess_hit.phase = "idle"
                            self.schedule_sse_broadcast()

                limit = max(1, min(int(query.get("limit", "14") or 14), 50))
                non_archived, archived_list, _ = self._collect_all_chats()
                chat_obj = next((c for c in (non_archived + archived_list) if c["id"] == chat_id), None)

                if is_claude_chat:
                    cc_stream = self.claude.read_transcript_stream(chat_id, limit=limit)
                    cc_payload: Dict[str, Any] = {
                        "ok": True,
                        "chatId": chat_id,
                        "engine": "claude_code",
                        "messages": cc_stream["messages"],
                        "liveThinking": cc_stream["liveThinking"],
                        "liveTools": cc_stream["liveTools"],
                        "queuedMessages": cc_stream["queuedMessages"],
                        "pendingQuestions": cc_stream["pendingQuestions"],
                    }
                    if chat_obj:
                        cc_payload["chat"] = self._strip_internal_fields(chat_obj)
                    if cc_stream.get("agentError"):
                        cc_payload["agentError"] = cc_stream["agentError"]
                    return _json(cc_payload, enable_etag=True)

                app_dir = str(chat_obj.get("_app_data_dir") or "") if chat_obj else ""
                disk_stream = self.inspector.read_transcript_stream(chat_id, app_data_dir=app_dir, limit=limit)
                messages = list(disk_stream["messages"])

                sess = self.sessions.sessions.get(chat_id)
                if sess:
                    # Append any live in-memory messages not yet flushed to disk transcript.jsonl
                    existing_keys = {(m["role"], m["text"].strip()) for m in messages}
                    for mem_m in sess.in_memory_messages:
                        k = (mem_m["role"], mem_m["text"].strip())
                        if k not in existing_keys:
                            messages.append(mem_m)
                            existing_keys.add(k)
                    messages = messages[-limit:]

                pending_qs = (sess.pending_questions if (sess and sess.pending_questions) else None) or disk_stream["pendingQuestions"]
                agent_err = (sess.agent_error if (sess and sess.agent_error) else None) or (
                    None if (sess and sess.turn_active) else disk_stream["agentError"]
                )

                payload: Dict[str, Any] = {
                    "ok": True,
                    "chatId": chat_id,
                    "engine": "antigravity",
                    "messages": messages,
                    "liveThinking": sess.live_thinking if sess else "",
                    "liveTools": sess.live_tools if sess else [],
                    "queuedMessages": sess.queued_messages if sess else [],
                    "pendingQuestions": pending_qs,
                }
                if chat_obj:
                    payload["chat"] = self._strip_internal_fields(chat_obj)
                if agent_err:
                    payload["agentError"] = agent_err
                return _json(payload, enable_etag=True)

            if method == "POST" and action == "read":
                self.store.mark_seen_completed(chat_id)
                if is_claude_chat:
                    cc_s = self.claude.sessions.get(chat_id)
                    if cc_s and cc_s.phase == "completed":
                        cc_s.phase = "idle"
                else:
                    sess = self.sessions.sessions.get(chat_id)
                    if sess and sess.phase == "completed":
                        sess.phase = "idle"
                self.schedule_sse_broadcast()
                st = self.build_status_payload()
                return _json(
                    {
                        "ok": True,
                        "chatId": chat_id,
                        "activeCount": st["activeCount"],
                        "waitingCount": st["waitingCount"],
                        "completedCount": st["completedCount"],
                    }
                )

            if method == "GET" and action == "media":
                raw_path = query.get("path", "")
                if not raw_path:
                    return _json({"ok": False, "error": "Missing path parameter"}, 400, "Bad Request")
                ws_override: Optional[Path] = None
                if is_claude_chat:
                    cc_s = self.claude.sessions.get(chat_id)
                    if cc_s:
                        ws_override = cc_s.workspace_path
                    else:
                        cc_d = self.claude.load_disk_conversations().get(chat_id)
                        if cc_d and cc_d.get("cwd"):
                            ws_override = Path(str(cc_d["cwd"]))
                else:
                    sess = self.sessions.sessions.get(chat_id)
                    ws_override = sess.workspace_path if sess else None
                resolved = self.inspector.resolve_allowed_media_file(
                    chat_id,
                    raw_path,
                    workspace_path=ws_override,
                )
                if not resolved:
                    return _json({"ok": False, "error": "Media file not found or forbidden"}, 404, "Not Found")
                f_path, mime = resolved
                data = f_path.read_bytes()
                return (200, "OK", data, mime, compute_fnv1a_etag(data), "private, max-age=3600")

            if method == "POST" and action == "send":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    return _json({"ok": False, "error": "Invalid JSON body, expected {text}"}, 400, "Bad Request")
                if not isinstance(obj, dict) or not isinstance(obj.get("text"), str):
                    return _json({"ok": False, "error": "Invalid JSON body, expected {text}"}, 400, "Bad Request")
                force = obj.get("forceSend")
                force_bool = bool(force) if force is not None else None
                if is_claude_chat:
                    staged = self._staged_claude_chat_uploads.pop(chat_id, [])
                    res = await self.claude.send_message(
                        chat_id=chat_id,
                        text=obj["text"],
                        project_id=str(obj.get("projectId") or ""),
                        model=obj.get("model") if isinstance(obj.get("model"), str) else None,
                        force_send=force_bool,
                        attachment_paths=staged or None,
                    )
                else:
                    res = await self.sessions.send_message(
                        chat_id=chat_id,
                        text=obj["text"],
                        project_id=str(obj.get("projectId") or ""),
                        model=obj.get("model") if isinstance(obj.get("model"), str) else None,
                        force_send=force_bool,
                    )
                return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

            if method == "POST" and action == "voice":
                if not body:
                    return _json({"ok": False, "error": "Empty audio file"}, 400, "Bad Request")
                txt, err = await self._transcribe_audio_bytes(body, "m4a", query.get("lang", "en-US"))
                if not txt:
                    return _json({"ok": False, "error": err or "Speech not recognized"}, 422, "Unprocessable Entity")
                if query.get("transcribeOnly") == "1":
                    return _json({"ok": True, "chatId": chat_id, "text": txt, "transcribedOnly": True})
                cmd_prefix = (query.get("command") or "").strip().strip("/")
                final_prompt = f"/{cmd_prefix} {txt}" if cmd_prefix else txt
                if is_claude_chat:
                    cc_s = self.claude.sessions.get(chat_id)
                    if cc_s and cc_s.pending_control:
                        ans_res = await self.claude.answer_question(
                            chat_id,
                            [{"optionIndices": [], "writeIn": txt, "skip": False}],
                            "submit",
                        )
                        if ans_res.get("ok"):
                            return _json({"ok": True, "chatId": chat_id, "text": txt})
                    res = await self.claude.send_message(
                        chat_id=chat_id,
                        text=final_prompt,
                        project_id=query.get("projectId", ""),
                        force_send=True if query.get("forceSend") == "1" else None,
                    )
                else:
                    res = await self.sessions.send_message(
                        chat_id=chat_id,
                        text=final_prompt,
                        project_id=query.get("projectId", ""),
                        force_send=True if query.get("forceSend") == "1" else None,
                    )
                if res.get("ok"):
                    return _json({"ok": True, "chatId": chat_id, "text": final_prompt})
                return _json({"ok": False, "text": final_prompt, "error": res.get("error", "Failed")}, 500, "Internal Server Error")

            if method == "POST" and action == "upload":
                if not body:
                    return _json({"ok": False, "error": "Empty file"}, 400, "Bad Request")
                dest, final_name = self._save_upload(query.get("filename", "attachment.bin"), body)
                caption = (query.get("caption") or "").strip()
                auto_send = query.get("autoSend", "1") != "0"
                if is_claude_chat:
                    bucket = self._staged_claude_chat_uploads.setdefault(chat_id, [])
                    bucket.append(str(dest))
                    if not auto_send:
                        return _json({"ok": True, "chatId": chat_id, "engine": "claude_code", "staged": True, "filename": final_name})
                    all_p = list(self._staged_claude_chat_uploads.pop(chat_id, []))
                    res = await self.claude.send_message(
                        chat_id=chat_id,
                        text=caption or "Inspect the attached file.",
                        project_id=query.get("projectId", ""),
                        model=query.get("model") or None,
                        force_send=True if query.get("forceSend") == "1" else None,
                        attachment_paths=all_p,
                    )
                    if res.get("ok"):
                        return _json({"ok": True, "chatId": chat_id, "engine": "claude_code", "filename": final_name})
                    return _json({"ok": False, "error": res.get("error", "Failed to attach file")}, 500, "Internal Server Error")

                prompt = f"{caption}\n\nAttached file saved on server at: `{dest}` (inspect with `read_file`).".strip()
                res = await self.sessions.send_message(
                    chat_id=chat_id,
                    text=prompt,
                    project_id=query.get("projectId", ""),
                    model=query.get("model") or None,
                    force_send=True if query.get("forceSend") == "1" else None,
                )
                if res.get("ok"):
                    return _json({"ok": True, "chatId": chat_id, "engine": "antigravity", "filename": final_name})
                return _json({"ok": False, "error": res.get("error", "Failed to attach file")}, 500, "Internal Server Error")

            if method == "POST" and action == "answer":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    return _json({"ok": False, "error": "Invalid JSON body"}, 400, "Bad Request")
                pid = str(obj.get("projectId") or "")
                ans_action = str(obj.get("action") or "submit")
                items: List[Dict[str, Any]] = []
                if isinstance(obj.get("answers"), list):
                    items = [x for x in obj["answers"] if isinstance(x, dict)]
                elif isinstance(obj.get("optionIndex"), int):
                    items = [{"optionIndices": [obj["optionIndex"]], "writeIn": "", "skip": False}]
                elif isinstance(obj.get("writeIn"), str) and obj["writeIn"]:
                    items = [{"optionIndices": [], "writeIn": obj["writeIn"], "skip": False}]
                question_id = str(obj.get("questionId") or "").strip()
                has_answer = any(a.get("skip") or a.get("optionIndices") or str(a.get("writeIn") or "").strip() for a in items)
                if question_id and ans_action == "submit" and not has_answer:
                    # An empty submit used to fall through to an approval.
                    return _json({"ok": False, "error": "No answer selected"}, 400, "Bad Request")
                if is_claude_chat:
                    res = await self.claude.answer_question(chat_id, items, ans_action, question_id)
                else:
                    res = await self.sessions.answer_question(chat_id, pid, items, ans_action, question_id)
                if res.get("code") in QUESTION_REFUSALS:
                    return _json(res, 409, "Conflict")
                return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

            if method == "POST" and action == "stop":
                res = await (self.claude.stop_chat(chat_id) if is_claude_chat else self.sessions.stop_chat(chat_id))
                return _json(res)

            if method == "POST" and action == "retry":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                r_pid = str(obj.get("projectId") or "")
                res = await (
                    self.claude.retry_chat(chat_id, project_id=r_pid)
                    if is_claude_chat
                    else self.sessions.retry_chat(chat_id, project_id=r_pid)
                )
                return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

            if method == "POST" and action == "cancel-queued":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                q_txt = str(obj.get("text") or "")
                res = await (
                    self.claude.cancel_queued_message(chat_id, text=q_txt)
                    if is_claude_chat
                    else self.sessions.cancel_queued_message(chat_id, text=q_txt)
                )
                return _json(res)

            if method == "POST" and action == "send-queued":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                q_pid = str(obj.get("projectId") or "")
                q_txt = str(obj.get("text") or "")
                res = await (
                    self.claude.send_queued_now(chat_id, project_id=q_pid, text=q_txt)
                    if is_claude_chat
                    else self.sessions.send_queued_now(chat_id, project_id=q_pid, text=q_txt)
                )
                return _json(res, 200 if res.get("ok") else 500, "OK" if res.get("ok") else "Internal Server Error")

            if method == "POST" and action == "pin":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                pinned = self.store.set_pinned(chat_id, obj.get("pinned") if isinstance(obj.get("pinned"), bool) else None)
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id, "pinned": pinned})

            if method == "POST" and action == "unpin":
                self.store.set_pinned(chat_id, False)
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id, "pinned": False})

            if method == "POST" and action == "color":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                ts_val = float(obj["ts"]) if isinstance(obj.get("ts"), (int, float)) else None
                applied = self.store.set_chat_color(chat_id, obj.get("color"), updated_at_ms=ts_val)
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id, "color": applied})

            if method == "POST" and action == "done":
                try:
                    obj = json.loads(body.decode("utf-8")) if body else {}
                except Exception:
                    obj = {}
                req_done = bool(obj.get("done", True))
                ts_val = float(obj["ts"]) if isinstance(obj.get("ts"), (int, float)) else None
                applied_done = self.store.set_chat_done(chat_id, req_done, updated_at_ms=ts_val)
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id, "done": applied_done})

            if method == "POST" and action == "archive":
                self.store.set_archived(chat_id, True)
                self.invalidate_search_cache()
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id})

            if method == "POST" and action == "unarchive":
                self.store.set_archived(chat_id, False)
                self.invalidate_search_cache()
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id})

            if method == "POST" and action == "delete":
                if is_claude_chat:
                    await self.claude.stop_chat(chat_id)
                    self.claude.sessions.pop(chat_id, None)
                else:
                    await self.sessions.stop_chat(chat_id)
                    self.sessions.sessions.pop(chat_id, None)
                self.store.set_deleted(chat_id, True)
                self.invalidate_search_cache()
                self.schedule_sse_broadcast()
                return _json({"ok": True, "chatId": chat_id})

            if method == "GET" and action == "artifacts":
                return _json({"ok": True, "chatId": chat_id, "artifacts": self.inspector.list_artifacts(chat_id)})

            if method == "GET" and action == "artifact":
                name = query.get("name", "")
                if not name:
                    return _json({"ok": False, "error": "Missing name parameter"}, 400, "Bad Request")
                content = self.inspector.read_artifact(chat_id, name)
                if content is None:
                    return _json({"ok": False, "error": "Artifact not found"}, 404, "Not Found")
                return _json({"ok": True, "chatId": chat_id, "name": name, "content": content})

            if method == "GET" and action == "diff":
                diff_payload = await self._compute_git_diff(chat_id, query.get("projectId", ""))
                return _json(diff_payload)

            if method == "POST" and action == "open":
                return _json({"ok": True, "chatId": chat_id})

        return _json({"ok": False, "error": "Not found"}, 404, "Not Found")

    # -----------------------------------------------------------------------
    # Raw Asyncio HTTP/1.1 + SSE Connection Handler
    # -----------------------------------------------------------------------

    async def _handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        peer = writer.get_extra_info("peername")
        peer_ip = str(peer[0]) if isinstance(peer, tuple) and peer else "0.0.0.0"

        try:
            while not reader.at_eof():
                try:
                    header_block = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=35.0)
                except (asyncio.TimeoutError, asyncio.IncompleteReadError):
                    break
                except asyncio.LimitOverrunError:
                    break

                header_text = header_block[:-4].decode("latin-1", errors="replace")
                lines = header_text.split("\r\n")
                if not lines:
                    break
                req_parts = lines[0].split(" ")
                if len(req_parts) < 2:
                    break
                method = req_parts[0].upper()
                raw_target = req_parts[1]

                headers: Dict[str, str] = {}
                for hline in lines[1:]:
                    if ":" in hline:
                        k, v = hline.split(":", 1)
                        headers[k.strip().lower()] = v.strip()

                content_len = int(headers.get("content-length", "0") or 0)
                if content_len > 33_554_432:
                    break
                body = b""
                if content_len > 0:
                    try:
                        body = await asyncio.wait_for(reader.readexactly(content_len), timeout=60.0)
                    except (asyncio.TimeoutError, asyncio.IncompleteReadError):
                        break

                parsed_url = urllib.parse.urlsplit(raw_target)
                path = parsed_url.path or "/"
                query = {k: v for k, v in urllib.parse.parse_qsl(parsed_url.query, keep_blank_values=True)}

                # SSE Live Stream: supports BOTH `/api/stream` (iOS/Watch) AND `/api/events`
                if method == "GET" and path in ("/api/stream", "/api/events"):
                    if not self._is_authorized(headers, query, peer_ip):
                        err_b = b'{"ok":false,"error":"Unauthorized"}'
                        writer.write(
                            b"HTTP/1.1 401 Unauthorized\r\n"
                            b"Content-Type: application/json; charset=utf-8\r\n"
                            b"Access-Control-Allow-Origin: *\r\n"
                            + f"Content-Length: {len(err_b)}\r\nConnection: close\r\n\r\n".encode("ascii")
                            + err_b
                        )
                        await writer.drain()
                        break

                    initial_json = json.dumps(self.build_status_payload(), ensure_ascii=False, separators=(",", ":"))
                    sse_head = (
                        "HTTP/1.1 200 OK\r\n"
                        "Content-Type: text/event-stream; charset=utf-8\r\n"
                        "Cache-Control: no-cache\r\n"
                        "Connection: keep-alive\r\n"
                        "Access-Control-Allow-Origin: *\r\n"
                        "X-Accel-Buffering: no\r\n\r\n"
                        f"retry: 2000\nevent: status\ndata: {initial_json}\n\n"
                    ).encode("utf-8")
                    writer.write(sse_head)
                    await writer.drain()
                    self._sse_clients.add(writer)
                    try:
                        # Park connection until client disconnects
                        while True:
                            chunk = await reader.read(256)
                            if not chunk:
                                break
                    finally:
                        self._sse_clients.discard(writer)
                    return

                wants_close = "close" in headers.get("connection", "").lower()
                keep_alive = not wants_close

                try:
                    code, st_text, resp_body, ctype, etag, cache_ctrl = await self.route_http_once(
                        method=method,
                        path=path,
                        query=query,
                        headers=headers,
                        body=body,
                        peer_ip=peer_ip,
                    )
                except Exception as exc:
                    err_payload = json.dumps({"ok": False, "error": f"Internal bridge error: {exc}"}).encode("utf-8")
                    code, st_text, resp_body, ctype, etag, cache_ctrl = (
                        500,
                        "Internal Server Error",
                        err_payload,
                        "application/json; charset=utf-8",
                        None,
                        None,
                    )

                conn_hdr = "keep-alive\r\nKeep-Alive: timeout=30, max=100" if keep_alive else "close"
                if_none_match = headers.get("if-none-match", "").strip()
                if code == 200 and etag and if_none_match in (etag, f"W/{etag}"):
                    not_mod = (
                        f"HTTP/1.1 304 Not Modified\r\n"
                        f"ETag: {etag}\r\n"
                        f"Access-Control-Allow-Origin: *\r\n"
                        f"Access-Control-Allow-Private-Network: true\r\n"
                        f"Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
                        f"Access-Control-Allow-Headers: Content-Type, Authorization, X-Bridge-Token, If-None-Match\r\n"
                        f"Connection: {conn_hdr}\r\n\r\n"
                    ).encode("ascii")
                    writer.write(not_mod)
                    await writer.drain()
                    if not keep_alive:
                        break
                    continue

                extra_hdrs = ""
                if etag:
                    extra_hdrs += f"ETag: {etag}\r\n"
                if cache_ctrl:
                    extra_hdrs += f"Cache-Control: {cache_ctrl}\r\n"

                accepts_gzip = "gzip" in headers.get("accept-encoding", "").lower()
                compressible = ctype.startswith("application/json") or ctype.startswith("text/")
                body_to_send = resp_body
                if accepts_gzip and compressible and len(body_to_send) >= 512:
                    compressed = gzip.compress(body_to_send, compresslevel=5)
                    if len(compressed) < len(body_to_send):
                        body_to_send = compressed
                        extra_hdrs += "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n"

                resp_head = (
                    f"HTTP/1.1 {code} {st_text}\r\n"
                    f"Date: {email.utils.formatdate(usegmt=True)}\r\n"
                    f"Content-Type: {ctype}\r\n"
                    f"Content-Length: {len(body_to_send)}\r\n"
                    f"{extra_hdrs}"
                    f"Access-Control-Allow-Origin: *\r\n"
                    f"Access-Control-Allow-Private-Network: true\r\n"
                    f"Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
                    f"Access-Control-Allow-Headers: Content-Type, Authorization, X-Bridge-Token, If-None-Match\r\n"
                    f"Connection: {conn_hdr}\r\n\r\n"
                ).encode("ascii")

                writer.write(resp_head + body_to_send)
                await writer.drain()
                if not keep_alive:
                    break
        except Exception:
            pass
        finally:
            self._sse_clients.discard(writer)
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    # -----------------------------------------------------------------------
    # Background Loops: SSE Heartbeat, Idle Process Reaper & Zero-QR Beacon
    # -----------------------------------------------------------------------

    async def _sse_heartbeat_loop(self) -> None:
        while True:
            await asyncio.sleep(15.0)
            if not self._sse_clients:
                continue
            stale: List[asyncio.StreamWriter] = []
            for w in list(self._sse_clients):
                try:
                    w.write(b": keepalive\n\n")
                    await asyncio.wait_for(w.drain(), timeout=3.0)
                except Exception:
                    stale.append(w)
            for w in stale:
                self._sse_clients.discard(w)

    async def _idle_reaper_loop(self) -> None:
        while True:
            await asyncio.sleep(60.0)
            await self.sessions.reap_idle_warm_processes()
            await self.claude.reap_idle_warm_processes()

    async def publish_rendezvous_beacon_once(self) -> bool:
        if not self.cfg.public_url or len(self.cfg.auth_token.strip()) < 16:
            return False
        envelope = encrypt_rendezvous_beacon_envelope(
            url=self.cfg.public_url,
            lan=f"127.0.0.1:{self.cfg.port}",
            host=self.cfg.host_name,
            auth_token=self.cfg.auth_token,
        )
        topic = derive_ntfy_rendezvous_topic(self.cfg.auth_token)

        def _post_ntfy() -> bool:
            req = urllib.request.Request(
                f"https://ntfy.sh/{topic}",
                data=envelope.encode("utf-8"),
                method="POST",
                headers={
                    "Title": "Antigravity Cloud Rendezvous",
                    "Priority": "low",
                    "Cache": "yes",
                },
            )
            try:
                with urllib.request.urlopen(req, timeout=8.0) as resp:
                    return 200 <= resp.status < 300
            except Exception:
                return False

        def _patch_gist() -> bool:
            gist_id = self.cfg.rendezvous_gist_id.strip()
            gh_bin = shutil.which("gh")
            if not gist_id or not gh_bin:
                return False
            patch_body = json.dumps({"files": {"agy-rendezvous-v1.json": {"content": envelope}}}).encode("utf-8")
            try:
                res = subprocess.run(
                    [gh_bin, "api", "--method", "PATCH", f"/gists/{gist_id}", "--input", "-"],
                    input=patch_body,
                    capture_output=True,
                    timeout=10.0,
                    check=False,
                )
                return res.returncode == 0
            except Exception:
                return False

        ntfy_ok, gist_ok = await asyncio.gather(
            asyncio.to_thread(_post_ntfy),
            asyncio.to_thread(_patch_gist),
        )
        return bool(ntfy_ok or gist_ok)

    async def _rendezvous_beacon_loop(self) -> None:
        if not self.cfg.publish_rendezvous or not self.cfg.public_url:
            return
        while True:
            await self.publish_rendezvous_beacon_once()
            await asyncio.sleep(2700.0)  # Refresh every 45 minutes matching RemoteTunnelManager

    async def start(self) -> Tuple[str, int]:
        self._server = await asyncio.start_server(
            self._handle_client,
            host=self.cfg.bind_host,
            port=self.cfg.port,
            reuse_address=True,
        )
        sock = self._server.sockets[0]
        bound_host, bound_port = sock.getsockname()[:2]
        self.cfg.port = int(bound_port)
        self._bg_tasks = [
            asyncio.create_task(self._sse_heartbeat_loop()),
            asyncio.create_task(self._idle_reaper_loop()),
            asyncio.create_task(self._rendezvous_beacon_loop()),
        ]
        return str(bound_host), int(bound_port)

    async def stop(self) -> None:
        for t in self._bg_tasks:
            t.cancel()
        self._bg_tasks.clear()
        for w in list(self._sse_clients):
            try:
                w.close()
            except Exception:
                pass
        self._sse_clients.clear()
        if self._server is not None:
            self._server.close()
            await self._server.wait_closed()
            self._server = None
        await self.dev_tunnels.shutdown_all()
        await self.sessions.shutdown_all()
        await self.claude.shutdown_all()
        self.store.close()


def parse_cli_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Headless Linux Antigravity CLI + Google AI Ultra REST/SSE Bridge for iOS & Apple Watch"
    )
    parser.add_argument("--bind", default=None, help="Bind address (default: 127.0.0.1 or $BRIDGE_BIND)")
    parser.add_argument("--port", type=int, default=None, help="TCP port (default: 17389 or $BRIDGE_PORT)")
    parser.add_argument("--host-name", default=None, help="Display host name shown in AntigravityRemote")
    parser.add_argument("--public-url", default=None, help="Public HTTPS URL (e.g. https://agy.example.com)")
    parser.add_argument("--auth-token", default=None, help="Bearer pairing token (or $BRIDGE_AUTH_TOKEN)")
    parser.add_argument("--agy-bin", default=None, help="Path to agy CLI binary")
    parser.add_argument("--claude-bin", default=None, help="Path to claude CLI binary")
    parser.add_argument("--data-dir", default=None, help="Directory for bridge_state.sqlite and uploads")
    parser.add_argument("--print-pairing-uri", action="store_true", help="Print iOS pairing URI and exit")
    return parser.parse_args(argv)


async def _async_main(args: argparse.Namespace) -> int:
    cfg = BridgeConfig.from_env_and_args(args)
    pairing_uri = build_pairing_uri(
        public_url=cfg.public_url or f"http://{cfg.bind_host}:{cfg.port}",
        auth_token=cfg.auth_token,
        host_name=cfg.host_name,
        lan_endpoint=f"{cfg.bind_host}:{cfg.port}",
        gist_id=cfg.rendezvous_gist_id,
    )
    if args.print_pairing_uri:
        print(pairing_uri)
        return 0

    bridge = AntigravityLinuxBridge(cfg)
    host, port = await bridge.start()
    ntfy_topic = derive_ntfy_rendezvous_topic(cfg.auth_token)
    print(f"[agy-linux-bridge] Listening on http://{host}:{port} (hostName={cfg.host_name})", flush=True)
    if cfg.public_url:
        print(f"[agy-linux-bridge] Public HTTPS URL: {cfg.public_url}", flush=True)
        print(f"[agy-linux-bridge] Web Dashboard:    {cfg.public_url}/?token=<BRIDGE_AUTH_TOKEN>", flush=True)
    print(f"[agy-linux-bridge] Rendezvous Topic: {ntfy_topic} (publish={cfg.publish_rendezvous})", flush=True)

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    await stop_event.wait()
    print("[agy-linux-bridge] Shutting down cleanly...", flush=True)
    await bridge.stop()
    return 0


def main() -> int:
    args = parse_cli_args()
    try:
        return asyncio.run(_async_main(args))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
