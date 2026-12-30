#!/usr/bin/env python3
"""Audit one day of edits made to this repo by both agent families.

Two families write to the same checkout: Claude Code sessions (transcripts under
``~/.claude/projects/<slug>/*.jsonl`` plus their subagents) and Antigravity chats
(``~/.gemini/antigravity/conversation_summaries.db`` plus the per chat step
stores). After a heavy day the question is always the same: did everything land,
and did a parallel session overwrite or swallow somebody else's work.

The audit reconstructs every edit both families intended, then checks each one
against the working tree and the day's commits. It reports three things:

1. Edits whose new text is no longer in the working tree and never appeared in
   any of the day's commits, that is, work that was lost or overwritten.
2. Files both families touched inside the same window.
3. Commits that carry content a different session authored, the ``git add -A``
   swallow case.

Every store is opened strictly read only. Nothing under the agent home
directories is ever written.

Most edits in this repo are not made with the Edit or Write tools. Sessions
drive a ``python3 - <<'PY'`` heredoc from a Bash call instead, so the Bash
commands are parsed with ``ast`` and the ``str.replace`` pairs and write targets
are recovered from the syntax tree. An audit that only looks at Edit and Write
sees roughly a sixth of the edits on a busy day.
"""

from __future__ import annotations

import argparse
import ast
import datetime as dt
import json
import os
import re
import shlex
import sqlite3
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator, Sequence

FAMILY_CLAUDE = "claude"
FAMILY_ANTIGRAVITY = "antigravity"

# A line shorter than this carries no signal on its own (a closing brace, a
# blank line), so it is not used to decide whether a fragment survived.
MIN_SIGNIFICANT_LINE = 12

# A fragment counts as still present when at least this share of its
# significant lines is found in the text being checked. Edits get touched again
# later in the day, so an exact match is too strict to be the only test.
PRESENT_RATIO = 0.6

# Content that a commit must carry to count as introduced by that commit.
INTRODUCED_RATIO = 0.9

# How long after a `git commit` shell call the resulting commit may be dated.
COMMIT_MATCH_SECONDS = 300

KIND_REPLACE = "replace"
KIND_WRITE = "write"
KIND_APPEND = "append"
KIND_TOUCH = "touch"

EDIT_KINDS_WITH_CONTENT = (KIND_REPLACE, KIND_WRITE, KIND_APPEND)


# --------------------------------------------------------------------------
# Models
# --------------------------------------------------------------------------


@dataclass(frozen=True)
class ParsedEdit:
    """One intended change recovered from a tool call, before path resolution."""

    path: str
    kind: str
    old: str | None = None
    new: str | None = None


@dataclass
class EditEvent:
    """A resolved edit: who changed which repo file, when, and to what."""

    family: str
    session: str
    label: str
    when: dt.datetime
    path: str
    kind: str
    tool: str
    old: str | None = None
    new: str | None = None
    checkout: str = ""

    @property
    def actor(self) -> str:
        return f"{self.family}/{self.session}"


@dataclass
class CommitInfo:
    sha: str
    when: dt.datetime
    subject: str
    paths: list[str] = field(default_factory=list)


@dataclass
class CommitCommand:
    """A `git commit` shell call seen in a transcript."""

    session: str
    label: str
    when: dt.datetime
    command: str
    staged_everything: bool
    family: str = FAMILY_CLAUDE

    @property
    def actor(self) -> str:
        return f"{self.family}/{self.session}"


@dataclass
class AuditReport:
    day: str
    window_start: str
    window_end: str
    repo: str
    ref: str = "HEAD"
    events_total: int = 0
    events_audited: int = 0
    sessions: list[dict[str, Any]] = field(default_factory=list)
    commits: list[dict[str, Any]] = field(default_factory=list)
    lost_edits: list[dict[str, Any]] = field(default_factory=list)
    collisions: list[dict[str, Any]] = field(default_factory=list)
    swallowed: list[dict[str, Any]] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)

    @property
    def finding_count(self) -> int:
        return len(self.lost_edits) + len(self.collisions) + len(self.swallowed)


# --------------------------------------------------------------------------
# Time helpers
# --------------------------------------------------------------------------


def local_timezone() -> dt.tzinfo:
    return dt.datetime.now().astimezone().tzinfo or dt.timezone.utc


def parse_day(value: str, tz: dt.tzinfo) -> dt.date:
    if value in ("", "today"):
        return dt.datetime.now(tz).date()
    if value == "yesterday":
        return dt.datetime.now(tz).date() - dt.timedelta(days=1)
    return dt.date.fromisoformat(value)


def day_window(day: dt.date, tz: dt.tzinfo) -> tuple[dt.datetime, dt.datetime]:
    """The local calendar day as an aware UTC half-open interval."""
    start_local = dt.datetime.combine(day, dt.time.min, tzinfo=tz)
    end_local = start_local + dt.timedelta(days=1)
    return start_local.astimezone(dt.timezone.utc), end_local.astimezone(dt.timezone.utc)


def parse_iso(value: str) -> dt.datetime | None:
    if not value:
        return None
    text = value.strip().replace("Z", "+00:00")
    try:
        stamp = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=dt.timezone.utc)
    return stamp.astimezone(dt.timezone.utc)


def fmt_local(stamp: dt.datetime, tz: dt.tzinfo) -> str:
    return stamp.astimezone(tz).strftime("%H:%M:%S")


# --------------------------------------------------------------------------
# Heredoc and python parsing
# --------------------------------------------------------------------------


HEREDOC_START = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
WRITE_REDIRECT = re.compile(r"(?:^|[|&;]\s*)(?:cat|tee)\s*(>>?)\s*(\S+)\s*$")
TEE_TARGET = re.compile(r"\btee\s+(?:-a\s+)?(\S+)")


@dataclass(frozen=True)
class Heredoc:
    header: str
    word: str
    body: str


def iter_heredocs(command: str) -> Iterator[Heredoc]:
    """Yield every top level heredoc in a shell command, in order.

    Bodies are skipped over once consumed, so a heredoc quoted inside another
    heredoc's body is not reported twice.
    """
    pos = 0
    length = len(command)
    while pos < length:
        match = HEREDOC_START.search(command, pos)
        if not match:
            return
        word = match.group(2)
        line_start = command.rfind("\n", 0, match.start()) + 1
        header = command[line_start : match.start()]
        body_start = command.find("\n", match.end())
        if body_start == -1:
            return
        body_start += 1
        terminator = re.compile(r"^[ \t]*" + re.escape(word) + r"[ \t]*$", re.M)
        end = terminator.search(command, body_start)
        if not end:
            yield Heredoc(header=header, word=word, body=command[body_start:])
            return
        yield Heredoc(header=header, word=word, body=command[body_start : end.start()])
        pos = end.end()


