#!/usr/bin/env python3
"""
Antigravity Harness Doctor (`harness_doctor.py`)

Fast (< 5s), zero-dependency, read-only health diagnostic CLI for the local
Antigravity agent harness:
  - Core Antigravity runtime (`language_server_real`), SQLite WAL & storage bloat
  - Rule-file byte-cap guard (`GEMINI.md` / `AGENTS.md` vs 20 KB soft / 24 KB hard cap)
  - Lifecycle hooks (`~/.gemini/config/hooks.json` GUI PATH & script validation)
  - Local daemons (`:17389` AntigravityHUD, `:17420` Lifelog, `:17435` DayCopilot,
    `:9222` Unified Agent Chrome, `:11434` Ollama, BrowserRecorder)
  - Knowledge base & RAG (`cognee-memory` Kuzu exclusive file locks, CPU runaway
    workers, and sync storm / nightly exit telemetry)
  - All configured MCP servers (`mcp_config.json` stdio binaries + remote JSON-RPC
    handshake probes)
  - External API tokens & local anti-ban circuit breakers (Google Workspace & GSC
    OAuth grants, Todoist, Customs Declarant, Telegram Bot + TDLib `td.binlog`
    lock holder, Growth Analytics, Stores Monetization, and local-only social
    `automationBlocked` circuit-breaker states with zero browser/network scraping)
  - macOS user `LaunchAgents` exit codes & runaway error logs

Usage:
  ./harness_doctor.py                # Full live diagnostic (< 3s typical)
  ./harness_doctor.py --offline      # Local-only checks (0 external network calls)
  ./harness_doctor.py --json         # Machine-readable redacted JSON report
  ./harness_doctor.py --fix-safe     # Apply safe non-destructive local hygiene fixes
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

# ---------------------------------------------------------------------------
# Constants & Thresholds
# ---------------------------------------------------------------------------

RULE_SOFT_WARN_BYTES = 18_500
RULE_SOFT_CAP_BYTES = 20_000
RULE_HARD_TRUNCATION_BYTES = 24_000

DEFAULT_GUI_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
DEFAULT_HTTP_TIMEOUT_SEC = 2.2

STATUS_PASS = "PASS"
STATUS_WARN = "WARN"
STATUS_FAIL = "FAIL"
STATUS_INFO = "INFO"

STATUS_RANK = {
    STATUS_PASS: 0,
    STATUS_INFO: 1,
    STATUS_WARN: 2,
    STATUS_FAIL: 3,
}

SECRET_PATTERNS = [
    re.compile(r"(Bearer\s+)[A-Za-z0-9._\-]{8,}", re.IGNORECASE),
    re.compile(r"(cos_live_|pk_|sk_|ghp_|glpat-|xox[baprs]-)[A-Za-z0-9._\-]+"),
    re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"),
]


@dataclass
class CheckResult:
    category: str
    name: str
    status: str
    summary: str
    latency_ms: float = 0.0
    details: Dict[str, Any] = field(default_factory=dict)
    fix_hint: str = ""


@dataclass
class ProcessEntry:
    pid: int
    ppid: int
    cpu_pct: float
    rss_kb: int
    elapsed_sec: int
    etime_raw: str
    command: str


# ---------------------------------------------------------------------------
# Utility Helpers
# ---------------------------------------------------------------------------


def redact_sensitive(text: str, home: Optional[Path] = None) -> str:
    """Redact tokens, emails, and replace personal home path with `~`."""
    if not text:
        return text
    out = text
    h = str(home or Path.home())
    if h and h != "/":
        out = out.replace(h, "~")
    for pat in SECRET_PATTERNS:
        if pat.pattern.startswith("(Bearer"):
            out = pat.sub(r"\1<REDACTED>", out)
        elif "@" in pat.pattern:
            out = pat.sub("<REDACTED_EMAIL>", out)
        else:
            out = pat.sub(r"\1<REDACTED>", out)
    return out


def sanitize_obj(obj: Any, home: Optional[Path] = None) -> Any:
    if isinstance(obj, str):
        return redact_sensitive(obj, home=home)
    if isinstance(obj, list):
        return [sanitize_obj(x, home=home) for x in obj]
    if isinstance(obj, dict):
        return {str(k): sanitize_obj(v, home=home) for k, v in obj.items()}
    return obj


def parse_ps_etime(raw: str) -> int:
    """Parse macOS/POSIX `ps -o etime=` (`[[dd-]hh:]mm:ss`) into total seconds."""
    s = raw.strip()
    if not s:
        return 0
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        try:
            days = int(d_part)
        except ValueError:
            days = 0
    parts = [p for p in s.split(":") if p != ""]
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return 0
    if len(nums) == 3:
        hrs, mins, secs = nums
    elif len(nums) == 2:
        hrs, mins, secs = 0, nums[0], nums[1]
    elif len(nums) == 1:
        hrs, mins, secs = 0, 0, nums[0]
    else:
        return 0
    return days * 86400 + hrs * 3600 + mins * 60 + secs


def capture_process_table() -> List[ProcessEntry]:
    """Capture a single snapshot of running processes in ~35ms."""
    try:
        out = subprocess.check_output(
            ["ps", "-axo", "pid=,ppid=,pcpu=,rss=,etime=,command="],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=2.0,
        )
    except Exception:
        return []

    entries: List[ProcessEntry] = []
    for line in out.splitlines():
        parts = line.strip().split(None, 5)
        if len(parts) < 6:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            cpu = float(parts[2])
            rss = int(parts[3])
            etime_raw = parts[4]
            cmd = parts[5]
        except ValueError:
            continue
        entries.append(
            ProcessEntry(
                pid=pid,
                ppid=ppid,
                cpu_pct=cpu,
                rss_kb=rss,
                elapsed_sec=parse_ps_etime(etime_raw),
                etime_raw=etime_raw,
                command=cmd,
            )
        )
    return entries


def http_json_probe(
    url: str,
    method: str = "GET",
    headers: Optional[Dict[str, str]] = None,
    body: Optional[bytes] = None,
    timeout: float = DEFAULT_HTTP_TIMEOUT_SEC,
) -> Tuple[int, Dict[str, Any], str, float]:
    """Perform a fast HTTP request returning `(status_code, parsed_json, raw_excerpt, latency_ms)`."""
    t0 = time.perf_counter()
    req_headers = {
        "Accept": "application/json",
        "User-Agent": "antigravity-harness-doctor/1.0",
    }
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(url, data=body, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read(262_144).decode("utf-8", errors="replace")
            ms = (time.perf_counter() - t0) * 1000.0
            try:
                parsed = json.loads(raw) if raw.strip() else {}
            except Exception:
                parsed = {}
            return int(resp.status), parsed if isinstance(parsed, dict) else {"data": parsed}, raw[:300], ms
    except urllib.error.HTTPError as err:
        ms = (time.perf_counter() - t0) * 1000.0
        try:
            raw = err.read(32_768).decode("utf-8", errors="replace")
        except Exception:
            raw = ""
        try:
            parsed = json.loads(raw) if raw.strip() else {}
        except Exception:
            parsed = {}
        return int(err.code), parsed if isinstance(parsed, dict) else {}, raw[:300], ms
    except Exception as exc:
        ms = (time.perf_counter() - t0) * 1000.0
        return 0, {}, str(exc)[:260], ms


def lsof_pids(target_path: Path, timeout: float = 1.5) -> List[int]:
    """Return PIDs currently holding `target_path` open."""
    if not target_path.exists():
        return []
    try:
        out = subprocess.check_output(
            ["lsof", "-t", str(target_path)],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=timeout,
        ).strip()
    except Exception:
        return []
    pids: List[int] = []
    for ln in out.splitlines():
        try:
            pids.append(int(ln.strip()))
        except ValueError:
            continue
    return pids


def read_tail_text(path: Path, max_bytes: int = 32_768) -> str:
    if not path.is_file():
        return ""
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            if size > max_bytes:
                fh.seek(size - max_bytes)
            return fh.read().decode("utf-8", errors="replace")
    except Exception:
        return ""


def parse_dotenv_file(path: Path) -> Dict[str, str]:
    env_map: Dict[str, str] = {}
    if not path.is_file():
        return env_map
    try:
        for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            if "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and ((v[0] == v[-1] == '"') or (v[0] == v[-1] == "'")):
                v = v[1:-1]
            env_map[k] = v
    except Exception:
        pass
    return env_map


def count_dir_entries_fast(path: Path) -> int:
    if not path.is_dir():
        return 0
    try:
        with os.scandir(path) as it:
            return sum(1 for _ in it)
    except OSError:
        return 0


def parse_iso_timestamp(ts_str: Optional[str]) -> Optional[dt.datetime]:
    if not ts_str or not isinstance(ts_str, str):
        return None
    clean = ts_str.strip()
    if clean.endswith("Z"):
        clean = clean[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(clean)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
        return parsed
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# Individual Diagnostic Checks
# ---------------------------------------------------------------------------


def check_antigravity_core(home: Path, procs: Sequence[ProcessEntry]) -> List[CheckResult]:
    t0 = time.perf_counter()
    results: List[CheckResult] = []
    agy_dir = home / ".gemini" / "antigravity"

    # 1. language_server_real process & scheduled sidecar workers
    ls_procs = [
        p for p in procs
        if "language_server_real" in p.command and "multicall schedule" not in p.command
    ]
    cron_procs = [
        p for p in procs
        if "language_server_real" in p.command and "multicall schedule" in p.command
    ]
    if not ls_procs:
        results.append(
            CheckResult(
                category="core",
                name="language_server",
                status=STATUS_WARN,
                summary="Antigravity language_server_real process not running (Desktop IDE closed)",
                latency_ms=(time.perf_counter() - t0) * 1000.0,
            )
        )
    else:
        main_ls = max(ls_procs, key=lambda p: p.rss_kb)
        rss_mb = main_ls.rss_kb / 1024.0
        st = STATUS_PASS
        notes: List[str] = []
        if rss_mb > 3200:
            st = STATUS_WARN
            notes.append(f"high RSS {rss_mb:.0f} MB")
        if main_ls.cpu_pct > 180.0:
            st = STATUS_WARN
            notes.append(f"high CPU {main_ls.cpu_pct:.1f}%")
        note_suffix = f" [{', '.join(notes)}]" if notes else ""
        results.append(
            CheckResult(
                category="core",
                name="language_server",
                status=st,
                summary=(
                    f"PID {main_ls.pid} online (CPU {main_ls.cpu_pct:.1f}%, "
                    f"RSS {rss_mb:.0f} MB, uptime {main_ls.etime_raw}, "
                    f"{len(ls_procs)} desktop client(s), "
                    f"{len(cron_procs)} scheduled sidecar workers){note_suffix}"
                ),
                latency_ms=(time.perf_counter() - t0) * 1000.0,
                details={
                    "pid": main_ls.pid,
                    "cpu_pct": main_ls.cpu_pct,
                    "rss_mb": round(rss_mb, 1),
                    "uptime": main_ls.etime_raw,
                    # One standalone language server runs per Antigravity client profile
                    "desktop_clients": len(ls_procs),
                    "client_pids": [p.pid for p in ls_procs],
                    "scheduled_workers": len(cron_procs),
                },
                fix_hint="Restart Antigravity Desktop periodically when language_server_real exceeds 3.5 GB RSS." if st == STATUS_WARN else "",
            )
        )

    # 2. conversation_summaries.db read-only probe + storage footprint
    t1 = time.perf_counter()
    db_path = agy_dir / "conversation_summaries.db"
    wal_path = agy_dir / "conversation_summaries.db-wal"
    if not db_path.is_file():
        results.append(
            CheckResult(
                category="core",
                name="summaries_db",
                status=STATUS_FAIL,
                summary="Missing ~/.gemini/antigravity/conversation_summaries.db",
                latency_ms=(time.perf_counter() - t1) * 1000.0,
            )
        )
    else:
        db_mb = db_path.stat().st_size / (1024.0 * 1024.0)
        wal_mb = (wal_path.stat().st_size / (1024.0 * 1024.0)) if wal_path.is_file() else 0.0
        brain_dirs = count_dir_entries_fast(agy_dir / "brain")
        conv_dirs = count_dir_entries_fast(agy_dir / "conversations")
        vault_brain_dirs = count_dir_entries_fast(agy_dir / "vault" / "brain")
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.5)
            try:
                row_count = int(conn.execute("SELECT COUNT(*) FROM conversation_summaries").fetchone()[0])
            finally:
                conn.close()
            st = STATUS_PASS
            warnings: List[str] = []
            if wal_mb > 16.0:
                st = STATUS_WARN
                warnings.append(f"WAL {wal_mb:.1f} MB uncheckpointed")
            if vault_brain_dirs > 1000:
                if st == STATUS_PASS:
                    st = STATUS_INFO
                warnings.append(f"vault holds {vault_brain_dirs} archived brain dirs")
            warn_str = f" ({'; '.join(warnings)})" if warnings else ""
            results.append(
                CheckResult(
                    category="core",
                    name="summaries_db",
                    status=st,
                    summary=(
                        f"{row_count} summaries ({db_mb:.1f} MB DB, {wal_mb:.1f} MB WAL, "
                        f"{brain_dirs} live brain dirs, {conv_dirs} conv dirs){warn_str}"
                    ),
                    latency_ms=(time.perf_counter() - t1) * 1000.0,
                    details={
                        "summaries_count": row_count,
                        "db_mb": round(db_mb, 2),
                        "wal_mb": round(wal_mb, 2),
                        "brain_dirs": brain_dirs,
                        "conversation_dirs": conv_dirs,
                        "vault_brain_dirs": vault_brain_dirs,
                    },
                )
            )
        except Exception as exc:
            results.append(
                CheckResult(
                    category="core",
                    name="summaries_db",
                    status=STATUS_FAIL,
                    summary=f"Read-only SQLite open failed: {exc}",
                    latency_ms=(time.perf_counter() - t1) * 1000.0,
                )
            )

    return results


def check_rules_and_hooks(home: Path, projects_dir: Optional[Path] = None) -> List[CheckResult]:
    t0 = time.perf_counter()
    results: List[CheckResult] = []
    cfg_dir = home / ".gemini" / "config"
    proj_root = projects_dir or (home / "Projects")

    # 1. Rule-size audit (< 20,000 soft cap, < 24,000 hard truncation limit)
    rule_candidates: List[Tuple[str, Path, bool]] = []
    global_rule = cfg_dir / "GEMINI.md"
    if global_rule.is_file():
        rule_candidates.append(("global:~/.gemini/config/GEMINI.md", global_rule, False))

    if proj_root.is_dir():
        try:
            with os.scandir(proj_root) as it:
                for entry in it:
                    if not entry.is_dir(follow_symlinks=False):
                        continue
                    is_wt = entry.name.endswith("-wt")
                    p_dir = Path(entry.path)
                    for fname in ("GEMINI.md", "AGENTS.md"):
                        fpath = p_dir / fname
                        if fpath.is_file():
                            rule_candidates.append((f"{entry.name}/{fname}", fpath, is_wt))
        except OSError:
            pass

    truncated_main: List[str] = []
    truncated_wt: List[str] = []
    over_soft: List[str] = []
    near_soft: List[str] = []

    global_bytes = global_rule.stat().st_size if global_rule.is_file() else 0
    for label, fpath, is_wt in rule_candidates:
        try:
            sz = fpath.stat().st_size
        except OSError:
            continue
        if sz >= RULE_HARD_TRUNCATION_BYTES:
            if is_wt:
                truncated_wt.append(f"{label}={sz}B")
            else:
                truncated_main.append(f"{label}={sz}B")
        elif sz >= RULE_SOFT_CAP_BYTES:
            over_soft.append(f"{label}={sz}B")
        elif sz >= RULE_SOFT_WARN_BYTES:
            near_soft.append(f"{label}={sz}B")

    if truncated_main:
        st = STATUS_FAIL
        msg = f"TRUNCATED (>24KB): {', '.join(truncated_main[:4])}"
    elif truncated_wt or over_soft or near_soft:
        st = STATUS_WARN
        parts: List[str] = [f"Global GEMINI.md={global_bytes}B/{RULE_SOFT_CAP_BYTES}B"]
        if over_soft:
            parts.append(f">20KB: {', '.join(over_soft[:3])}")
        if truncated_wt:
            parts.append(f"{len(truncated_wt)} stale worktree GEMINI.md >24KB ({truncated_wt[0]})")
        elif near_soft:
            parts.append(f"near 20KB cap ({ RULE_SOFT_CAP_BYTES - global_bytes }B left)")
        msg = "; ".join(parts)
    else:
        st = STATUS_PASS
        msg = f"All {len(rule_candidates)} rule files within <20KB cap (global GEMINI.md={global_bytes}B)"

    results.append(
        CheckResult(
            category="rules",
            name="rule_byte_caps",
            status=st,
            summary=msg,
            latency_ms=(time.perf_counter() - t0) * 1000.0,
            details={
                "global_gemini_md_bytes": global_bytes,
                "checked_files_count": len(rule_candidates),
                "truncated_main": truncated_main,
                "truncated_worktrees": truncated_wt,
                "over_soft_cap": over_soft,
                "near_soft_cap": near_soft,
            },
            fix_hint=(
                "Keep every GEMINI.md/AGENTS.md < 20,000 bytes (Antigravity silently truncates at 24,000 bytes); "
                "rebase or prune stale *-wt worktrees with legacy oversized GEMINI.md."
                if st != STATUS_PASS else ""
            ),
        )
    )

    # 2. Hooks audit (`~/.gemini/config/hooks.json`)
    t1 = time.perf_counter()
    hooks_file = cfg_dir / "hooks.json"
    if not hooks_file.is_file():
        results.append(
            CheckResult(
                category="rules",
                name="hooks_config",
                status=STATUS_INFO,
                summary="No ~/.gemini/config/hooks.json configured",
                latency_ms=(time.perf_counter() - t1) * 1000.0,
            )
        )
    else:
        try:
            hooks_data = json.loads(hooks_file.read_text(encoding="utf-8"))
            bare_gui_bins: List[str] = []
            missing_scripts: List[str] = []
            hook_count = 0

            def _inspect_cmd(group_name: str, cmd_str: str) -> None:
                nonlocal hook_count
                hook_count += 1
                tokens = cmd_str.strip().split()
                if not tokens:
                    return
                exe = tokens[0]
                if "/" in exe:
                    if not Path(exe).is_file():
                        missing_scripts.append(f"{group_name}:{exe}")
                else:
                    if shutil.which(exe, path=DEFAULT_GUI_PATH) is None:
                        bare_gui_bins.append(f"{group_name}:{exe}")
                for tok in tokens[1:]:
                    if tok.startswith("/") and (tok.endswith(".mjs") or tok.endswith(".js") or tok.endswith(".py") or tok.endswith(".sh")):
                        if not Path(tok).is_file():
                            missing_scripts.append(f"{group_name}:{Path(tok).name}")

            for grp, spec in (hooks_data.items() if isinstance(hooks_data, dict) else []):
                if not isinstance(spec, dict) or not spec.get("enabled", True):
                    continue
                for phase_key, phase_val in spec.items():
                    if not isinstance(phase_val, list):
                        continue
                    for item in phase_val:
                        if not isinstance(item, dict):
                            continue
                        if "command" in item:
                            _inspect_cmd(grp, str(item["command"]))
                        for sub_h in item.get("hooks", []) if isinstance(item.get("hooks"), list) else []:
                            if isinstance(sub_h, dict) and "command" in sub_h:
                                _inspect_cmd(grp, str(sub_h["command"]))

            if missing_scripts:
                hst = STATUS_FAIL
                hsum = f"Missing hook binaries/scripts: {', '.join(missing_scripts)}"
            elif bare_gui_bins:
                hst = STATUS_WARN
                hsum = f"Bare binary not in macOS GUI PATH ({DEFAULT_GUI_PATH}): {', '.join(bare_gui_bins)}"
            else:
                hst = STATUS_PASS
                hsum = f"{hook_count} active hook commands verified (absolute GUI-safe paths)"

            results.append(
                CheckResult(
                    category="rules",
                    name="hooks_config",
                    status=hst,
                    summary=hsum,
                    latency_ms=(time.perf_counter() - t1) * 1000.0,
                    details={
                        "hook_commands_checked": hook_count,
                        "bare_gui_binaries": bare_gui_bins,
                        "missing_scripts": missing_scripts,
                    },
                    fix_hint="Run `./harness_doctor.py --fix-safe` to pin bare `node` commands to their absolute binary path." if bare_gui_bins else "",
                )
            )
        except Exception as exc:
            results.append(
                CheckResult(
                    category="rules",
                    name="hooks_config",
                    status=STATUS_FAIL,
                    summary=f"Invalid hooks.json: {exc}",
                    latency_ms=(time.perf_counter() - t1) * 1000.0,
                )
            )

    return results


def check_daemon_hud(procs: Sequence[ProcessEntry]) -> CheckResult:
    """Check `:17389` AntigravityHUD (`WatchBridgeServer`) & Quick Tunnel."""
    t0 = time.perf_counter()
    hud_procs = [p for p in procs if "AntigravityHUD.app/Contents/MacOS/AntigravityHUD" in p.command]
    tunnel_procs = [p for p in procs if "cloudflared" in p.command and "17389" in p.command]

    # Prefer fast /api/health if deployed, then /api/status for live agent counters
    h_code, h_json, _, h_ms = http_json_probe("http://127.0.0.1:17389/api/health", timeout=1.2)
    s_code, s_json, s_raw, s_ms = http_json_probe("http://127.0.0.1:17389/api/status", timeout=2.5)
    total_ms = (time.perf_counter() - t0) * 1000.0

    if s_code == 200 and s_json.get("ok"):
        active = int(s_json.get("activeCount") or 0)
        waiting = int(s_json.get("waitingCount") or 0)
        completed = int(s_json.get("completedCount") or 0)
        has_tunnel = bool(s_json.get("tunnelURL")) or bool(tunnel_procs)
        fast_health = h_code == 200 and bool(h_json.get("ok"))

        st = STATUS_PASS
        notes: List[str] = []
        if len(hud_procs) > 1:
            st = STATUS_WARN
            notes.append(f"split-brain {len(hud_procs)} HUD instances")
        if s_ms > 1500.0:
            st = STATUS_WARN
            notes.append(f"/api/status slow ({s_ms:.0f}ms @MainActor contention)")
        if not fast_health:
            notes.append("legacy binary without lock-free /api/health")

        note_str = f" [{'; '.join(notes)}]" if notes else ""
        return CheckResult(
            category="daemons",
            name="antigravity_hud:17389",
            status=st,
            summary=(
                f"Online in {s_ms:.0f}ms (active={active}, waiting={waiting}, "
                f"done={completed}, tunnel={'up' if has_tunnel else 'off'}){note_str}"
            ),
            latency_ms=s_ms,
            details={
                "status_http": s_code,
                "status_latency_ms": round(s_ms, 1),
                "fast_health_endpoint": fast_health,
                "fast_health_latency_ms": round(h_ms, 1),
                "active_chats": active,
                "waiting_chats": waiting,
                "completed_chats": completed,
                "tunnel_up": has_tunnel,
                "hud_pids": [p.pid for p in hud_procs],
            },
            fix_hint=(
                "Deploy updated AntigravityHUD (`make install-mac`) for <1ms lock-free `/api/health` under heavy agent concurrency."
                if (not fast_health or s_ms > 1500.0) else ""
            ),
        )

    if h_code == 200 and h_json.get("ok"):
        return CheckResult(
            category="daemons",
            name="antigravity_hud:17389",
            status=STATUS_WARN,
            summary=f"/api/health online ({h_ms:.0f}ms), but /api/status timed out ({s_ms:.0f}ms @MainActor busy)",
            latency_ms=total_ms,
            fix_hint="AntigravityHUD @MainActor is saturated by concurrent chat stream scans.",
        )

    return CheckResult(
        category="daemons",
        name="antigravity_hud:17389",
        status=STATUS_FAIL,
        summary=f"Unreachable or timed out ({s_ms:.0f}ms, HTTP {s_code}): {s_raw[:120] or 'no response'}",
        latency_ms=total_ms,
        fix_hint="Restart HUD via `launchctl kickstart -k gui/$(id -u)/com.solotounicorn.AntigravityHUD`.",
    )


def check_daemon_lifelog(home: Path) -> CheckResult:
    """Check `:17420` Lifelog daemon, iPhone sync heartbeat, and audit anomaly count."""
    code, data, raw, ms = http_json_probe("http://127.0.0.1:17420/api/v1/status", timeout=2.2)
    if code != 200 or not data.get("ok"):
        return CheckResult(
            category="daemons",
            name="lifelog:17420",
            status=STATUS_FAIL,
            summary=f"Unreachable (HTTP {code}, {ms:.0f}ms): {raw[:120]}",
            latency_ms=ms,
            fix_hint="Check `~/Library/Application Support/Lifelog/logs/daemon.err.log`.",
        )

    anomalies_24h = int(data.get("audit_anomalies_last_24h") or 0)
    has_tunnel = bool(data.get("tunnel_url"))
    hb = str(data.get("last_heartbeat_at") or "")
    err_log = home / "Library" / "Application Support" / "Lifelog" / "logs" / "daemon.err.log"
    err_tail = read_tail_text(err_log, 8192)
    has_tmp_race = "daemon_state.tmp" in err_tail

    st = STATUS_PASS
    notes: List[str] = []
    if anomalies_24h > 100:
        st = STATUS_WARN
        notes.append(f"{anomalies_24h} audit anomalies/24h (suppressed/duplicate advisor loop)")
    if has_tmp_race:
        st = STATUS_WARN
        notes.append("concurrent _save_state() daemon_state.tmp race in daemon.err.log")

    note_str = f" [{'; '.join(notes)}]" if notes else ""
    return CheckResult(
        category="daemons",
        name="lifelog:17420",
        status=st,
        summary=(
            f"Online in {ms:.0f}ms (tunnel={'up' if has_tunnel else 'off'}, "
            f"last_hb={hb[-8:] if hb else 'n/a'}, anomalies_24h={anomalies_24h}){note_str}"
        ),
        latency_ms=ms,
        details={
            "latency_ms": round(ms, 1),
            "tunnel_up": has_tunnel,
            "last_heartbeat_at": hb,
            "audit_anomalies_last_24h": anomalies_24h,
            "save_state_tmp_race": has_tmp_race,
        },
        fix_hint=(
            "Use unique per-thread temp file (`daemon_state.<tid>.tmp`) + threading.Lock in `lifelog_daemon._save_state()`, "
            "and isolate pytest runs from live Lifelog `ops_notify`."
            if st == STATUS_WARN else ""
        ),
    )


def check_daemon_day_copilot(home: Path, procs: Sequence[ProcessEntry]) -> CheckResult:
    """Check `:17435` DayCopilot daemon latency, tick freshness, SQLite lock storms, and zombie children."""
    dc_procs = [p for p in procs if "day_copilot" in p.command and "daemon" in p.command]
    dc_pid = dc_procs[0].pid if dc_procs else 0
    zombies = [p for p in procs if dc_pid and p.ppid == dc_pid and "<defunct>" in p.command]

    app_dir = home / "Library" / "Application Support" / "DayCopilot"
    daemon_log_tail = read_tail_text(app_dir / "daemon.log", 24_576)
    recent_db_locks = daemon_log_tail.count("database is locked")
    recent_broken_pipes = daemon_log_tail.count("Broken pipe")
    err_log = app_dir / "launchd.err.log"
    err_log_mb = (err_log.stat().st_size / (1024.0 * 1024.0)) if err_log.is_file() else 0.0

    code, data, raw, ms = http_json_probe("http://127.0.0.1:17435/api/v1/health", timeout=2.5)
    if code != 200 or not data.get("ok"):
        return CheckResult(
            category="daemons",
            name="day_copilot:17435",
            status=STATUS_FAIL,
            summary=(
                f"HTTP health timed out / failed ({ms:.0f}ms, HTTP {code}); "
                f"recent log locks={recent_db_locks}, broken_pipes={recent_broken_pipes}, err_log={err_log_mb:.1f}MB"
            ),
            latency_ms=ms,
            details={
                "pid": dc_pid,
                "http_code": code,
                "latency_ms": round(ms, 1),
                "recent_db_locks": recent_db_locks,
                "recent_broken_pipes": recent_broken_pipes,
                "err_log_mb": round(err_log_mb, 2),
                "zombie_children": len(zombies),
            },
            fix_hint=(
                "DayCopilot `/api/v1/health` blocks on synchronous `:17389/api/status` + locked `day_copilot.sqlite`; "
                "enable WAL `busy_timeout=5000`, decouple health from bridge RPC, and add timeout on Cognee/TDLib worker calls."
            ),
        )

    now = dt.datetime.now().astimezone()
    last_tick_str = str(data.get("last_tick_at") or "")
    last_tick_dt = parse_iso_timestamp(last_tick_str)
    tick_age_sec = (now - last_tick_dt).total_seconds() if last_tick_dt else -1.0
    bridge_seen = bool(data.get("antigravity_bridge_online"))

    issues: List[str] = []
    st = STATUS_PASS
    if tick_age_sec > 300:
        st = STATUS_FAIL
        issues.append(f"tick frozen {tick_age_sec / 60.0:.1f}m ago ({last_tick_str})")
    elif tick_age_sec > 150:
        st = STATUS_WARN
        issues.append(f"tick delayed {tick_age_sec:.0f}s")

    if ms > 1200.0:
        if st == STATUS_PASS:
            st = STATUS_WARN
        issues.append(f"slow health {ms:.0f}ms")
    if not bridge_seen:
        if st == STATUS_PASS:
            st = STATUS_WARN
        issues.append("antigravity_bridge_online=false (2s /api/status timeout)")
    if recent_db_locks > 0 or recent_broken_pipes > 3:
        if st == STATUS_PASS:
            st = STATUS_WARN
        issues.append(f"SQLite locks={recent_db_locks}, broken_pipes={recent_broken_pipes}")
    if zombies:
        if st == STATUS_PASS:
            st = STATUS_WARN
        issues.append(f"{len(zombies)} <defunct> child")

    issue_str = f" [{'; '.join(issues)}]" if issues else ""
    return CheckResult(
        category="daemons",
        name="day_copilot:17435",
        status=st,
        summary=f"PID {data.get('pid')} responded in {ms:.0f}ms{issue_str}",
        latency_ms=ms,
        details={
            "pid": data.get("pid"),
            "latency_ms": round(ms, 1),
            "last_tick_at": last_tick_str,
            "tick_age_sec": round(tick_age_sec, 1),
            "antigravity_bridge_online": bridge_seen,
            "pending_voice_tasks": data.get("pending_voice_tasks_count"),
            "recent_db_locks": recent_db_locks,
            "recent_broken_pipes": recent_broken_pipes,
            "err_log_mb": round(err_log_mb, 2),
            "zombie_children": len(zombies),
        },
        fix_hint=(
            "Main daemon loop starved by synchronous TDLib/Cognee calls & SQLite lock contention; "
            "switch `is_online()` to `/api/health`, set SQLite `busy_timeout=5000`, and guard `BrokenPipeError` in `_send_json`."
            if st != STATUS_PASS else ""
        ),
    )


def check_agent_chrome_and_recorder(home: Path, procs: Sequence[ProcessEntry]) -> List[CheckResult]:
    """Check `:9222` Unified Agent Chrome tabs/CPU and BrowserRecorder health."""
    results: List[CheckResult] = []
    v_code, v_data, v_raw, v_ms = http_json_probe("http://127.0.0.1:9222/json/version", timeout=1.8)
    if v_code != 200:
        results.append(
            CheckResult(
                category="daemons",
                name="agent_chrome:9222",
                status=STATUS_FAIL,
                summary=f"Unified Agent Chrome (:9222) offline (HTTP {v_code}): {v_raw[:100]}",
                latency_ms=v_ms,
                fix_hint="Launch Unified Agent Chrome on 127.0.0.1:9222 (`~/.config/google-flow-chrome`).",
            )
        )
    else:
        l_code, l_obj, _, l_ms = http_json_probe("http://127.0.0.1:9222/json/list", timeout=1.8)
        targets = l_obj.get("data", []) if isinstance(l_obj.get("data"), list) else []
        pages = [t for t in targets if isinstance(t, dict) and t.get("type") == "page"]
        captchas = [
            t for t in targets
            if isinstance(t, dict) and "recaptcha" in str(t.get("url", "")).lower()
        ]
        social_linger: List[str] = []
        for p in pages:
            u = str(p.get("url") or "").lower()
            for dom in ("x.com", "twitter.com", "linkedin.com", "facebook.com"):
                if dom in u and dom not in social_linger:
                    social_linger.append(dom)

        chrome_9222_procs = [p for p in procs if "google-flow-chrome" in p.command or "remote-debugging-port=9222" in p.command]
        chrome_cpu = sum(p.cpu_pct for p in chrome_9222_procs)
        chrome_rss_mb = sum(p.rss_kb for p in chrome_9222_procs) / 1024.0

        st = STATUS_PASS
        notes: List[str] = []
        if len(pages) > 10:
            st = STATUS_WARN
            notes.append(f"{len(pages)} unclosed page tabs with timer-throttling disabled")
        if social_linger:
            st = STATUS_WARN
            notes.append(f"lingering social tabs ({', '.join(social_linger)}) trigger idle screen recordings")
        if captchas:
            st = STATUS_WARN
            notes.append(f"{len(captchas)} reCAPTCHA iframe(s) mounted")

        note_str = f" [{'; '.join(notes)}]" if notes else ""
        results.append(
            CheckResult(
                category="daemons",
                name="agent_chrome:9222",
                status=st,
                summary=(
                    f"{v_data.get('Browser', 'Chrome')} online ({len(pages)} page tabs, "
                    f"{len(targets)} targets, CPU {chrome_cpu:.1f}%, RSS {chrome_rss_mb:.0f} MB){note_str}"
                ),
                latency_ms=v_ms + l_ms,
                details={
                    "browser": v_data.get("Browser"),
                    "page_tabs_count": len(pages),
                    "total_targets_count": len(targets),
                    "lingering_social_domains": social_linger,
                    "recaptcha_iframes": len(captchas),
                    "cpu_pct": round(chrome_cpu, 1),
                    "rss_mb": round(chrome_rss_mb, 1),
                },
                fix_hint=(
                    "Close idle background tabs after MCP runs so `--disable-background-timer-throttling` and BrowserRecorder stay near 0% idle CPU."
                    if st == STATUS_WARN else ""
                ),
            )
        )

    # BrowserRecorder & Tray check
    t1 = time.perf_counter()
    rec_procs = [p for p in procs if "recorder_daemon.mjs" in p.command]
    tray_procs = [p for p in procs if "BrowserRecorderTray" in p.command]
    rec_log = home / "Projects" / "social-media" / ".locks" / "logs" / "browser_recorder.log"
    rec_tail = read_tail_text(rec_log, 16_384)
    has_listener_leak = "MaxListenersExceededWarning" in rec_tail

    if not rec_procs or not tray_procs:
        rst = STATUS_WARN
        rsum = f"recorder={'up' if rec_procs else 'DOWN'}, focus_guard_tray={'up' if tray_procs else 'DOWN'}"
    elif has_listener_leak:
        rst = STATUS_WARN
        rsum = f"Recorder PID {rec_procs[0].pid} + FocusGuard Tray PID {tray_procs[0].pid} online [Socket MaxListenersExceededWarning in log]"
    else:
        rst = STATUS_PASS
        rsum = f"Recorder PID {rec_procs[0].pid} + FocusGuard Tray PID {tray_procs[0].pid} online"

    results.append(
        CheckResult(
            category="daemons",
            name="browser_recorder",
            status=rst,
            summary=rsum,
            latency_ms=(time.perf_counter() - t1) * 1000.0,
            details={
                "recorder_running": bool(rec_procs),
                "tray_running": bool(tray_procs),
                "socket_listener_leak_warning": has_listener_leak,
            },
            fix_hint=(
                "Skip recording idle 0-click social/auth background tabs in `recorder_daemon.mjs` and detach socket `drain` listeners."
                if has_listener_leak else ""
            ),
        )
    )
    return results


def check_daemon_ollama() -> CheckResult:
    """Check `:11434` local Ollama model server."""
    code, data, raw, ms = http_json_probe("http://127.0.0.1:11434/api/tags", timeout=1.8)
    if code != 200:
        return CheckResult(
            category="daemons",
            name="ollama:11434",
            status=STATUS_WARN,
            summary=f"Offline (HTTP {code}): {raw[:100]}",
            latency_ms=ms,
            fix_hint="Start Ollama.app for local Walk-and-Talk voice task routing (`qwen3.5-fast`).",
        )
    models = [str(m.get("name") or "") for m in (data.get("models") or []) if isinstance(m, dict)]
    return CheckResult(
        category="daemons",
        name="ollama:11434",
        status=STATUS_PASS,
        summary=f"Online in {ms:.0f}ms ({len(models)} local models: {', '.join(models[:3])})",
        latency_ms=ms,
        details={"models": models},
    )


def check_cognee_rag(home: Path, procs: Sequence[ProcessEntry]) -> CheckResult:
    """Audit `cognee-memory` Kuzu exclusive file lock contention, worker CPU/RSS, and 24h sync history."""
    t0 = time.perf_counter()
    cog_dir = home / ".gemini" / "antigravity" / "scratch" / "cognee-memory"
    if not cog_dir.is_dir():
        return CheckResult(
            category="knowledge_rag",
            name="cognee_memory",
            status=STATUS_WARN,
            summary="Cognee memory directory not found at ~/.gemini/antigravity/scratch/cognee-memory",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    cog_procs = [p for p in procs if "cognee-memory" in p.command or "cognee-mcp" in p.command]
    total_cpu = sum(p.cpu_pct for p in cog_procs)
    total_rss_mb = sum(p.rss_kb for p in cog_procs) / 1024.0
    stale_workers = [
        p for p in cog_procs
        if "multiprocessing.spawn" in p.command and p.elapsed_sec > 86400
    ]
    hot_workers = [p for p in cog_procs if p.cpu_pct >= 35.0]

    kuzu_file = cog_dir / "data" / "system" / "databases" / "cognee_graph_kuzu"
    kuzu_holders = lsof_pids(kuzu_file)
    kuzu_mb = (kuzu_file.stat().st_size / (1024.0 * 1024.0)) if kuzu_file.is_file() else 0.0

    # Parse last 24h of sync_history.jsonl
    hist_file = cog_dir / "logs" / "sync_history.jsonl"
    runs_24h = 0
    errors_24h = 0
    kuzu_lock_errors_24h = 0
    last_error = ""
    cutoff_ts = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=24)
    if hist_file.is_file():
        tail_lines = read_tail_text(hist_file, 65_536).splitlines()
        for ln in tail_lines:
            ln = ln.strip()
            if not ln.startswith("{"):
                continue
            try:
                row = json.loads(ln)
            except Exception:
                continue
            ts = parse_iso_timestamp(row.get("started_at"))
            if ts and ts.astimezone(dt.timezone.utc) >= cutoff_ts:
                runs_24h += 1
                if row.get("status") == "error" or int(row.get("errors_count") or 0) > 0:
                    errors_24h += 1
                    err_txt = str(row.get("error") or "")
                    last_error = err_txt.splitlines()[0][:120]
                    if "cognee_graph_kuzu" in err_txt or "Could not set lock" in err_txt:
                        kuzu_lock_errors_24h += 1

    st = STATUS_PASS
    issues: List[str] = []
    if total_cpu >= 80.0:
        st = STATUS_WARN
        issues.append(f"high CPU {total_cpu:.1f}% across {len(cog_procs)} procs")
    elif hot_workers:
        st = STATUS_WARN
        issues.append(f"active worker PID {hot_workers[0].pid} at {hot_workers[0].cpu_pct:.1f}% CPU")
    if kuzu_lock_errors_24h > 0 or errors_24h > 0:
        st = STATUS_WARN
        issues.append(f"{errors_24h} sync errors/24h ({kuzu_lock_errors_24h} Kuzu lock collisions)")
    if runs_24h > 40:
        st = STATUS_WARN
        issues.append(f"sync storm ({runs_24h} runs/24h)")
    if stale_workers:
        if st == STATUS_PASS:
            st = STATUS_WARN
        issues.append(f"{len(stale_workers)} multiprocessing worker(s) >24h old")

    lock_info = f"locked by PID {kuzu_holders[0]}" if kuzu_holders else "unlocked"
    issue_str = f" [{'; '.join(issues)}]" if issues else ""
    return CheckResult(
        category="knowledge_rag",
        name="cognee_memory",
        status=st,
        summary=(
            f"Kuzu {kuzu_mb:.0f}MB ({lock_info}), {len(cog_procs)} procs "
            f"(CPU {total_cpu:.1f}%, RSS {total_rss_mb:.0f}MB), 24h syncs={runs_24h}, errs={errors_24h}{issue_str}"
        ),
        latency_ms=(time.perf_counter() - t0) * 1000.0,
        details={
            "kuzu_size_mb": round(kuzu_mb, 1),
            "kuzu_lock_holder_pids": kuzu_holders,
            "process_count": len(cog_procs),
            "total_cpu_pct": round(total_cpu, 1),
            "total_rss_mb": round(total_rss_mb, 1),
            "stale_worker_pids": [p.pid for p in stale_workers],
            "runs_last_24h": runs_24h,
            "errors_last_24h": errors_24h,
            "kuzu_lock_errors_last_24h": kuzu_lock_errors_24h,
            "last_error": last_error,
        },
        fix_hint=(
            "Serialize all Cognee writers/readers behind a single local FastEmbed/LanceDB daemon or flock queue, "
            "and debounce `lifelog_transcripts` syncs from 1-2m to >=30m so Kuzu is not locked during `cognee:recall` or `03:30` nightly sync."
            if st != STATUS_PASS else ""
        ),
    )


def _load_mcp_remote_cached_token(home: Path, url: str) -> Optional[str]:
    """Read cached OAuth bearer token from `~/.mcp-auth/mcp-remote-v1/<md5(url)>_tokens.json` if available."""
    url_hash = hashlib.md5(url.encode("utf-8")).hexdigest()
    tok_file = home / ".mcp-auth" / "mcp-remote-v1" / f"{url_hash}_tokens.json"
    if not tok_file.is_file():
        return None
    try:
        data = json.loads(tok_file.read_text(encoding="utf-8"))
        tok = str(data.get("access_token") or "").strip()
        return tok or None
    except Exception:
        return None


def _probe_remote_mcp_initialize(
    name: str,
    url: str,
    headers: Dict[str, str],
    timeout: float = 2.2,
) -> Tuple[str, str, float]:
    """Send a stateless JSON-RPC `initialize` probe to a remote HTTP MCP server."""
    payload = json.dumps(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "antigravity-harness-doctor", "version": "1.0.0"},
            },
        }
    ).encode("utf-8")
    req_headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    }
    req_headers.update(headers)
    code, data, raw, ms = http_json_probe(url, method="POST", headers=req_headers, body=payload, timeout=timeout)
    if code == 200 and ("result" in data or "event:" in raw or "protocolVersion" in raw):
        return STATUS_PASS, f"HTTP 200 JSON-RPC initialize OK ({ms:.0f}ms)", ms
    if code in (401, 403):
        err_desc = str(data.get("error_description") or data.get("error") or raw[:90]).strip()
        return STATUS_FAIL, f"HTTP {code} auth rejected ({err_desc})", ms
    if code == 0:
        return STATUS_FAIL, f"Network/timeout ({ms:.0f}ms): {raw[:90]}", ms
    return STATUS_WARN, f"HTTP {code} ({ms:.0f}ms): {raw[:90]}", ms


def check_mcp_servers(home: Path, offline: bool = False) -> List[CheckResult]:
    """Audit all MCP servers in `~/.gemini/config/mcp_config.json` & `~/.gemini/antigravity/mcp_config.json`."""
    t0 = time.perf_counter()
    primary_cfg_path = home / ".gemini" / "config" / "mcp_config.json"
    secondary_cfg_path = home / ".gemini" / "antigravity" / "mcp_config.json"
    schema_root = home / ".gemini" / "antigravity" / "mcp"

    if not primary_cfg_path.is_file():
        return [
            CheckResult(
                category="mcp",
                name="mcp_config",
                status=STATUS_FAIL,
                summary="Missing ~/.gemini/config/mcp_config.json",
                latency_ms=(time.perf_counter() - t0) * 1000.0,
            )
        ]

    try:
        primary_servers: Dict[str, Any] = json.loads(primary_cfg_path.read_text(encoding="utf-8")).get("mcpServers", {})
    except Exception as exc:
        return [
            CheckResult(
                category="mcp",
                name="mcp_config",
                status=STATUS_FAIL,
                summary=f"Failed to parse mcp_config.json: {exc}",
                latency_ms=(time.perf_counter() - t0) * 1000.0,
            )
        ]

    secondary_servers: Dict[str, Any] = {}
    if secondary_cfg_path.is_file():
        try:
            secondary_servers = json.loads(secondary_cfg_path.read_text(encoding="utf-8")).get("mcpServers", {})
        except Exception:
            secondary_servers = {}

    duplicate_names = sorted(set(primary_servers.keys()) & set(secondary_servers.keys()))
    all_configured = set(primary_servers.keys()) | set(secondary_servers.keys())
    orphan_schemas: List[str] = []
    if schema_root.is_dir():
        for entry in sorted(os.listdir(schema_root)):
            if (schema_root / entry).is_dir() and entry not in all_configured:
                orphan_schemas.append(entry)

    stdio_ok: List[str] = []
    stdio_bare_bin: List[str] = []
    stdio_missing: List[str] = []
    archived_paths: List[str] = []
    remote_targets: List[Tuple[str, str, Dict[str, str], bool]] = []

    for name, spec in sorted(primary_servers.items()):
        if not isinstance(spec, dict):
            continue
        remote_url = str(spec.get("url") or spec.get("serverUrl") or "").strip()
        if remote_url:
            hdrs = {str(k): str(v) for k, v in (spec.get("headers") or {}).items()} if isinstance(spec.get("headers"), dict) else {}
            remote_targets.append((name, remote_url, hdrs, False))
            continue

        cmd = str(spec.get("command") or "").strip()
        args = [str(a) for a in (spec.get("args") or []) if isinstance(a, (str, int, float))]

        # Check if wrapped via `mcp-remote <https://...>`
        if "mcp-remote" in args:
            for a in args:
                if a.startswith("https://") or a.startswith("http://"):
                    tok = _load_mcp_remote_cached_token(home, a)
                    hdrs = {"Authorization": f"Bearer {tok}"} if tok else {}
                    remote_targets.append((name, a, hdrs, True))
                    break

        if not cmd:
            stdio_missing.append(f"{name}:empty_command")
            continue

        if "/" in cmd:
            if not Path(cmd).is_file():
                stdio_missing.append(f"{name}:{cmd}")
                continue
        else:
            if shutil.which(cmd) is None:
                stdio_missing.append(f"{name}:{cmd}")
                continue
            if shutil.which(cmd, path=DEFAULT_GUI_PATH) is None:
                stdio_bare_bin.append(f"{name}:{cmd}")

        # Verify script argument path if present
        script_missing = False
        for a in args:
            if a.startswith("/") and (
                a.endswith(".py") or a.endswith(".js") or a.endswith(".mjs") or a.endswith(".sh")
            ):
                if "/archive/" in a:
                    archived_paths.append(f"{name}:{Path(a).name}")
                if not Path(a).is_file():
                    stdio_missing.append(f"{name}:{a}")
                    script_missing = True
        if not script_missing:
            stdio_ok.append(name)

    results: List[CheckResult] = []
    st_stdio = STATUS_PASS
    notes: List[str] = []
    if stdio_missing:
        st_stdio = STATUS_FAIL
        notes.append(f"missing={', '.join(stdio_missing[:4])}")
    if stdio_bare_bin:
        if st_stdio == STATUS_PASS:
            st_stdio = STATUS_WARN
        notes.append(f"{len(stdio_bare_bin)} use bare `node`/`npx` outside default GUI PATH")
    if duplicate_names:
        notes.append(f"duplicate in antigravity/mcp_config.json: {', '.join(duplicate_names)}")
    if orphan_schemas:
        notes.append(f"stale schema dirs: {', '.join(orphan_schemas)}")
    if archived_paths:
        notes.append(f"archive path: {', '.join(archived_paths)}")

    note_str = f" [{'; '.join(notes)}]" if notes else ""
    results.append(
        CheckResult(
            category="mcp",
            name="mcp_stdio_inventory",
            status=st_stdio,
            summary=f"{len(stdio_ok)}/{len(primary_servers) - len([r for r in remote_targets if not r[3]])} local stdio MCP entrypoints verified{note_str}",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
            details={
                "total_configured": len(primary_servers),
                "stdio_verified_count": len(stdio_ok),
                "stdio_missing": stdio_missing,
                "stdio_bare_gui_binaries": stdio_bare_bin,
                "duplicate_configs": duplicate_names,
                "orphan_schema_dirs": orphan_schemas,
                "archived_entrypoints": archived_paths,
            },
            fix_hint=(
                "Pin `node`/`npx` in `mcp_config.json` to absolute `~/.local/bin/node` paths and clean stale `~/.gemini/antigravity/mcp/` folders."
                if st_stdio != STATUS_PASS else ""
            ),
        )
    )

    if not offline and remote_targets:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(remote_targets))) as pool:
            futs = {
                pool.submit(_probe_remote_mcp_initialize, name, url, hdrs): (name, url, via_proxy)
                for name, url, hdrs, via_proxy in remote_targets
            }
            for fut, (name, url, via_proxy) in futs.items():
                rst, rmsg, rms = fut.result()
                hint = ""
                if rst == STATUS_FAIL and "401" in rmsg:
                    hint = (
                        f"Configure `{name}` via `npx -y mcp-remote {url}` (or pass an `Authorization: Bearer` header) "
                        f"and complete one-time OAuth login."
                    )
                results.append(
                    CheckResult(
                        category="mcp",
                        name=f"mcp_remote:{name}",
                        status=rst,
                        summary=f"{rmsg} [{'mcp-remote' if via_proxy else 'direct HTTP'}]",
                        latency_ms=rms,
                        details={"url": url, "via_mcp_remote": via_proxy},
                        fix_hint=hint,
                    )
                )

    return results


def _probe_google_oauth_file(cred_path: Path, label: str, offline: bool) -> CheckResult:
    t0 = time.perf_counter()
    if not cred_path.is_file():
        return CheckResult(
            category="auth_sources",
            name=label,
            status=STATUS_WARN,
            summary=f"Credential file not found ({cred_path.name})",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )
    try:
        cred = json.loads(cred_path.read_text(encoding="utf-8"))
    except Exception as exc:
        return CheckResult(
            category="auth_sources",
            name=label,
            status=STATUS_FAIL,
            summary=f"Corrupt JSON in {cred_path.name}: {exc}",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    refresh_token = str(cred.get("refresh_token") or "").strip()
    client_id = str(cred.get("client_id") or "").strip()
    client_secret = str(cred.get("client_secret") or "").strip()
    scopes = cred.get("scopes") or []

    if not refresh_token or not client_id or not client_secret:
        return CheckResult(
            category="auth_sources",
            name=label,
            status=STATUS_FAIL,
            summary=f"Missing refresh_token or client_id in {cred_path.name}",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    if offline:
        return CheckResult(
            category="auth_sources",
            name=label,
            status=STATUS_PASS,
            summary=f"Present on disk ({len(scopes)} OAuth scopes, offline check)",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    # Non-mutating live refresh grant verification against Google OAuth2 endpoint
    token_uri = str(cred.get("token_uri") or "https://oauth2.googleapis.com/token")
    form = urllib.parse.urlencode(
        {
            "client_id": client_id,
            "client_secret": client_secret,
            "refresh_token": refresh_token,
            "grant_type": "refresh_token",
        }
    ).encode("utf-8")
    code, data, raw, ms = http_json_probe(
        token_uri,
        method="POST",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        body=form,
        timeout=2.2,
    )
    if code == 200 and data.get("access_token"):
        return CheckResult(
            category="auth_sources",
            name=label,
            status=STATUS_PASS,
            summary=f"OAuth refresh_token live & valid ({len(scopes)} scopes, {ms:.0f}ms)",
            latency_ms=ms,
            details={"scopes_count": len(scopes)},
        )

    err_code = str(data.get("error") or f"http_{code}")
    err_desc = str(data.get("error_description") or raw[:100])
    return CheckResult(
        category="auth_sources",
        name=label,
        status=STATUS_FAIL,
        summary=f"OAuth token FAILED ({err_code}: {err_desc})",
        latency_ms=ms,
        details={"error": err_code, "error_description": err_desc, "scopes": scopes},
        fix_hint=(
            f"Re-authorize `{cred_path.name}` and publish the GCP OAuth consent screen from 'Testing' to "
            "'In production' so Google stops expiring refresh tokens every 7 days."
        ),
    )


def _probe_telegram_health(home: Path, offline: bool) -> CheckResult:
    t0 = time.perf_counter()
    td_repo = home / "Projects" / "telegram-tdlib-manager"
    env_map = parse_dotenv_file(td_repo / ".env")
    binlog = td_repo / "tdlib_data" / "database" / "td.binlog"
    holders = lsof_pids(binlog)

    holder_desc = "unlocked"
    holder_kind = "none"
    if holders:
        try:
            ps_cmd = subprocess.check_output(
                ["ps", "-p", str(holders[0]), "-o", "command="],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=1.0,
            ).strip()
        except Exception:
            ps_cmd = ""
        if "rpc_daemon.py" in ps_cmd:
            holder_kind = "rpc_daemon"
            holder_desc = f"rpc_daemon.py (PID {holders[0]})"
        elif "relink" in ps_cmd or "qr" in ps_cmd:
            holder_kind = "qr_relink"
            holder_desc = f"QR re-auth script waiting for scan (PID {holders[0]})"
        else:
            holder_kind = "external_lock"
            holder_desc = f"external process PID {holders[0]} ({Path(ps_cmd.split()[0]).name if ps_cmd else 'unknown'})"

    bot_ok = False
    bot_ms = 0.0
    bot_token = env_map.get("TELEGRAM_BOT_TOKEN", "").strip()
    if bot_token and not offline:
        b_code, b_data, _, bot_ms = http_json_probe(
            f"https://api.telegram.org/bot{bot_token}/getMe",
            timeout=2.0,
        )
        bot_ok = b_code == 200 and bool(b_data.get("ok"))
    elif bot_token and offline:
        bot_ok = True

    st = STATUS_PASS
    notes: List[str] = []
    if holder_kind == "qr_relink":
        st = STATUS_WARN
        notes.append(f"TDLib locked by {holder_desc}; Userbot MCP blocked until QR scan finishes")
    elif holder_kind == "external_lock":
        st = STATUS_FAIL
        notes.append(f"TDLib td.binlog exclusively locked by {holder_desc}")
    if bot_token and not bot_ok:
        st = STATUS_FAIL
        notes.append("Telegram Bot API getMe failed")

    note_str = f" [{'; '.join(notes)}]" if notes else ""
    return CheckResult(
        category="auth_sources",
        name="telegram_tdlib_and_bot",
        status=st,
        summary=(
            f"Bot API={'OK' if bot_ok else 'FAIL'}, TDLib binlog={'exists' if binlog.is_file() else 'missing'} "
            f"({holder_desc}){note_str}"
        ),
        latency_ms=(time.perf_counter() - t0) * 1000.0,
        details={
            "bot_api_ok": bot_ok,
            "bot_latency_ms": round(bot_ms, 1),
            "tdlib_binlog_exists": binlog.is_file(),
            "tdlib_lock_holder_pids": holders,
            "tdlib_lock_kind": holder_kind,
        },
        fix_hint=(
            "Complete the pending Telegram QR login scan (or stop orphan Python scripts holding `td.binlog`) so `rpc_daemon.py` can start."
            if st != STATUS_PASS else ""
        ),
    )


def _probe_growth_and_stores_configs(home: Path, mcp_servers: Dict[str, Any], offline: bool) -> List[CheckResult]:
    results: List[CheckResult] = []

    # 1. Growth Analytics (.env keys + Cloudflare token/key verify)
    t0 = time.perf_counter()
    ga_env = parse_dotenv_file(home / ".gemini" / "antigravity" / "scratch" / "growth-analytics-mcp" / ".env")
    cf_tok = ga_env.get("CLOUDFLARE_API_TOKEN", "").strip()
    cf_email = ga_env.get("CLOUDFLARE_EMAIL", "").strip()
    cf_key = ga_env.get("CLOUDFLARE_API_KEY", "").strip()
    vercel_tok = ga_env.get("VERCEL_TOKEN", "").strip() or ga_env.get("VERCEL_API_TOKEN", "").strip()
    amp_ok = bool(ga_env.get("AMPLITUDE_SYSTEMBLOCKS_API_KEY") and ga_env.get("AMPLITUDE_SYSTEMBLOCKS_SECRET_KEY"))

    cf_status = "configured" if (cf_tok or (cf_email and cf_key)) else "missing"
    if not offline:
        if cf_tok:
            c_code, c_data, _, _ = http_json_probe(
                "https://api.cloudflare.com/client/v4/user/tokens/verify",
                headers={"Authorization": f"Bearer {cf_tok}"},
                timeout=2.0,
            )
            cf_status = "live" if (c_code == 200 and c_data.get("success")) else f"HTTP_{c_code}"
        elif cf_email and cf_key:
            c_code, c_data, _, _ = http_json_probe(
                "https://api.cloudflare.com/client/v4/user",
                headers={"X-Auth-Email": cf_email, "X-Auth-Key": cf_key},
                timeout=2.0,
            )
            cf_status = "live" if (c_code == 200 and c_data.get("success")) else f"HTTP_{c_code}"

    ga_st = STATUS_PASS if (cf_status in ("live", "configured") and amp_ok) else STATUS_WARN
    results.append(
        CheckResult(
            category="auth_sources",
            name="growth_analytics_keys",
            status=ga_st,
            summary=f"Cloudflare={cf_status}, Amplitude={'configured' if amp_ok else 'missing'}, Vercel={'configured' if vercel_tok else 'env/cli'}",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )
    )

    # 1b. Sentry & Engineering Live Ops (`eng-live-mcp`)
    t_eng = time.perf_counter()
    eng_env = parse_dotenv_file(home / "Projects" / "eng-live-mcp" / ".env")
    sentry_tok = eng_env.get("SENTRY_AUTH_TOKEN", "").strip() or eng_env.get("SENTRY_ACCESS_TOKEN", "").strip()
    lf_pub = eng_env.get("LANGFUSE_PUBLIC_KEY", "").strip()
    lk_key = eng_env.get("LIVEKIT_API_KEY", "").strip()
    if eng_env:
        sentry_st = "configured" if sentry_tok else "cli/oauth"
        if sentry_tok and not offline:
            sc, _, _, _ = http_json_probe(
                "https://sentry.io/api/0/organizations/",
                headers={"Authorization": f"Bearer {sentry_tok}"},
                timeout=2.0,
            )
            sentry_st = "live" if sc == 200 else f"HTTP_{sc}"
        results.append(
            CheckResult(
                category="auth_sources",
                name="sentry_langfuse_livekit",
                status=STATUS_PASS if (sentry_st in ("live", "configured", "cli/oauth") and lf_pub and lk_key) else STATUS_WARN,
                summary=f"Sentry={sentry_st}, Langfuse={'configured' if lf_pub else 'missing'}, LiveKit={'configured' if lk_key else 'missing'}",
                latency_ms=(time.perf_counter() - t_eng) * 1000.0,
            )
        )

    # 1c. Customs Declarant API probe
    decl_spec = mcp_servers.get("customs_declarant") if isinstance(mcp_servers, dict) else None
    decl_env = (decl_spec or {}).get("env") or {}
    decl_url = str(decl_env.get("DECLARANT_API_URL") or "").strip().rstrip("/")
    decl_key = str(decl_env.get("DECLARANT_API_KEY") or "").strip()
    if decl_url and decl_key and not offline:
        t_dc = time.perf_counter()
        dc_code, _, _, dc_ms = http_json_probe(
            f"{decl_url}/api/v1/declarant/conversations?limit=1",
            headers={"Authorization": f"Bearer {decl_key}", "X-API-Key": decl_key},
            timeout=2.2,
        )
        # Accept 200 or 404 route prefix variation when server is reachable & TLS valid
        dc_ok = dc_code in (200, 404)
        results.append(
            CheckResult(
                category="auth_sources",
                name="customs_declarant_api",
                status=STATUS_PASS if dc_ok else STATUS_WARN,
                summary=f"Endpoint reachable (HTTP {dc_code}, {dc_ms:.0f}ms)",
                latency_ms=dc_ms,
            )
        )

    # 2. Stores Monetization readiness
    t1 = time.perf_counter()
    sm_env = parse_dotenv_file(home / ".config" / "stores-monetization" / ".env")
    if not sm_env:
        sm_env = parse_dotenv_file(home / "Projects" / "stores-monetization-mcp" / ".env")
    has_rc = bool(sm_env.get("REVENUECAT_V2_SECRET_KEY") or sm_env.get("REVENUECAT_API_KEY"))
    has_gplay = bool(sm_env.get("GOOGLE_PLAY_SERVICE_ACCOUNT_JSON") or (home / ".config" / "stores-monetization").is_dir())
    has_asc = bool(sm_env.get("ASC_ISSUER_ID") and sm_env.get("ASC_KEY_ID"))
    has_paddle = bool(sm_env.get("PADDLE_API_KEY"))

    missing_stores: List[str] = []
    if not has_asc:
        missing_stores.append("App Store Connect")
    if not has_paddle:
        missing_stores.append("Paddle")

    results.append(
        CheckResult(
            category="auth_sources",
            name="stores_monetization_keys",
            status=STATUS_INFO if missing_stores else STATUS_PASS,
            summary=(
                f"Google Play & RevenueCat ready; pending optional setup: {', '.join(missing_stores)}"
                if missing_stores else "Google Play, RevenueCat, ASC, and Paddle configured"
            ),
            latency_ms=(time.perf_counter() - t1) * 1000.0,
            details={
                "google_play_ready": has_gplay,
                "revenuecat_ready": has_rc,
                "app_store_connect_configured": has_asc,
                "paddle_configured": has_paddle,
            },
        )
    )

    # 3. Todoist live token check (if configured in mcp_config.json)
    todo_spec = mcp_servers.get("todoist") if isinstance(mcp_servers, dict) else None
    todo_key = str(((todo_spec or {}).get("env") or {}).get("TODOIST_API_KEY") or "").strip()
    if todo_key and not offline:
        t2 = time.perf_counter()
        td_code, _, td_raw, td_ms = http_json_probe(
            "https://api.todoist.com/api/v1/projects?limit=1",
            headers={"Authorization": f"Bearer {todo_key}"},
            timeout=2.2,
        )
        results.append(
            CheckResult(
                category="auth_sources",
                name="todoist_api_token",
                status=STATUS_PASS if td_code == 200 else STATUS_FAIL,
                summary=f"Todoist API {'live (HTTP 200)' if td_code == 200 else f'FAILED (HTTP {td_code}: {td_raw[:60]})'} ({td_ms:.0f}ms)",
                latency_ms=(time.perf_counter() - t2) * 1000.0,
            )
        )

    return results


def check_social_circuit_breakers_local(home: Path) -> CheckResult:
    """
    100% local, zero-network inspection of fail-closed anti-ban circuit breakers.
    Never opens browsers or sends network traffic to any social platform.
    """
    t0 = time.perf_counter()
    guard_files = {
        "twitter": home / "Projects" / "social-media" / "twitter-x" / "target_creators_and_limits.json",
        "linkedin": home / "Projects" / "social-media" / "linkedin" / "target_creators_and_limits.json",
        "threads": home / "Projects" / "social-media" / "threads" / "target_creators_and_limits.json",
        "facebook_groups": home / "Projects" / "social-media" / "archive" / "facebook" / "fb_automation_guard.json",
        "fb_marketplace": home / "Projects" / "hcmc-gear-sale" / "config" / "fb_marketplace_guard.json",
    }
    frozen: List[str] = []
    clear: List[str] = []
    for channel, path in guard_files.items():
        if not path.is_file():
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if bool(data.get("automationBlocked")):
                frozen.append(channel)
            else:
                clear.append(channel)
        except Exception:
            continue

    st = STATUS_INFO if frozen else STATUS_PASS
    summary = (
        f"Active fail-closed freezes: {', '.join(frozen)} (clear: {', '.join(clear)})"
        if frozen else f"All {len(clear)} local social circuit breakers clear"
    )
    return CheckResult(
        category="anti_ban_guards",
        name="social_circuit_breakers",
        status=st,
        summary=summary,
        latency_ms=(time.perf_counter() - t0) * 1000.0,
        details={"automation_blocked_channels": frozen, "clear_channels": clear},
    )


def check_launch_agents(home: Path) -> CheckResult:
    """Check user `launchctl list` exit codes and oversized StandardErrorPath logs."""
    t0 = time.perf_counter()
    la_dir = home / "Library" / "LaunchAgents"
    if not la_dir.is_dir():
        return CheckResult(
            category="launch_agents",
            name="user_launch_agents",
            status=STATUS_INFO,
            summary="No ~/Library/LaunchAgents directory found",
            latency_ms=(time.perf_counter() - t0) * 1000.0,
        )

    plist_labels: Dict[str, Path] = {}
    for p in sorted(la_dir.glob("*.plist")):
        label = p.stem
        if label.startswith(("com.apple.", "com.google.keystone", "com.google.GoogleUpdater")):
            continue
        plist_labels[label] = p

    failing_agents: List[str] = []
    running_count = 0
    try:
        out = subprocess.check_output(["launchctl", "list"], stderr=subprocess.DEVNULL, text=True, timeout=2.0)
        for ln in out.splitlines()[1:]:
            parts = ln.split("\t")
            if len(parts) != 3:
                continue
            pid_s, exit_s, label = parts[0].strip(), parts[1].strip(), parts[2].strip()
            if label not in plist_labels:
                continue
            if pid_s != "-":
                running_count += 1
            else:
                try:
                    code = int(exit_s)
                except ValueError:
                    code = 0
                if code != 0:
                    failing_agents.append(f"{label} (exit {code})")
    except Exception:
        pass

    st = STATUS_WARN if failing_agents else STATUS_PASS
    summary = (
        f"{len(failing_agents)} LaunchAgent(s) exited non-zero: {', '.join(failing_agents)} "
        f"({running_count}/{len(plist_labels)} persistent agents running)"
        if failing_agents
        else f"{len(plist_labels)} user LaunchAgents healthy ({running_count} persistent daemons running)"
    )
    return CheckResult(
        category="launch_agents",
        name="user_launch_agents",
        status=st,
        summary=summary,
        latency_ms=(time.perf_counter() - t0) * 1000.0,
        details={
            "configured_plists": len(plist_labels),
            "running_daemons": running_count,
            "non_zero_exit_agents": failing_agents,
        },
        fix_hint="Inspect `StandardErrorPath` of failing LaunchAgents or unload duplicate/retired plists." if failing_agents else "",
    )


# ---------------------------------------------------------------------------
# Safe Auto-Remediation (`--fix-safe`)
# ---------------------------------------------------------------------------


def run_safe_fixes(home: Path) -> List[str]:
    """
    Apply strictly non-destructive local hygiene fixes:
      1. Unload & disable duplicate `com.ollama.serve.plist` ONLY if `com.ollama.ollama`
         already serves `127.0.0.1:11434`.
      2. Pin bare `node` commands in `~/.gemini/config/hooks.json` to an existing absolute
         `node` binary so GUI LaunchAgent environments never hit `ENOENT`.
    """
    applied: List[str] = []

    # 1. Duplicate com.ollama.serve crash-loop fix
    ollama_plist = home / "Library" / "LaunchAgents" / "com.ollama.serve.plist"
    if ollama_plist.is_file():
        code, _, _, _ = http_json_probe("http://127.0.0.1:11434/api/tags", timeout=1.2)
        try:
            lc_out = subprocess.check_output(["launchctl", "list"], stderr=subprocess.DEVNULL, text=True, timeout=1.5)
        except Exception:
            lc_out = ""
        if code == 200 and "com.ollama.ollama" in lc_out:
            uid = os.getuid()
            subprocess.run(
                ["launchctl", "bootout", f"gui/{uid}", str(ollama_plist)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            disabled_dir = ollama_plist.parent / "disabled"
            disabled_dir.mkdir(parents=True, exist_ok=True)
            dst = disabled_dir / ollama_plist.name
            shutil.move(str(ollama_plist), str(dst))
            err_log = home / ".ollama" / "logs" / "serve.err.log"
            if err_log.is_file():
                try:
                    err_log.unlink()
                except OSError:
                    pass
            applied.append("Disabled duplicate crash-looping `com.ollama.serve.plist` (`Ollama.app` already serves :11434)")

    # 2. Pin bare `node ` in ~/.gemini/config/hooks.json
    hooks_file = home / ".gemini" / "config" / "hooks.json"
    abs_node = shutil.which("node") or str(home / ".local" / "bin" / "node")
    if hooks_file.is_file() and Path(abs_node).is_file():
        raw = hooks_file.read_text(encoding="utf-8")
        updated = re.sub(r'("command"\s*:\s*)"node\s+/', rf'\1"{abs_node} /', raw)
        if updated != raw:
            bak = hooks_file.with_suffix(".json.bak")
            shutil.copy2(hooks_file, bak)
            hooks_file.write_text(updated, encoding="utf-8")
            applied.append(f"Pinned bare `node` commands in `~/.gemini/config/hooks.json` to `{redact_sensitive(abs_node, home)}`")

    return applied


# ---------------------------------------------------------------------------
# Orchestrator & CLI Output
# ---------------------------------------------------------------------------


def run_all_checks(home: Optional[Path] = None, offline: bool = False) -> Dict[str, Any]:
    root_home = home or Path.home()
    started = time.perf_counter()
    procs = capture_process_table()

    primary_mcp_path = root_home / ".gemini" / "config" / "mcp_config.json"
    mcp_servers: Dict[str, Any] = {}
    if primary_mcp_path.is_file():
        try:
            mcp_servers = json.loads(primary_mcp_path.read_text(encoding="utf-8")).get("mcpServers", {})
        except Exception:
            mcp_servers = {}

    tasks: List[Callable[[], List[CheckResult]]] = [
        lambda: check_antigravity_core(root_home, procs),
        lambda: check_rules_and_hooks(root_home),
        lambda: [check_daemon_hud(procs)],
        lambda: [check_daemon_lifelog(root_home)],
        lambda: [check_daemon_day_copilot(root_home, procs)],
        lambda: check_agent_chrome_and_recorder(root_home, procs),
        lambda: [check_daemon_ollama()],
        lambda: [check_cognee_rag(root_home, procs)],
        lambda: check_mcp_servers(root_home, offline=offline),
        lambda: [
            _probe_google_oauth_file(
                root_home / ".google_workspace_mcp" / "credentials" / f.name,
                f"google_oauth:{'gsc' if 'gsc' in f.name else 'workspace_primary'}",
                offline=offline,
            )
            for f in sorted((root_home / ".google_workspace_mcp" / "credentials").glob("*.json"))
            if f.name != "oauth_states.json"
        ]
        if (root_home / ".google_workspace_mcp" / "credentials").is_dir()
        else [],
        lambda: [_probe_telegram_health(root_home, offline=offline)],
        lambda: _probe_growth_and_stores_configs(root_home, mcp_servers, offline=offline),
        lambda: [check_social_circuit_breakers_local(root_home)],
        lambda: [check_launch_agents(root_home)],
    ]

    all_results: List[CheckResult] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=14) as executor:
        futures = [executor.submit(fn) for fn in tasks]
        for fut in futures:
            try:
                all_results.extend(fut.result(timeout=4.5))
            except Exception as exc:
                all_results.append(
                    CheckResult(
                        category="internal",
                        name="check_worker_exception",
                        status=STATUS_WARN,
                        summary=f"Check timed out or raised exception: {exc}",
                    )
                )

    cat_order = {
        "core": 0,
        "rules": 1,
        "daemons": 2,
        "knowledge_rag": 3,
        "mcp": 4,
        "auth_sources": 5,
        "anti_ban_guards": 6,
        "launch_agents": 7,
        "internal": 8,
    }
    all_results.sort(key=lambda r: (cat_order.get(r.category, 99), -STATUS_RANK.get(r.status, 0), r.name))

    counts = {
        STATUS_PASS: sum(1 for r in all_results if r.status == STATUS_PASS),
        STATUS_WARN: sum(1 for r in all_results if r.status == STATUS_WARN),
        STATUS_FAIL: sum(1 for r in all_results if r.status == STATUS_FAIL),
        STATUS_INFO: sum(1 for r in all_results if r.status == STATUS_INFO),
    }
    overall = (
        STATUS_FAIL if counts[STATUS_FAIL] > 0 else (STATUS_WARN if counts[STATUS_WARN] > 0 else STATUS_PASS)
    )
    elapsed_ms = (time.perf_counter() - started) * 1000.0

    return {
        "ok": counts[STATUS_FAIL] == 0,
        "overall_status": overall,
        "generated_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "elapsed_ms": round(elapsed_ms, 1),
        "offline_mode": offline,
        "counts": counts,
        "checks": [sanitize_obj(asdict(r), home=root_home) for r in all_results],
    }


def format_human_report(report: Dict[str, Any], use_color: bool = True) -> str:
    c_reset = "\033[0m" if use_color else ""
    c_bold = "\033[1m" if use_color else ""
    palette = {
        STATUS_PASS: "\033[32m" if use_color else "",
        STATUS_WARN: "\033[33m" if use_color else "",
        STATUS_FAIL: "\033[31m" if use_color else "",
        STATUS_INFO: "\033[36m" if use_color else "",
    }

    counts = report["counts"]
    overall = report["overall_status"]
    ov_color = palette.get(overall, "")
    lines: List[str] = [
        f"{c_bold}Antigravity Harness Doctor{c_reset}  "
        f"[{ov_color}{c_bold}{overall}{c_reset}]  "
        f"PASS={counts[STATUS_PASS]} WARN={counts[STATUS_WARN]} FAIL={counts[STATUS_FAIL]} INFO={counts[STATUS_INFO]}  "
        f"({report['elapsed_ms']:.0f} ms)"
    ]
    lines.append("-" * 96)

    current_cat = ""
    action_hints: List[Tuple[str, str, str]] = []
    for chk in report["checks"]:
        cat = chk["category"]
        if cat != current_cat:
            current_cat = cat
            lines.append(f"{c_bold}[{cat.upper()}]{c_reset}")
        st = chk["status"]
        col = palette.get(st, "")
        lines.append(f"  {col}{st:<4}{c_reset}  {chk['name']:<28} {chk['summary']}")
        if chk.get("fix_hint") and st in (STATUS_FAIL, STATUS_WARN):
            action_hints.append((st, chk["name"], chk["fix_hint"]))

    if action_hints:
        lines.append("-" * 96)
        lines.append(f"{c_bold}Recommended Remediation Steps:{c_reset}")
        for st, name, hint in action_hints:
            col = palette.get(st, "")
            lines.append(f"  {col}{st:<4}{c_reset}  {name}: {hint}")

    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Fast (<5s) 360-degree health & token diagnostics for the local Antigravity agent harness."
    )
    parser.add_argument("--json", action="store_true", help="Emit redacted machine-readable JSON output")
    parser.add_argument("--offline", action="store_true", help="Skip external internet OAuth/MCP probes")
    parser.add_argument("--fix-safe", action="store_true", help="Apply non-destructive local hygiene fixes before auditing")
    parser.add_argument("--no-color", action="store_true", help="Disable ANSI terminal colors")
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit with code 1 on WARN as well as FAIL (default exits 1 only on FAIL)",
    )
    args = parser.parse_args(argv)

    home = Path.home()
    applied_fixes: List[str] = []
    if args.fix_safe:
        applied_fixes = run_safe_fixes(home)

    report = run_all_checks(home=home, offline=args.offline)
    if applied_fixes:
        report["applied_fixes"] = applied_fixes

    if args.json:
        sys.stdout.write(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    else:
        use_color = sys.stdout.isatty() and not args.no_color and os.environ.get("NO_COLOR") is None
        if applied_fixes:
            for fx in applied_fixes:
                sys.stdout.write(f"[FIXED] {fx}\n")
        sys.stdout.write(format_human_report(report, use_color=use_color) + "\n")

    if report["counts"][STATUS_FAIL] > 0:
        return 1
    if args.strict and report["counts"][STATUS_WARN] > 0:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