def _is_python_header(header: str) -> bool:
    return bool(re.search(r"\bpython[0-9.]*\b", header))


def _redirect_target(header: str) -> tuple[str, str] | None:
    """Return (path, kind) when a heredoc header writes straight to a file."""
    stripped = header.strip()
    match = WRITE_REDIRECT.search(stripped)
    if match:
        kind = KIND_APPEND if match.group(1) == ">>" else KIND_WRITE
        return _unquote(match.group(2)), kind
    tee = TEE_TARGET.search(stripped)
    if tee:
        kind = KIND_APPEND if "-a" in stripped else KIND_WRITE
        return _unquote(tee.group(1)), kind
    return None


CD_RE = re.compile(r"(?:^|[\n;&|]\s*)cd\s+(\"[^\"]+\"|'[^']+'|[^\s;&|]+)")


def effective_cwd(command: str, cwd: str) -> str:
    """Apply the `cd` calls a command runs before its first file edit.

    `cd ~/.claude/projects && python3 - <<'PY' ... PY` edits a file outside the
    repo even though the transcript records the repo as the session's cwd.
    """
    first = command.find("<<")
    prefix = command if first == -1 else command[:first]
    current = cwd
    for match in CD_RE.finditer(prefix):
        target = os.path.expanduser(_unquote(match.group(1)))
        if target.startswith("-"):
            continue
        current = target if os.path.isabs(target) else os.path.normpath(
            os.path.join(current, target)
        )
    return current


def _unquote(token: str) -> str:
    if len(token) >= 2 and token[0] == token[-1] and token[0] in "'\"":
        return token[1:-1]
    return token


def _python_dash_c_sources(command: str) -> list[str]:
    """Recover code passed as `python3 -c '<code>'`."""
    try:
        tokens = shlex.split(command, comments=False)
    except ValueError:
        return []
    out: list[str] = []
    for index, token in enumerate(tokens[:-1]):
        if token == "-c" and index and re.search(r"python[0-9.]*$", tokens[index - 1]):
            out.append(tokens[index + 1])
    return out


class _PythonEditExtractor(ast.NodeVisitor):
    """Recover file edits from a throwaway python script.

    The idioms this repo's sessions actually use:

        p = pathlib.Path('file'); s = p.read_text(); s = s.replace(a, b); p.write_text(s)
        p = 'file'; s = open(p).read(); open(p, 'w').write(s.replace(a, b))
        open(p, 'w').write(NEW_WHOLE_FILE)
    """

    def __init__(self) -> None:
        self.const: dict[str, str] = {}
        self.paths: dict[str, str] = {}
        self.text_of: dict[str, str] = {}
        self.handles: dict[str, tuple[str, str]] = {}
        self.replaces: list[tuple[int, str | None, str, str]] = []
        self.writes: list[tuple[int, str, str, str | None]] = []

    # -- resolution helpers -------------------------------------------------

    def resolve_str(self, node: ast.AST | None) -> str | None:
        if node is None:
            return None
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        if isinstance(node, ast.Name):
            return self.const.get(node.id)
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            left = self.resolve_str(node.left)
            right = self.resolve_str(node.right)
            if left is not None and right is not None:
                return left + right
        return None

    def resolve_path(self, node: ast.AST | None) -> str | None:
        if node is None:
            return None
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        if isinstance(node, ast.Name):
            if node.id in self.paths:
                return self.paths[node.id]
            if node.id in self.handles:
                return self.handles[node.id][0]
            return self.const.get(node.id)
        if isinstance(node, ast.Call):
            name = _callee_name(node.func)
            if name in ("Path", "pathlib.Path", "open", "io.open") and node.args:
                return self.resolve_path(node.args[0])
            if name and name.endswith(".expanduser") and isinstance(node.func, ast.Attribute):
                return self.resolve_path(node.func.value)
        if isinstance(node, ast.Attribute):
            return self.resolve_path(node.value)
        return None

    def resolve_text_owner(self, node: ast.AST | None) -> str | None:
        """Which file the string flowing through `node` was read from."""
        if node is None:
            return None
        if isinstance(node, ast.Name):
            return self.text_of.get(node.id)
        if isinstance(node, ast.Call):
            name = _callee_name(node.func)
            if name and name.split(".")[-1] in ("read_text", "read", "replace"):
                return self.resolve_reader_path(node)
        return None

    def resolve_reader_path(self, node: ast.Call) -> str | None:
        func = node.func
        if not isinstance(func, ast.Attribute):
            return None
        if func.attr in ("read_text", "read"):
            return self.resolve_path(func.value)
        if func.attr == "replace":
            return self.resolve_text_owner(func.value)
        return None

    # -- visitors -----------------------------------------------------------

    def visit_Assign(self, node: ast.Assign) -> None:  # noqa: N802
        self.generic_visit(node)
        if len(node.targets) != 1 or not isinstance(node.targets[0], ast.Name):
            return
        name = node.targets[0].id
        value = node.value
        literal = self.resolve_str(value)
        if literal is not None:
            self.const[name] = literal
        if isinstance(value, ast.Call):
            callee = _callee_name(value.func)
            if callee in ("Path", "pathlib.Path") and value.args:
                resolved = self.resolve_path(value.args[0])
                if resolved:
                    self.paths[name] = resolved
                return
            if callee in ("open", "io.open") and value.args:
                resolved = self.resolve_path(value.args[0])
                mode = self._mode_of(value)
                if resolved:
                    self.handles[name] = (resolved, mode)
                return
            owner = self.resolve_text_owner(value)
            if owner:
                self.text_of[name] = owner
                return
        if isinstance(value, ast.Name) and value.id in self.text_of:
            self.text_of[name] = self.text_of[value.id]

    def visit_With(self, node: ast.With) -> None:  # noqa: N802
        for item in node.items:
            call = item.context_expr
            if not isinstance(call, ast.Call):
                continue
            if _callee_name(call.func) not in ("open", "io.open") or not call.args:
                continue
            resolved = self.resolve_path(call.args[0])
            if resolved and isinstance(item.optional_vars, ast.Name):
                self.handles[item.optional_vars.id] = (resolved, self._mode_of(call))
        self.generic_visit(node)

    def visit_Call(self, node: ast.Call) -> None:  # noqa: N802
        self.generic_visit(node)
        func = node.func
        callee = _callee_name(func)
        if isinstance(func, ast.Attribute) and func.attr == "replace" and len(node.args) >= 2:
            old = self.resolve_str(node.args[0])
            new = self.resolve_str(node.args[1])
            if old is not None and new is not None and old != new:
                owner = self.resolve_text_owner(func.value) or self.resolve_reader_path(node)
                self.replaces.append((node.lineno, owner, old, new))
            return
        if isinstance(func, ast.Attribute) and func.attr in ("write_text", "write_bytes"):
            target = self.resolve_path(func.value)
            if target:
                content = self.resolve_str(node.args[0]) if node.args else None
                self.writes.append((node.lineno, target, KIND_WRITE, content))
            return
        if isinstance(func, ast.Attribute) and func.attr in ("write", "writelines"):
            target, mode = self._handle_of(func.value)
            if target and ("w" in mode or "a" in mode):
                kind = KIND_APPEND if "a" in mode else KIND_WRITE
                content = (
                    self.resolve_str(node.args[0])
                    if node.args and func.attr == "write"
                    else None
                )
                self.writes.append((node.lineno, target, kind, content))
            return
        if callee in ("json.dump", "pickle.dump") and len(node.args) >= 2:
            target, mode = self._handle_of(node.args[1])
            if target and ("w" in mode or "a" in mode):
                self.writes.append((node.lineno, target, KIND_TOUCH, None))

    # -- small helpers ------------------------------------------------------

    def _mode_of(self, call: ast.Call) -> str:
        if len(call.args) >= 2:
            mode = self.resolve_str(call.args[1])
            if mode:
                return mode
        for kw in call.keywords:
            if kw.arg == "mode":
                mode = self.resolve_str(kw.value)
                if mode:
                    return mode
        return "r"

    def _handle_of(self, node: ast.AST) -> tuple[str | None, str]:
        if isinstance(node, ast.Name) and node.id in self.handles:
            return self.handles[node.id]
        if isinstance(node, ast.Call) and _callee_name(node.func) in ("open", "io.open"):
            if node.args:
                return self.resolve_path(node.args[0]), self._mode_of(node)
        return None, ""


def _callee_name(node: ast.AST) -> str | None:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        base = _callee_name(node.value)
        return f"{base}.{node.attr}" if base else node.attr
    return None


def parse_python_edits(code: str) -> list[ParsedEdit]:
    """Recover the edits a python snippet performs. Read only snippets give []."""
    try:
        tree = ast.parse(code)
    except (SyntaxError, ValueError, MemoryError, RecursionError):
        return []
    extractor = _PythonEditExtractor()
    try:
        extractor.visit(tree)
    except RecursionError:
        return []
    if not extractor.writes:
        # No file was written, so the snippet only inspected things.
        return []

    written = {target for _, target, _, _ in extractor.writes}
    sole_target = next(iter(written)) if len(written) == 1 else None

    edits: list[ParsedEdit] = []
    claimed: set[str] = set()
    for _lineno, owner, old, new in extractor.replaces:
        target = owner or sole_target
        if not target or target not in written:
            continue
        claimed.add(target)
        edits.append(ParsedEdit(path=target, kind=KIND_REPLACE, old=old, new=new))

    for _lineno, target, kind, content in extractor.writes:
        if target in claimed and kind != KIND_APPEND:
            continue
        edits.append(ParsedEdit(path=target, kind=kind if content else KIND_TOUCH, new=content))
    return edits


def extract_bash_edits(command: str) -> list[ParsedEdit]:
    """Recover every file edit a Bash command performs."""
    edits: list[ParsedEdit] = []
    for doc in iter_heredocs(command):
        redirect = _redirect_target(doc.header)
        if redirect:
            path, kind = redirect
            edits.append(ParsedEdit(path=path, kind=kind, new=doc.body))
            continue
        if _is_python_header(doc.header):
            edits.extend(parse_python_edits(doc.body))
    for code in _python_dash_c_sources(command):
        edits.extend(parse_python_edits(code))
    for match in re.finditer(r"\bsed\s+(?:-[a-zA-Z]*\s+)*-i(?:\.\w+)?\s+.*?(\S+)\s*$", command, re.M):
        edits.append(ParsedEdit(path=_unquote(match.group(1)), kind=KIND_TOUCH))
    return edits


# --------------------------------------------------------------------------
# Claude Code transcripts
# --------------------------------------------------------------------------


def project_slug(repo: Path) -> str:
    return "-" + str(repo).lstrip("/").replace("/", "-").replace(".", "-")


def claude_transcript_files(projects_dir: Path) -> list[Path]:
    if not projects_dir.is_dir():
        return []
    files = sorted(projects_dir.glob("*.jsonl"))
    files.extend(sorted(projects_dir.glob("*/subagents/*.jsonl")))
    return files


def _tool_uses(record: dict[str, Any]) -> Iterator[dict[str, Any]]:
    message = record.get("message")
    if not isinstance(message, dict):
        return
    for block in message.get("content") or []:
        if isinstance(block, dict) and block.get("type") == "tool_use":
            yield block


def _edits_from_tool_use(block: dict[str, Any]) -> list[ParsedEdit]:
    name = block.get("name")
    args = block.get("input")
    if not isinstance(args, dict):
        return []
    if name == "Edit":
        path = args.get("file_path")
        if path:
            return [
                ParsedEdit(
                    path=str(path),
                    kind=KIND_REPLACE,
                    old=args.get("old_string"),
                    new=args.get("new_string"),
                )
            ]
        return []
    if name == "Write":
        path = args.get("file_path")
        if path:
            return [ParsedEdit(path=str(path), kind=KIND_WRITE, new=args.get("content"))]
        return []
    if name == "MultiEdit":
        path = args.get("file_path")
        out: list[ParsedEdit] = []
        for item in args.get("edits") or []:
            if isinstance(item, dict) and path:
                out.append(
                    ParsedEdit(
                        path=str(path),
                        kind=KIND_REPLACE,
                        old=item.get("old_string"),
                        new=item.get("new_string"),
                    )
                )
        return out
    if name == "Bash":
        command = args.get("command")
        return extract_bash_edits(command) if isinstance(command, str) else []
    return []


GIT_COMMIT_RE = re.compile(r"\bgit\b(?:\s+-[^\s]+(?:\s+[^\s]+)?)*\s+commit\b")
GIT_ADD_ALL_RE = re.compile(r"\bgit\s+add\s+(?:-[A-Za-z]*\s+)*-A\b|\bgit\s+add\s+\.\s")


def scan_claude(
    projects_dir: Path,
    lo: dt.datetime,
    hi: dt.datetime,
) -> tuple[list[EditEvent], list[CommitCommand], dict[str, str]]:
    """Stream the transcripts and pull out edits and `git commit` calls."""
    events: list[EditEvent] = []
    commits: list[CommitCommand] = []
    labels: dict[str, str] = {}
    lo_epoch = lo.timestamp()

    for path in claude_transcript_files(projects_dir):
        try:
            if path.stat().st_mtime < lo_epoch:
                continue
        except OSError:
            continue
        session = path.stem
        if path.parent.name == "subagents":
            session = f"{path.parent.parent.name[:8]}/{path.stem}"
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if '"ai-title"' in line:
                    record = _loads(line)
                    if record and record.get("type") == "ai-title":
                        labels.setdefault(session, str(record.get("aiTitle") or ""))
                    continue
                if '"tool_use"' not in line:
                    continue
                record = _loads(line)
                if not record or record.get("type") != "assistant":
                    continue
                when = parse_iso(str(record.get("timestamp") or ""))
                if when is None or not (lo <= when < hi):
                    continue
                cwd = str(record.get("cwd") or "")
                for block in _tool_uses(record):
                    name = str(block.get("name") or "")
                    base = cwd
                    if name == "Bash":
                        raw = (block.get("input") or {}).get("command")
                        if isinstance(raw, str):
                            base = effective_cwd(raw, cwd)
                    for edit in _edits_from_tool_use(block):
                        events.append(
                            EditEvent(
                                family=FAMILY_CLAUDE,
                                session=session,
                                label="",
                                when=when,
                                path=_join_cwd(base, edit.path),
                                kind=edit.kind,
                                tool=name,
                                old=edit.old,
                                new=edit.new,
                            )
                        )
                    if name == "Bash":
                        command = (block.get("input") or {}).get("command")
                        if isinstance(command, str) and GIT_COMMIT_RE.search(command):
                            commits.append(
                                CommitCommand(
                                    session=session,
                                    label="",
                                    when=when,
                                    command=command,
                                    staged_everything=bool(GIT_ADD_ALL_RE.search(command)),
                                )
                            )
    return events, commits, labels


def _loads(line: str) -> dict[str, Any] | None:
    try:
        value = json.loads(line)
    except (ValueError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def _join_cwd(cwd: str, path: str) -> str:
    expanded = os.path.expanduser(path)
    if os.path.isabs(expanded):
        return os.path.normpath(expanded)
    if cwd:
        return os.path.normpath(os.path.join(cwd, expanded))
    return os.path.normpath(expanded)


# --------------------------------------------------------------------------
# Antigravity chats
# --------------------------------------------------------------------------


def read_only_connect(path: Path) -> sqlite3.Connection:
    """Open a WAL SQLite store without ever creating or touching a file.

    `sqlite3 -readonly` cannot open these stores because it still wants to build
    the -shm sidecar; the `mode=ro` URI does not.
    """
    conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5.0)
    conn.execute("PRAGMA query_only = ON")
    return conn


def _varint(buf: bytes, index: int) -> tuple[int, int]:
    result = 0
    shift = 0
    while index < len(buf) and shift < 64:
        byte = buf[index]
        index += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            break
    return result, index


def decode_step_time(metadata: bytes | None) -> dt.datetime | None:
    """Read the leading google.protobuf.Timestamp out of a step's metadata blob."""
    if not metadata or metadata[0] != 0x0A:
        return None
    length, index = _varint(metadata, 1)
    inner = metadata[index : index + length]
    if not inner or inner[0] != 0x08:
        return None
    seconds, _ = _varint(inner, 1)
    if not 0 < seconds < 4_000_000_000:
        return None
    return dt.datetime.fromtimestamp(seconds, dt.timezone.utc)


TOOL_CALL_RE = re.compile(rb"call_\d+\x12.([a-z_]{3,40})\x1a")


def decode_tool_calls(metadata: bytes | None) -> list[tuple[str, dict[str, Any]]]:
    """Pull (tool name, arguments) out of a step's metadata blob."""
    if not metadata:
        return []
    calls: list[tuple[str, dict[str, Any]]] = []
    for match in TOOL_CALL_RE.finditer(metadata):
        name = match.group(1).decode("utf-8", "replace")
        length, index = _varint(metadata, match.end())
        raw = metadata[index : index + length]
        try:
            args = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            args = {}
        if isinstance(args, dict):
            calls.append((name, args))
    return calls


def _edits_from_antigravity_call(name: str, args: dict[str, Any]) -> list[ParsedEdit]:
    if name in ("edit_file", "replace_file_content", "write_to_file"):
        path = args.get("Path") or args.get("TargetFile") or args.get("AbsolutePath")
        if not path:
            return []
        replacement = args.get("Replacement")
        if replacement is None:
            replacement = args.get("CodeEdit") or args.get("Content")
        target = args.get("Target") or args.get("TargetContent")
        kind = KIND_REPLACE if target else KIND_WRITE
        return [
            ParsedEdit(
                path=str(path),
                kind=kind if replacement else KIND_TOUCH,
                old=target if isinstance(target, str) else None,
                new=replacement if isinstance(replacement, str) else None,
            )
        ]
    if name == "run_command":
        command = args.get("CommandLine")
        return extract_bash_edits(command) if isinstance(command, str) else []
    return []


def antigravity_conversations(
    summaries_db: Path,
    repo: Path,
    lo: dt.datetime,
    hi: dt.datetime,
) -> list[tuple[str, str]]:
    """Chats whose workspace is this repo and that moved inside the window."""
    marker = repo.name
    rows: list[tuple[str, str]] = []
    conn = read_only_connect(summaries_db)
    try:
        cursor = conn.execute(
            "select conversation_id, title, last_modified_time, last_user_input_time "
            "from conversation_summaries where workspace_uris like ? "
            "and last_modified_time >= ?",
            (f"%{marker}%", (lo - dt.timedelta(days=1)).strftime("%Y-%m-%d")),
        )
        for conversation_id, title, last_modified, last_input in cursor:
            touched = parse_iso(str(last_modified or "")) or parse_iso(str(last_input or ""))
            if touched is None:
                continue
            # A chat that ended before the window can still hold steps inside it
            # only if it ran across midnight, so keep anything that ended after
            # the window opened and started before it closed.
            started = parse_iso(str(last_input or "")) or touched
            if touched < lo or started >= hi:
                continue
            rows.append((str(conversation_id), str(title or "")))
    finally:
        conn.close()
    return rows


def scan_antigravity(
    summaries_db: Path,
    conversations_dir: Path,
    repo: Path,
    lo: dt.datetime,
    hi: dt.datetime,
) -> tuple[list[EditEvent], list[CommitCommand], dict[str, str], list[str]]:
    events: list[EditEvent] = []
    commands: list[CommitCommand] = []
    labels: dict[str, str] = {}
    notes: list[str] = []
    if not summaries_db.exists():
        notes.append(f"antigravity summaries store missing at {tilde(summaries_db)}")
        return events, commands, labels, notes
    try:
        chats = antigravity_conversations(summaries_db, repo, lo, hi)
    except sqlite3.Error as exc:
        notes.append(f"antigravity summaries store unreadable: {exc}")
        return events, commands, labels, notes

    for conversation_id, title in chats:
        short = conversation_id[:8]
        labels[short] = title
        store = conversations_dir / f"{conversation_id}.db"
        if not store.exists():
            notes.append(f"antigravity chat {short} has no step store, file level detail skipped")
            continue
        try:
            conn = read_only_connect(store)
        except sqlite3.Error as exc:
            notes.append(f"antigravity chat {short} unreadable: {exc}")
            continue
        try:
            cursor = conn.execute("select idx, metadata from steps order by idx")
            for _idx, metadata in cursor:
                when = decode_step_time(metadata)
                if when is None or not (lo <= when < hi):
                    continue
                for name, args in decode_tool_calls(metadata):
                    if name == "run_command":
                        command = args.get("CommandLine")
                        if isinstance(command, str) and GIT_COMMIT_RE.search(command):
                            commands.append(
                                CommitCommand(
                                    session=short,
                                    label=title,
                                    when=when,
                                    command=command,
                                    staged_everything=bool(GIT_ADD_ALL_RE.search(command)),
                                    family=FAMILY_ANTIGRAVITY,
                                )
                            )
                    for edit in _edits_from_antigravity_call(name, args):
                        events.append(
                            EditEvent(
                                family=FAMILY_ANTIGRAVITY,
                                session=short,
                                label=title,
                                when=when,
                                path=_join_cwd(str(repo), edit.path),
                                kind=edit.kind,
                                tool=name,
                                old=edit.old,
                                new=edit.new,
                            )
                        )
        except sqlite3.Error as exc:
            notes.append(f"antigravity chat {short} step scan failed: {exc}")
        finally:
            conn.close()
    return events, commands, labels, notes


# --------------------------------------------------------------------------
# Git
# --------------------------------------------------------------------------


class GitRepo:
    """Git access for the audit.

    `root` is the checkout the git commands run in and `tree_root` is the
    checkout whose working tree is compared against. They differ when the audit
    is run from a worktree: history is shared, the files on disk are not.
    """

    def __init__(self, root: Path, tree_root: Path | None = None) -> None:
        self.root = root
        self.tree_root = tree_root or root
        self._blob_cache: dict[tuple[str, str], Haystack | None] = {}
        self._tree_cache: dict[str, Haystack | None] = {}
        self._batch: subprocess.Popen[bytes] | None = None

    def run(self, *args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(self.root), *args],
            check=False,
            capture_output=True,
            text=True,
            errors="replace",
        )
        return proc.stdout if proc.returncode == 0 else ""

    def main_checkout(self) -> Path:
        common = self.run("rev-parse", "--path-format=absolute", "--git-common-dir").strip()
        if common:
            parent = Path(common).parent
            if parent.name != ".git":
                return parent
            return parent.parent
        return self.root

    def resolve_ref(self, preferred: str = "") -> str:
        """Which line of history the day's commits are read from.

        Run from a worktree, HEAD stops at the branch point, so commits the
        other sessions landed on the shared branch after that would look like
        they never happened.
        """
        for candidate in (preferred, "main", "master"):
            if candidate and self.run("rev-parse", "--verify", "--quiet", candidate).strip():
                return candidate
        return "HEAD"

    def commits_between(self, lo: dt.datetime, hi: dt.datetime, ref: str) -> list[CommitInfo]:
        """Every commit on `ref` inside the window, with the files it touched.

        One log call carries the file names too. Asking per commit costs a
        process spawn each and showed up in the runtime.
        """
        out = self.run(
            "log",
            ref,
            f"--since={lo.isoformat()}",
            f"--until={hi.isoformat()}",
            "--pretty=format:\x02%H\x1f%ct\x1f%s",
            "--name-only",
        )
        commits: list[CommitInfo] = []
        for chunk in out.split("\x02"):
            if not chunk.strip():
                continue
            head, _, body = chunk.partition("\n")
            parts = head.split("\x1f")
            if len(parts) != 3:
                continue
            sha, epoch, subject = parts
            try:
                when = dt.datetime.fromtimestamp(int(epoch), dt.timezone.utc)
            except ValueError:
                continue
            paths = [line for line in body.splitlines() if line.strip()]
            commits.append(CommitInfo(sha=sha, when=when, subject=subject, paths=paths))
        commits.sort(key=lambda c: c.when)
        return commits

    def blob(self, ref: str, path: str) -> Haystack | None:
        """A file's contents at a revision, or None when it was not there."""
        key = (ref, path)
        if key not in self._blob_cache:
            raw = self._cat_file(f"{ref}:{path}")
            self._blob_cache[key] = as_haystack(raw)
        return self._blob_cache[key]

    def _cat_file(self, spec: str) -> str | None:
        """Read one object through a long lived batch reader.

        A day can need hundreds of lookups, and one process spawn each was the
        slowest part of the run.
        """
        worker = self._batch
        if worker is None:
            worker = subprocess.Popen(
                ["git", "-C", str(self.root), "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
            self._batch = worker
        if worker.stdin is None or worker.stdout is None:
            return None
        try:
            worker.stdin.write(spec.encode("utf-8", "replace") + b"\n")
            worker.stdin.flush()
            header = worker.stdout.readline().decode("utf-8", "replace").strip()
        except (BrokenPipeError, OSError):
            self._batch = None
            return None
        if not header or header.endswith(("missing", "ambiguous")):
            return None
        try:
            size = int(header.rsplit(" ", 1)[1])
        except (IndexError, ValueError):
            return None
        payload = worker.stdout.read(size) or b""
        worker.stdout.read(1)
        return payload.decode("utf-8", "replace")

    def close(self) -> None:
        worker = self._batch
        self._batch = None
        if worker is None:
            return
        try:
            if worker.stdin is not None:
                worker.stdin.close()
            worker.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            worker.kill()
        finally:
            if worker.stdout is not None:
                worker.stdout.close()

    def worktree_text(self, path: str) -> Haystack | None:
        if path not in self._tree_cache:
            target = self.tree_root / path
            try:
                raw = target.read_text(encoding="utf-8", errors="replace")
            except OSError:
                raw = None
            self._tree_cache[path] = as_haystack(raw)
        return self._tree_cache[path]


# --------------------------------------------------------------------------
# Presence checks
# --------------------------------------------------------------------------


class Haystack:
    """A file's contents indexed by stripped line, for fast presence checks.

    Agent edits are whole line edits, so asking whether a line is one of the
    file's lines answers the question a plain substring scan answers, and it
    answers it in constant time instead of scanning the file once per line. A
    day of checks over a few hundred kilobyte Swift files is the difference
    between half a minute and no time at all.
    """

    __slots__ = ("text", "lines")

    def __init__(self, text: str) -> None:
        self.text = text
        self.lines = frozenset(line.strip() for line in text.splitlines())


# How many lines may fall back to a substring scan, for edits that land in the
# middle of a line rather than on their own.
SUBSTRING_FALLBACK_LINES = 3


def as_haystack(value: "str | Haystack | None") -> Haystack | None:
    if value is None:
        return None
    return value if isinstance(value, Haystack) else Haystack(value)


def significant_lines(fragment: str) -> list[str]:
    return [
        line.strip()
        for line in fragment.splitlines()
        if len(line.strip()) >= MIN_SIGNIFICANT_LINE
    ]


def presence_ratio(fragment: str | None, text: "str | Haystack | None") -> float:
    """How much of `fragment` can still be found in `text`, between 0 and 1."""
    if not fragment or not fragment.strip():
        return 1.0
    hay = as_haystack(text)
    if hay is None:
        return 0.0
    lines = significant_lines(fragment)
    if not lines:
        needle = fragment.strip()
        return 1.0 if needle and (needle in hay.lines or needle in hay.text) else 0.0
    missing = [line for line in lines if line not in hay.lines]
    found = len(lines) - len(missing)
    for line in missing[:SUBSTRING_FALLBACK_LINES]:
        if line in hay.text:
            found += 1
    return found / len(lines)


def missing_fragment(fragment: str, text: "str | Haystack | None", limit: int) -> str:
    """The first chunk of `fragment` that is not in `text`, for the report."""
    hay = as_haystack(text)
    lines = [line for line in fragment.splitlines() if line.strip()]
    if hay is not None:
        for line in lines:
            needle = line.strip()
            if needle not in hay.lines and needle not in hay.text:
                return truncate(needle, limit)
    return truncate(fragment.strip(), limit)


def truncate(text: str, limit: int) -> str:
    collapsed = text.strip()
    if len(collapsed) <= limit:
        return collapsed
    return collapsed[: limit - 3].rstrip() + "..."


# --------------------------------------------------------------------------
# Findings
# --------------------------------------------------------------------------


def find_superseder(
    event: EditEvent,
    later: Sequence[EditEvent],
) -> EditEvent | None:
    """A later edit on the same file that deliberately replaced this one's text.

    An edit whose text a later call feeds back in as its `old` argument, or that
    a later whole-file write replaced, was not lost: somebody rewrote it on
    purpose. Which session did it is the interesting part. `later` must already
    be the events for this file, in time order.
    """
    for other in later:
        if other.when <= event.when:
            continue
        if other.old and presence_ratio(event.new, other.old) >= PRESENT_RATIO:
            return other
        if other.kind == KIND_WRITE and not other.old and other.new:
            return other
    return None


def find_lost_edits(
    events: Sequence[EditEvent],
    git: GitRepo,
    commits: Sequence[CommitInfo],
    tz: dt.tzinfo,
    fragment_chars: int,
) -> list[dict[str, Any]]:
    by_path: dict[str, list[CommitInfo]] = {}
    for commit in commits:
        for path in commit.paths:
            by_path.setdefault(path, []).append(commit)
    events_by_path: dict[str, list[EditEvent]] = {}
    for event in sorted(events, key=lambda e: e.when):
        events_by_path.setdefault(event.path, []).append(event)

    findings: list[dict[str, Any]] = []
    for event in events:
        if event.kind not in EDIT_KINDS_WITH_CONTENT or not event.new:
            continue
        if not significant_lines(event.new) and len(event.new.strip()) < MIN_SIGNIFICANT_LINE:
            continue
        tree_text = git.worktree_text(event.path)
        best = presence_ratio(event.new, tree_text)
        where = "working tree"
        if best < PRESENT_RATIO:
            for commit in by_path.get(event.path, []):
                ratio = presence_ratio(event.new, git.blob(commit.sha, event.path))
                if ratio > best:
                    best, where = ratio, f"commit {commit.sha[:7]}"
                if best >= PRESENT_RATIO:
                    break
        if best >= PRESENT_RATIO:
            continue
        superseder = find_superseder(event, events_by_path.get(event.path, ()))
        if superseder is not None and superseder.actor == event.actor:
            # The same session rewrote its own line later in the day.
            continue
        findings.append(
            {
                "family": event.family,
                "session": event.session,
                "label": event.label,
                "time": fmt_local(event.when, tz),
                "time_utc": event.when.isoformat(),
                "file": event.path,
                "tool": event.tool,
                "kind": event.kind,
                "survival_ratio": round(best, 2),
                "best_match": where if best else "nowhere",
                "file_in_tree": tree_text is not None,
                "missing": missing_fragment(event.new, tree_text, fragment_chars),
                "fragment_lines": len(significant_lines(event.new)) or 1,
                "replaced_by": (
                    {
                        "family": superseder.family,
                        "session": superseder.session,
                        "time": fmt_local(superseder.when, tz),
                        "tool": superseder.tool,
                    }
                    if superseder is not None
                    else None
                ),
            }
        )
    findings.sort(key=lambda f: (f["survival_ratio"], f["time_utc"]))
    return findings


def find_collisions(
    events: Sequence[EditEvent],
    window: dt.timedelta,
    tz: dt.tzinfo,
) -> list[dict[str, Any]]:
    by_path: dict[str, list[EditEvent]] = {}
    for event in events:
        by_path.setdefault(event.path, []).append(event)

    findings: list[dict[str, Any]] = []
    for path, group in sorted(by_path.items()):
        families = {event.family for event in group}
        if len(families) < 2:
            continue
        ordered = sorted(group, key=lambda e: e.when)
        overlaps: list[tuple[EditEvent, EditEvent]] = []
        for index, event in enumerate(ordered):
            for other in ordered[index + 1 :]:
                if other.when - event.when > window:
                    break
                if other.family != event.family:
                    overlaps.append((event, other))
        if not overlaps:
            continue
        span_start = min(pair[0].when for pair in overlaps)
        span_end = max(pair[1].when for pair in overlaps)
        touches: list[dict[str, Any]] = []
        seen: set[tuple[str, str, str]] = set()
        for event in ordered:
            if not (span_start <= event.when <= span_end):
                continue
            key = (event.family, event.session, fmt_local(event.when, tz))
            if key in seen:
                continue
            seen.add(key)
            touches.append(
                {
                    "family": event.family,
                    "session": event.session,
                    "label": event.label,
                    "time": fmt_local(event.when, tz),
                    "tool": event.tool,
                    "kind": event.kind,
                }
            )
        findings.append(
            {
                "file": path,
                "window_start": fmt_local(span_start, tz),
                "window_end": fmt_local(span_end, tz),
                "gap_seconds": int(min(pair[1].when - pair[0].when for pair in overlaps).total_seconds()),
                "touches": touches,
            }
        )
    findings.sort(key=lambda f: f["gap_seconds"])
    return findings


def match_commit_authors(
    commands: Sequence[CommitCommand],
    commit: CommitInfo,
) -> CommitCommand | None:
    """The shell call that most likely produced this commit."""
    best: CommitCommand | None = None
    for command in commands:
        delta = (commit.when - command.when).total_seconds()
        if not 0 <= delta <= COMMIT_MATCH_SECONDS:
            continue
        subject_hit = commit.subject[:40] in command.command
        if best is None:
            best = command
            continue
        best_delta = (commit.when - best.when).total_seconds()
        best_hit = commit.subject[:40] in best.command
        if (subject_hit, -delta) > (best_hit, -best_delta):
            best = command
    return best


def find_swallowed_commits(
    events: Sequence[EditEvent],
    commands: Sequence[CommitCommand],
    commits: Sequence[CommitInfo],
    git: GitRepo,
    tz: dt.tzinfo,
) -> list[dict[str, Any]]:
    by_path: dict[str, list[EditEvent]] = {}
    for event in events:
        if event.kind in EDIT_KINDS_WITH_CONTENT and event.new:
            by_path.setdefault(event.path, []).append(event)

    findings: list[dict[str, Any]] = []
    for commit in commits:
        committer = match_commit_authors(commands, commit)
        contributors: dict[str, dict[str, Any]] = {}
        for path in commit.paths:
            candidates = [e for e in by_path.get(path, []) if e.when <= commit.when]
            if not candidates:
                continue
            post = git.blob(commit.sha, path)
            pre = git.blob(f"{commit.sha}^", path)
            for event in candidates:
                if presence_ratio(event.new, post) < INTRODUCED_RATIO:
                    continue
                if presence_ratio(event.new, pre) >= PRESENT_RATIO:
                    continue
                actor = contributors.setdefault(
                    event.actor,
                    {
                        "family": event.family,
                        "session": event.session,
                        "label": event.label,
                        "files": [],
                    },
                )
                if path not in actor["files"]:
                    actor["files"].append(path)
        if not contributors:
            continue
        committing = committer.actor if committer else None
        foreign = {key: value for key, value in contributors.items() if key != committing}
        if committing and not foreign:
            continue
        if not committing and len(contributors) < 2:
            continue
        findings.append(
            {
                "commit": commit.sha[:7],
                "subject": commit.subject,
                "time": fmt_local(commit.when, tz),
                "committed_by": committer.actor if committer else "unknown",
                "staged_everything": bool(committer and committer.staged_everything),
                "confidence": "high" if committer else "low",
                "foreign_work": [
                    {
                        "family": value["family"],
                        "session": value["session"],
                        "label": value["label"],
                        "files": value["files"],
                    }
                    for key, value in sorted(foreign.items())
                ],
            }
        )
    return findings


# --------------------------------------------------------------------------
# Reporting
# --------------------------------------------------------------------------


def tilde(path: Path | str) -> str:
    home = str(Path.home())
    text = str(path)
    return "~" + text[len(home) :] if text.startswith(home) else text


def build_report(args: argparse.Namespace) -> AuditReport:
    tz = local_timezone()
    day = parse_day(args.day, tz)
    lo, hi = day_window(day, tz)

    repo = Path(args.repo).resolve()
    git = GitRepo(repo)
    main_checkout = git.main_checkout().resolve()
    git.tree_root = main_checkout

    projects_dir = (
        Path(args.projects_dir)
        if args.projects_dir
        else Path.home() / ".claude" / "projects" / project_slug(main_checkout)
    )
    antigravity_home = Path(args.antigravity_home or (Path.home() / ".gemini" / "antigravity"))

    report = AuditReport(
        day=day.isoformat(),
        window_start=lo.isoformat(),
        window_end=hi.isoformat(),
        repo=tilde(main_checkout),
    )

    claude_events, commit_commands, claude_labels = scan_claude(projects_dir, lo, hi)
    if not projects_dir.is_dir():
        report.notes.append(f"no Claude Code transcripts at {tilde(projects_dir)}")

    ag_events, ag_commands, ag_labels, ag_notes = scan_antigravity(
        antigravity_home / "conversation_summaries.db",
        antigravity_home / "conversations",
        main_checkout,
        lo,
        hi,
    )
    report.notes.extend(ag_notes)
    commit_commands.extend(ag_commands)

    labels = {**claude_labels, **ag_labels}
    all_events = claude_events + ag_events
    report.events_total = len(all_events)

    audited: list[EditEvent] = []
    skipped_checkouts: dict[str, int] = {}
    for event in all_events:
        event.label = labels.get(event.session, event.label)
        try:
            relative = Path(event.path).resolve().relative_to(main_checkout)
        except (ValueError, OSError):
            if str(event.path).startswith(str(main_checkout)):
                relative = Path(str(event.path)[len(str(main_checkout)) + 1 :])
            else:
                checkout = _owning_checkout(event.path, main_checkout)
                if checkout:
                    skipped_checkouts[checkout] = skipped_checkouts.get(checkout, 0) + 1
                continue
        text = str(relative)
        if text.startswith(".git/") or "/.claude/worktrees/" in event.path:
            if "/.claude/worktrees/" in event.path:
                skipped_checkouts["agent worktrees"] = (
                    skipped_checkouts.get("agent worktrees", 0) + 1
                )
            continue
        event.path = text
        event.checkout = str(main_checkout)
        audited.append(event)

    report.events_audited = len(audited)
    for name, count in sorted(skipped_checkouts.items(), key=lambda kv: -kv[1]):
        report.notes.append(f"{count} edits skipped outside the main checkout ({name})")

    sessions: dict[str, dict[str, Any]] = {}
    for event in audited:
        entry = sessions.setdefault(
            event.actor,
            {
                "family": event.family,
                "session": event.session,
                "label": event.label,
                "edits": 0,
                "files": set(),
                "first": event.when,
                "last": event.when,
            },
        )
        entry["edits"] += 1
        entry["files"].add(event.path)
        entry["first"] = min(entry["first"], event.when)
        entry["last"] = max(entry["last"], event.when)
    report.sessions = [
        {
            "family": value["family"],
            "session": value["session"],
            "label": truncate(value["label"], 48),
            "edits": value["edits"],
            "files": len(value["files"]),
            "from": fmt_local(value["first"], tz),
            "to": fmt_local(value["last"], tz),
        }
        for value in sorted(sessions.values(), key=lambda v: v["first"])
    ]

    ref = git.resolve_ref(args.ref)
    commits = git.commits_between(lo, hi, ref)
    report.ref = ref
    report.commits = [
        {"sha": c.sha[:7], "time": fmt_local(c.when, tz), "subject": c.subject, "files": len(c.paths)}
        for c in commits
    ]

    report.lost_edits = find_lost_edits(audited, git, commits, tz, args.fragment_chars)
    report.collisions = find_collisions(
        audited, dt.timedelta(minutes=args.window_minutes), tz
    )
    report.swallowed = find_swallowed_commits(audited, commit_commands, commits, git, tz)
    git.close()
    return report


def _owning_checkout(path: str, main_checkout: Path) -> str | None:
    if "/.worktrees/" in path or "/worktrees/" in path:
        return "other worktrees"
    if str(Path.home()) in path and main_checkout.name not in path:
        return "outside the repo"
    return "outside the repo" if main_checkout.name not in path else None


def render_text(report: AuditReport, limit: int) -> str:
    out: list[str] = []
    add = out.append

    add(f"Edit audit for {report.day} ({report.repo}, {report.ref})")
    add("")
    if report.finding_count == 0:
        add(
            f"Clean. {report.events_audited} edits from {len(report.sessions)} sessions "
            f"all survive in the tree or in the day's {len(report.commits)} commits."
        )
    else:
        bits = []
        if report.lost_edits:
            bits.append(f"{len(report.lost_edits)} edits no longer anywhere")
        if report.swallowed:
            bits.append(f"{len(report.swallowed)} commits carrying another session's work")
        if report.collisions:
            bits.append(f"{len(report.collisions)} files both families touched together")
        add(
            f"{report.events_audited} edits from {len(report.sessions)} sessions across "
            f"{len(report.commits)} commits. Needs a look: " + ", ".join(bits) + "."
        )
    add("")

    add("Sessions that edited the repo")
    if not report.sessions:
        add("  none")
    for item in report.sessions:
        label = f" {item['label']}" if item["label"] else ""
        add(
            f"  {item['family']:<12} {item['session']:<26} "
            f"{item['from']}-{item['to']}  {item['edits']:>4} edits, "
            f"{item['files']:>3} files{label}"
        )
    add("")

    add(f"1. Lost or overwritten work ({len(report.lost_edits)})")
    if not report.lost_edits:
        add("  none, every authored fragment is still in the tree or in a commit")
    for item in report.lost_edits[:limit]:
        add(
            f"  {item['time']}  {item['family']}/{item['session']}  {item['file']}"
            f"  [{item['tool']} {item['kind']}, {int(item['survival_ratio'] * 100)}% left]"
        )
        if not item.get("file_in_tree", True):
            add("      the file itself is gone from the working tree")
        add(f"      missing: {item['missing']}")
        replaced = item.get("replaced_by")
        if replaced:
            add(
                f"      overwritten at {replaced['time']} by "
                f"{replaced['family']}/{replaced['session']}"
            )
    if len(report.lost_edits) > limit:
        add(f"  ... {len(report.lost_edits) - limit} more, use --json for all")
    add("")

    add(f"2. Files both families touched together ({len(report.collisions)})")
    if not report.collisions:
        add("  none inside the window")
    for item in report.collisions[:limit]:
        add(f"  {item['file']}  {item['window_start']}-{item['window_end']}"
            f"  closest touch {item['gap_seconds']}s apart")
        for touch in item["touches"]:
            add(
                f"      {touch['time']}  {touch['family']}/{touch['session']}"
                f"  {touch['tool']} {touch['kind']}"
            )
    if len(report.collisions) > limit:
        add(f"  ... {len(report.collisions) - limit} more, use --json for all")
    add("")

    add(f"3. Commits carrying another session's work ({len(report.swallowed)})")
    if not report.swallowed:
        add("  none, every commit holds only its own author's edits")
    for item in report.swallowed:
        staged = " (git add -A)" if item["staged_everything"] else ""
        add(
            f"  {item['commit']}  {item['time']}  committed by {item['committed_by']}{staged}"
            f"  [{item['confidence']} confidence]"
        )
        add(f"      subject: {truncate(item['subject'], 90)}")
        for other in item["foreign_work"]:
            add(
                f"      carries work by {other['family']}/{other['session']}: "
                + ", ".join(other["files"])
            )
    add("")

    add(f"Commits in the day ({len(report.commits)})")
    for commit in report.commits:
        add(f"  {commit['sha']}  {commit['time']}  {truncate(commit['subject'], 76)}")
    if report.notes:
        add("")
        add("Notes")
        for note in report.notes:
            add(f"  {note}")
    return "\n".join(out)


def report_to_dict(report: AuditReport) -> dict[str, Any]:
    return {
        "day": report.day,
        "window_start": report.window_start,
        "window_end": report.window_end,
        "repo": report.repo,
        "ref": report.ref,
        "events_total": report.events_total,
        "events_audited": report.events_audited,
        "sessions": report.sessions,
        "commits": report.commits,
        "lost_edits": report.lost_edits,
        "collisions": report.collisions,
        "swallowed_commits": report.swallowed,
        "notes": report.notes,
        "finding_count": report.finding_count,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="agy_edit_audit.py",
        description="Audit a day of edits by the Claude Code and Antigravity agent families.",
    )
    parser.add_argument("--day", default="today", help="YYYY-MM-DD, today or yesterday")
    parser.add_argument("--repo", default=".", help="repo checkout to audit")
    parser.add_argument(
        "--ref", default="", help="branch whose commits count for the day (default main)"
    )
    parser.add_argument("--projects-dir", default="", help="Claude Code transcript directory")
    parser.add_argument("--antigravity-home", default="", help="Antigravity data directory")
    parser.add_argument(
        "--window-minutes", type=int, default=30, help="cross family collision window"
    )
    parser.add_argument(
        "--fragment-chars", type=int, default=120, help="how much of a missing fragment to print"
    )
    parser.add_argument("--limit", type=int, default=25, help="rows per section in text output")
    parser.add_argument("--json", action="store_true", help="emit machine readable JSON")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        report = build_report(args)
    except (OSError, sqlite3.Error, ValueError) as exc:
        print(f"audit failed: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report_to_dict(report), indent=2, ensure_ascii=False))
    else:
        print(render_text(report, args.limit))
    return 1 if report.finding_count else 0


if __name__ == "__main__":
    raise SystemExit(main())
