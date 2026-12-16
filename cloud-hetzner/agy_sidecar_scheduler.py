#!/usr/bin/env python3
"""
Headless 24/7 Antigravity Scheduled Sidecar Cron Dispatcher (`agy_sidecar_scheduler.py`).

Executes migrated `~/.gemini/config/sidecars/*/sidecar.json` cron schedules on Linux by
creating isolated per-sidecar conversations via `agy_linux_bridge.py` (`http://127.0.0.1:17389/api/chat/new`),
while strictly enforcing ALL 10 Hard Anti-Ban Engineering Laws (`platform-ban-guard`):

1. Single-Leader Lease Fence + Cutover Fence (`ENABLE_SOCIAL_SIDECARS=0` default, Laws #5 & #9):
   - Verifies atomic `cron_leader_fence.json` (`active_runner == scheduler_role` + valid `lease_token`,
     fail-closed on missing/corrupt fence on Cloud) AND `ENABLE_SOCIAL_SIDECARS=1` before firing social jobs.
2. Verified Non-Datacenter Residential ISP Proxy + ASN Gate (Law #9):
   - Queries `http://127.0.0.1:19223/__proxy_health__` (`chrome_proxy_forwarder.py`) and blocks
     every social/messaging/marketplace sidecar unless `proxyConfigured`, `upstreamHealthy`,
     `exitIpVerifiedNonDatacenter`, and non-datacenter ASN/Org verification ALL pass.
3. All 7 Circuit-Breaker Guard Files + Missing/Corrupt-JSON Fail-Close + Meta Blast-Radius (Laws #4, #9, #10):
   - Fails closed if `social-media` or `hcmc-gear-sale` directories are missing or if any required
     platform guard JSON (`twitter`, `linkedin`, `threads`, `facebook`, `fb_marketplace`, `gear_global`)
     is missing or unreadable/corrupt.
   - Shared Meta Accounts Center blast-radius: `threads` <-> `instagram` block each other;
     any Facebook or FB Marketplace guard blocks all `facebook` and `fb_marketplace` runs.
   - LinkedIn `allowedOperationsWhileBlocked` is default-deny unless an explicit `operation`
     is declared and present in `allowedOperationsWhileBlocked`.
   - NEVER modifies or clears `automationBlocked: true`.
4. Cross-Process Disk-Backed Single-Flight Social Lock, Non-Round Jitter & Zero Retries (Laws #5 & #6, Global Rule 1):
   - Shared `fcntl.flock` lockfile (`social_single_flight.lock`) + persisted `social_cooldown_state.json`
     enforcing organic non-round `19m 13s .. 28m 47s` (`1153s .. 1727s`) inter-social-wave cooldown across
     both `agy_sidecar_scheduler.py` and `unified_cron_cutover.py run-guarded`, with `0` retries.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import datetime as dt
import fcntl
import json
import os
import random
import re
import signal
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, Optional, Sequence, Set, Tuple
from zoneinfo import ZoneInfo

from chrome_proxy_forwarder import (
    is_datacenter_asn_or_org,
    is_valid_global_ip,
    normalize_asn,
)


SOCIAL_SURFACE_KEYWORDS: Dict[str, Tuple[str, ...]] = {
    "instagram": ("instagram", "reels_studio", "ig_"),
    "threads": ("threads",),
    "twitter": ("twitter", "twitter-x", "x.com"),
    "linkedin": ("linkedin",),
    "facebook": ("facebook", "fb_groups"),
    "fb_marketplace": ("fb_marketplace", "marketplace", "hcmc-gear-sale"),
    "chotot": ("chotot", "hcmc-gear-sale"),
    "vk": ("vk", "vk_", "vk.com", "vk.ru", "vkontakte"),
    "youtube": ("youtube", "studio.youtube.com"),
    "reddit": ("reddit", "hn_reddit"),
    "tiktok": ("tiktok",),
    "zalo": ("zalo",),
    "whatsapp": ("whatsapp",),
    "job_boards": ("glassdoor", "indeed", "wellfound", "otta", "greenhouse", "lever.co", "workday", "ashbyhq"),
}

# Strict explicit allowlist of verified zero-browser OAuth/API sidecars (`Law #8 & #9`).
# Any sidecar NOT in this allowlist (or containing any social keyword) defaults to `is_social = True` (fail-closed).
VERIFIED_NON_SOCIAL_SIDECAR_ALLOWLIST: frozenset[str] = frozenset(
    {
        "daily-gmail-triage",
        "vocaai-daily-diagnostics",
        "daily-health-sync",
    }
)

GENERIC_SOCIAL_MARKERS: Tuple[str, ...] = (
    "social-media",
    "social_evening",
    "creator-growth",
    "comment-responder",
    "feed-radar",
)

REQUIRED_GUARD_KEYS: frozenset[str] = frozenset(
    {
        "twitter",
        "linkedin",
        "threads",
        "facebook",
        "fb_marketplace",
        "gear_global",
    }
)


class ConfigCorruptError(RuntimeError):
    """Raised when `config.json` exists on disk but is corrupt or malformed (fail-closed)."""


@dataclass
class SidecarDefinition:
    sidecar_id: str
    cron_expr: str
    timezone_name: str
    prompt: str
    project_id: str
    platforms: Set[str] = field(default_factory=set)
    is_social: bool = False
    explicit_operation: str = ""


def parse_cron_field(field_str: str, min_val: int, max_val: int) -> Set[int]:
    values: Set[int] = set()
    for part in field_str.strip().split(","):
        part = part.strip()
        if not part:
            continue
        step = 1
        if "/" in part:
            base, step_s = part.split("/", 1)
            step = max(1, int(step_s))
        else:
            base = part
        if base == "*":
            start, end = min_val, max_val
        elif "-" in base:
            s_a, s_b = base.split("-", 1)
            start, end = int(s_a), int(s_b)
        else:
            start = end = int(base)
        for v in range(start, end + 1, step):
            if min_val <= v <= max_val:
                values.add(v)
            elif max_val == 6 and v == 7:
                values.add(0)  # Cron Sunday = 0 or 7
    return values


def cron_matches_datetime(cron_5_field: str, local_dt: dt.datetime) -> bool:
    """Evaluate standard 5-field cron (`min hour dom month dow`) against `local_dt`."""
    parts = cron_5_field.strip().split()
    if len(parts) != 5:
        return False
    mins = parse_cron_field(parts[0], 0, 59)
    hrs = parse_cron_field(parts[1], 0, 23)
    doms = parse_cron_field(parts[2], 1, 31)
    mons = parse_cron_field(parts[3], 1, 12)
    dows = parse_cron_field(parts[4], 0, 6)
    # Python weekday(): Mon=0..Sun=6 -> Cron dow: Sun=0, Mon=1..Sat=6
    cron_dow = (local_dt.weekday() + 1) % 7
    return (
        local_dt.minute in mins
        and local_dt.hour in hrs
        and local_dt.day in doms
        and local_dt.month in mons
        and cron_dow in dows
    )


def classify_sidecar_platforms(sidecar_id: str, raw_obj: Dict[str, Any]) -> Tuple[bool, Set[str]]:
    """
    Inspect slug + `agent_permissions` + prompt `args` to detect authenticated social/marketplace surfaces.
    Enforces default-deny: any sidecar outside `VERIFIED_NON_SOCIAL_SIDECAR_ALLOWLIST` is treated as `is_social = True`.
    """
    blob_parts = [sidecar_id.lower(), json.dumps(raw_obj.get("agent_permissions") or {}).lower()]
    for a in raw_obj.get("args") or []:
        blob_parts.append(str(a).lower())
    haystack = " ".join(blob_parts)

    matched: Set[str] = set()
    for platform, keywords in SOCIAL_SURFACE_KEYWORDS.items():
        for kw in keywords:
            if kw.endswith("_"):
                pattern = rf"(?<![a-z0-9]){re.escape(kw)}"
            else:
                pattern = rf"(?<![a-z0-9]){re.escape(kw)}(?![a-z0-9])"
            if re.search(pattern, haystack):
                matched.add(platform)
                break

    is_allowlisted_non_social = sidecar_id in VERIFIED_NON_SOCIAL_SIDECAR_ALLOWLIST
    is_social = (
        bool(matched)
        or any(m in haystack for m in GENERIC_SOCIAL_MARKERS)
        or (not is_allowlisted_non_social)
    )
    return is_social, matched


def load_sidecar_definitions_checked(gemini_config_dir: Path) -> Tuple[List[SidecarDefinition], str]:
    """
    Fail-closed loader for `sidecars/*/sidecar.json` reconciled with `config.json`.
    Returns `(definitions, error_reason)`. If `config.json` exists and is corrupt/non-dict,
    returns `([], "Corrupt config.json ...")` so zero disabled social sidecars can ever fire.
    """
    sidecar_project_ids: Dict[str, str] = {}
    disabled_in_config: Set[str] = set()
    cfg_path = gemini_config_dir / "config.json"
    if cfg_path.exists():
        try:
            cfg_obj = json.loads(cfg_path.read_text(encoding="utf-8"))
            if not isinstance(cfg_obj, dict):
                return ([], f"Malformed non-object config.json at {cfg_path}")
            raw_sidecars = cfg_obj.get("sidecars")
            if raw_sidecars is not None and not isinstance(raw_sidecars, dict):
                return ([], f"Malformed non-object config.json sidecars map at {cfg_path}")
            for sc_id, sc_meta in (raw_sidecars or {}).items():
                if not isinstance(sc_meta, dict):
                    continue
                if sc_meta.get("projectId"):
                    sidecar_project_ids[str(sc_id)] = str(sc_meta["projectId"])
                if sc_meta.get("enabled") is False:
                    disabled_in_config.add(str(sc_id))
        except Exception as exc:
            return ([], f"Corrupt/unreadable config.json ({cfg_path}): {exc}")

    out: List[SidecarDefinition] = []
    sidecars_dir = gemini_config_dir / "sidecars"
    if not sidecars_dir.is_dir():
        return (out, "")

    for child in sorted(sidecars_dir.iterdir()):
        sj = child / "sidecar.json"
        if not child.is_dir() or not sj.is_file():
            continue
        if child.name in disabled_in_config:
            continue
        try:
            obj = json.loads(sj.read_text(encoding="utf-8"))
            if not isinstance(obj, dict):
                continue
        except Exception:
            continue
        if obj.get("enabled") is False or obj.get("builtin") != "schedule":
            continue
        args = obj.get("args") or []
        if len(args) < 2:
            continue
        sched_raw = str(args[0]).strip()
        tz_name = "UTC"
        cron_tokens: List[str] = []
        for tok in sched_raw.split():
            if tok.startswith("CRON_TZ=") or tok.startswith("TZ="):
                tz_name = tok.split("=", 1)[1].strip() or "UTC"
            else:
                cron_tokens.append(tok)
        cron_expr = " ".join(cron_tokens)
        if len(cron_tokens) != 5:
            continue

        prompt = str(args[-1]).strip()
        if not prompt:
            continue
        is_social, platforms = classify_sidecar_platforms(child.name, obj)
        explicit_op = str(obj.get("operation") or "").strip()
        out.append(
            SidecarDefinition(
                sidecar_id=child.name,
                cron_expr=cron_expr,
                timezone_name=tz_name,
                prompt=prompt,
                project_id=sidecar_project_ids.get(child.name, child.name),
                platforms=platforms,
                is_social=is_social,
                explicit_operation=explicit_op,
            )
        )
    return (out, "")


def load_sidecar_definitions(gemini_config_dir: Path) -> List[SidecarDefinition]:
    defs, err = load_sidecar_definitions_checked(gemini_config_dir)
    if err:
        return []
    return defs


def verify_leader_fence(
    fence_path: Optional[Path],
    expected_runner: str,
    require_fence_file: bool = False,
    expected_lease_token: str = "",
    is_social_job: bool = False,
) -> Tuple[bool, str]:
    """
    Fail-closed leader-mode check (`active_runner: "mac" | "cloud"` + non-empty `lease_token`
    + `residential_social_cutover` binding for social jobs).
    """
    if fence_path is None:
        if require_fence_file:
            return (False, "Leader fence path not configured (fail-closed)")
        return (True, "no-fence-configured")

    if not fence_path.exists():
        if require_fence_file:
            return (False, f"Leader fence file missing ({fence_path}) — fail-closed")
        return (True, "fence-absent-default")

    try:
        raw = json.loads(fence_path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return (False, f"Malformed non-object leader fence ({fence_path.name})")
    except Exception as exc:
        return (False, f"Corrupt/unreadable leader fence ({fence_path.name}): {exc}")

    active_runner = str(raw.get("active_runner") or "").strip().lower()
    lease_token = str(raw.get("lease_token") or "").strip()
    epoch = raw.get("epoch", 0)
    if not lease_token:
        return (False, f"Leader fence missing lease_token in {fence_path.name} (fail-closed)")

    norm_expected = expected_runner.strip().lower()
    if active_runner != norm_expected:
        # Phase-1 split-plane support: when `active_runner == "cloud"` and `residential_social_cutover == False`,
        # Mac remains the designated runner for `is_social_job == True` while Cloud runs `cloud_cron_safe`!
        if (
            norm_expected == "mac"
            and is_social_job
            and active_runner == "cloud"
            and raw.get("residential_social_cutover") is False
        ):
            return (True, f"mac-residential-plane-active epoch={epoch}")
        return (
            False,
            f"Active runner is '{active_runner or 'none'}' (expected '{expected_runner}', epoch={epoch})",
        )

    if norm_expected == "cloud" and is_social_job:
        # If `residential_social_cutover` is explicitly `False` (Phase-1 cutover where Mac still runs social jobs),
        # Cloud MUST NOT execute social jobs even if `ENABLE_SOCIAL_SIDECARS=1`!
        if "residential_social_cutover" in raw and raw.get("residential_social_cutover") is not True:
            return (
                False,
                f"Residential social plane still owned by Mac (residential_social_cutover=false, epoch={epoch})",
            )

    if expected_lease_token and lease_token != expected_lease_token:
        return (False, "Lease token mismatch against expected active lease")
    return (True, f"leader={active_runner} epoch={epoch}")


class SocialWaveMutex:
    """
    Cross-process disk-backed single-flight social execution lock + persisted non-round cooldown state.
    Shared by both `agy_sidecar_scheduler.py` and `unified_cron_cutover.py run-guarded` so two OS processes
    NEVER stack concurrent or back-to-back social waves (Law #5).
    """

    def __init__(
        self,
        state_dir: Path,
        cooldown_range_sec: Tuple[int, int] = (1153, 1727),  # 19m 13s .. 28m 47s organic non-round jitter
        jitter_fn: Optional[Callable[[int, int], int]] = None,
    ) -> None:
        self.state_dir = state_dir
        self.cooldown_range_sec = cooldown_range_sec
        self._jitter_fn = jitter_fn or random.randint
        self.lock_path = self.state_dir / "social_single_flight.lock"
        self.cooldown_path = self.state_dir / "social_cooldown_state.json"

    def _read_next_allowed_ts_fail_closed(self, now_ts: float) -> Tuple[bool, float, str]:
        """Return `(state_ok, next_allowed_ts, error_reason)`. Corrupt JSON fails closed."""
        if not self.cooldown_path.exists():
            return (True, 0.0, "")
        try:
            raw = json.loads(self.cooldown_path.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                return (False, now_ts + self.cooldown_range_sec[1], "Malformed social_cooldown_state.json")
            next_ts = float(raw.get("next_social_allowed_ts") or 0.0)
            return (True, next_ts, "")
        except Exception as exc:
            return (
                False,
                now_ts + self.cooldown_range_sec[1],
                f"Corrupt social_cooldown_state.json ({exc})",
            )

    def _write_cooldown_atomic(self, next_allowed_ts: float, job_id: str) -> int:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "next_social_allowed_ts": round(next_allowed_ts, 3),
            "last_job_id": job_id,
            "updated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        tmp_path = self.state_dir / f".social_cooldown_state.{os.getpid()}.tmp"
        data = (json.dumps(payload, indent=2) + "\n").encode("utf-8")
        fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, data)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(str(tmp_path), str(self.cooldown_path))
        return int(max(0.0, next_allowed_ts - time.time()))

    @contextlib.contextmanager
    def try_acquire_wave(
        self,
        job_id: str,
        now_ts: Optional[float] = None,
        reserve_cooldown: bool = True,
    ) -> Iterator[Tuple[bool, str, int]]:
        """
        Attempt non-blocking cross-process `fcntl.flock` + cooldown verification (`0` retries).
        Yields `(acquired, reason, reserved_cooldown_sec)`.
        """
        now = float(now_ts if now_ts is not None else time.time())
        self.state_dir.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(self.lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        locked = False
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
            except BlockingIOError:
                yield (False, "social single-flight lock busy in another process", 0)
                return

            state_ok, next_allowed_ts, err_reason = self._read_next_allowed_ts_fail_closed(now)
            if not state_ok:
                yield (False, f"cooldown ledger fail-closed: {err_reason}", 0)
                return

            if now < next_allowed_ts:
                rem = max(1, int(next_allowed_ts - now))
                yield (False, f"cooldown remaining {rem}s", 0)
                return

            cooldown_sec = 0
            reserved_until = 0.0
            acquired_ok = False
            if reserve_cooldown:
                cooldown_sec = int(self._jitter_fn(*self.cooldown_range_sec))
                # Never emit an exact round multiple of 60s (`:00`) or 30s (`:30`)
                if cooldown_sec % 30 == 0:
                    cooldown_sec += 7
                reserved_until = now + cooldown_sec
                self._write_cooldown_atomic(reserved_until, job_id=job_id)

            acquired_ok = True
            try:
                yield (True, "acquired", cooldown_sec)
            finally:
                # Refresh post-completion cooldown so long-running waves still enforce full `19m 13s .. 28m 47s` gap after exit
                if acquired_ok and reserve_cooldown and cooldown_sec > 0:
                    end_now = float(now_ts if now_ts is not None else time.time())
                    self._write_cooldown_atomic(max(reserved_until, end_now + cooldown_sec), job_id=job_id)
        finally:
            if locked:
                try:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except Exception:
                    pass
            os.close(fd)


class CircuitBreakerAuditor:
    """
    Fail-closed reader for all 7 platform circuit-breaker files across `social-media` & `hcmc-gear-sale`.
    - Fails closed if `social-media` or `hcmc-gear-sale` directory is missing/unmounted.
    - Fails closed if any required baseline guard file (`twitter`, `linkedin`, `threads`, `facebook`,
      `fb_marketplace`, `gear_global`) is missing on disk or contains corrupt JSON.
    - NEVER modifies or clears `automationBlocked: true` (Law #10).
    """

    def __init__(self, projects_root: Path) -> None:
        self.projects_root = projects_root

    def _guard_file_map(self) -> Dict[str, Path]:
        sm = self.projects_root / "social-media"
        gear = self.projects_root / "hcmc-gear-sale"
        return {
            "twitter": sm / "twitter-x" / "target_creators_and_limits.json",
            "linkedin": sm / "linkedin" / "target_creators_and_limits.json",
            "threads": sm / "threads" / "target_creators_and_limits.json",
            "instagram": sm / "instagram" / "target_creators_and_limits.json",
            "facebook": sm / "archive" / "facebook" / "fb_automation_guard.json",
            "fb_marketplace": gear / "config" / "fb_marketplace_guard.json",
            "gear_global": gear / ".platform_circuit_breaker.json",
        }

    @staticmethod
    def _read_guard_fail_closed(path: Path, required: bool = True) -> Tuple[bool, List[str], str]:
        """Return `(blocked, allowed_ops_while_blocked, reason)`. Missing required or corrupt JSON = fail-closed `True`."""
        if not path.is_file():
            if required:
                return (True, [], f"Missing required guard file ({path.name}) — fail-closed")
            return (False, [], "")
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                return (True, [], f"Malformed non-object guard file: {path.name}")
        except Exception as exc:
            return (True, [], f"Corrupt/unreadable guard file ({path.name}): {exc}")

        blocked = bool(
            raw.get("automationBlocked")
            or raw.get("blocked")
            or raw.get("frozen")
            or raw.get("circuitOpen")
        )
        # Also inspect nested per-platform blocks inside `.platform_circuit_breaker.json`
        for v in raw.values():
            if isinstance(v, dict) and (v.get("automationBlocked") or v.get("blocked")):
                blocked = True
        allowed = [str(x).strip() for x in (raw.get("allowedOperationsWhileBlocked") or []) if str(x).strip()]
        reason = str(raw.get("automationBlockedReason") or raw.get("reason") or f"Blocked in {path.name}")
        return (blocked, allowed, reason)

    def audit_all_guards_present(self) -> Tuple[bool, List[str]]:
        """Verify `social-media`, `hcmc-gear-sale`, and all 6 required baseline guard files exist and parse cleanly."""
        issues: List[str] = []
        sm = self.projects_root / "social-media"
        gear = self.projects_root / "hcmc-gear-sale"
        if not sm.is_dir():
            issues.append(f"Missing social-media directory: {sm}")
        if not gear.is_dir():
            issues.append(f"Missing hcmc-gear-sale directory: {gear}")
        for key, path in self._guard_file_map().items():
            req = key in REQUIRED_GUARD_KEYS
            if req and not path.is_file():
                issues.append(f"Missing required guard file [{key}]: {path}")
            elif path.is_file():
                try:
                    parsed = json.loads(path.read_text(encoding="utf-8"))
                    if not isinstance(parsed, dict):
                        issues.append(f"Non-object guard JSON [{key}]: {path}")
                except Exception as exc:
                    issues.append(f"Corrupt guard JSON [{key}] ({path}): {exc}")
        return (len(issues) == 0, issues)

    def check_sidecar_allowed(self, sidecar: SidecarDefinition) -> Tuple[bool, str]:
        if not sidecar.is_social:
            return (True, "non-social")

        sm = self.projects_root / "social-media"
        gear = self.projects_root / "hcmc-gear-sale"
        if not sm.is_dir() or not gear.is_dir():
            return (
                False,
                "PAUSED_CIRCUIT_BREAKER[projects_root]: social-media or hcmc-gear-sale directory missing/unmounted",
            )

        gmap = self._guard_file_map()
        states: Dict[str, Tuple[bool, List[str], str]] = {
            key: self._read_guard_fail_closed(path, required=(key in REQUIRED_GUARD_KEYS))
            for key, path in gmap.items()
        }

        # Expand shared blast-radius sets (Law #9):
        # - Meta Accounts Center: Threads <-> Instagram share the same Meta identity
        # - Facebook + FB Marketplace + gear_global block one another
        platforms_to_check = set(sidecar.platforms)
        if not platforms_to_check:
            # Generic social sidecar (`social-evening-analyst` / `creator-growth`): check all guards!
            platforms_to_check = set(states.keys())

        if "threads" in platforms_to_check or "instagram" in platforms_to_check:
            platforms_to_check.update({"threads", "instagram"})
        if "facebook" in platforms_to_check or "fb_marketplace" in platforms_to_check:
            platforms_to_check.update({"facebook", "fb_marketplace", "gear_global"})
        if "chotot" in platforms_to_check or "zalo" in platforms_to_check:
            platforms_to_check.add("gear_global")

        # Unknown/unmapped social platform (`vk`, `youtube`, `reddit`, `tiktok`, `whatsapp`, `job_boards`)
        # still verifies global baseline guard health (`gear_global`) so unmounted/corrupt repos fail closed.
        if not (platforms_to_check & set(states.keys())):
            platforms_to_check.add("gear_global")

        for plat in sorted(platforms_to_check):
            if plat not in states:
                continue
            blocked, allowed_ops, reason = states[plat]
            if not blocked:
                continue
            # LinkedIn partial-freeze support ONLY when sidecar declares an explicit allowed operation
            if (
                plat == "linkedin"
                and sidecar.explicit_operation
                and sidecar.explicit_operation in allowed_ops
            ):
                continue
            return (False, f"PAUSED_CIRCUIT_BREAKER[{plat}]: {reason}")

        return (True, "ok")


class AgySidecarScheduler:
    """24/7 cron scheduler with fail-closed anti-ban preflight, single-leader lease fence, non-round jitter, and 0 retries."""

    def __init__(
        self,
        gemini_config_dir: Path,
        projects_root: Path,
        bridge_url: str = "http://127.0.0.1:17389",
        bridge_token: str = "",
        proxy_health_url: str = "http://127.0.0.1:19223/__proxy_health__",
        enable_social_sidecars: bool = False,
        social_cooldown_range_sec: Tuple[int, int] = (1153, 1727),  # 19m 13s .. 28m 47s organic jitter
        per_run_timeout_sec: float = 887.0,
        jitter_fn: Optional[Callable[[int, int], int]] = None,
        leader_fence_path: Optional[Path] = None,
        scheduler_role: str = "cloud",
        require_leader_fence: bool = False,
        social_lock_dir: Optional[Path] = None,
        dispatch_jitter_range_sec: Tuple[int, int] = (0, 0),
    ) -> None:
        self.gemini_config_dir = gemini_config_dir
        self.projects_root = projects_root
        self.bridge_url = bridge_url.rstrip("/")
        self.bridge_token = bridge_token.strip()
        self.proxy_health_url = proxy_health_url
        self.enable_social_sidecars = enable_social_sidecars
        self.social_cooldown_range_sec = social_cooldown_range_sec
        self.per_run_timeout_sec = per_run_timeout_sec
        self.auditor = CircuitBreakerAuditor(projects_root)
        self._jitter_fn = jitter_fn or random.randint
        self.leader_fence_path = leader_fence_path if leader_fence_path is not None else (gemini_config_dir / "cron_leader_fence.json")
        self.scheduler_role = scheduler_role
        self.require_leader_fence = require_leader_fence
        self.dispatch_jitter_range_sec = dispatch_jitter_range_sec

        lock_dir = social_lock_dir if social_lock_dir is not None else (gemini_config_dir / ".locks")
        self.wave_mutex = SocialWaveMutex(
            state_dir=lock_dir,
            cooldown_range_sec=social_cooldown_range_sec,
            jitter_fn=self._jitter_fn,
        )

        self._fired_minute_keys: Set[str] = set()
        self._inproc_social_mutex = asyncio.Lock()
        self.audit_events: List[Dict[str, Any]] = []

    def _record_event(self, sidecar_id: str, decision: str, detail: str = "") -> Dict[str, Any]:
        ev = {
            "timestamp": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "sidecarId": sidecar_id,
            "decision": decision,
            "detail": detail,
        }
        self.audit_events = (self.audit_events + [ev])[-100:]
        print(f"[agy-sidecar-scheduler] {sidecar_id}: {decision} {detail}".strip(), flush=True)
        return ev

    async def _verify_residential_proxy_healthy(self) -> Tuple[bool, str]:
        def _fetch() -> Tuple[bool, str]:
            req = urllib.request.Request(self.proxy_health_url, method="GET")
            try:
                with urllib.request.urlopen(req, timeout=4.0) as resp:
                    if resp.status != 200:
                        return (False, f"proxy health HTTP {resp.status}")
                    data = json.loads(resp.read().decode("utf-8"))
                    if not isinstance(data, dict):
                        return (False, "proxy health returned non-object JSON")
            except Exception as exc:
                return (False, f"proxy health unreachable: {exc}")

            if not data.get("proxyConfigured"):
                return (False, "CHROME_PROXY_SERVER is empty")
            if not data.get("upstreamHealthy"):
                return (False, f"upstream proxy unhealthy ({data.get('lastError')})")
            if data.get("isDatacenterExit") is True:
                return (False, f"datacenter proxy exit blocked ({data.get('lastError')})")
            if not data.get("exitIpVerifiedNonDatacenter"):
                return (False, f"exit IP not verified non-datacenter ({data.get('lastError')})")

            host_ip = str(data.get("hostPublicIp") or "").strip()
            exit_ip = str(data.get("upstreamExitIp") or "").strip()
            host_asn = normalize_asn(str(data.get("hostPublicAsn") or ""))
            up_asn = normalize_asn(str(data.get("upstreamAsn") or ""))
            up_org = str(data.get("upstreamOrg") or "").strip()

            if not is_valid_global_ip(host_ip):
                return (False, f"hostPublicIp '{host_ip}' missing or non-global (fail-closed)")
            if not is_valid_global_ip(exit_ip):
                return (False, f"upstreamExitIp '{exit_ip}' missing or non-global (fail-closed)")
            if exit_ip == host_ip:
                return (False, f"upstreamExitIp ({exit_ip}) equals host datacenter IP")
            if not up_asn or not up_org:
                return (False, "missing upstreamAsn/upstreamOrg metadata in proxy health (fail-closed)")
            if host_asn and up_asn == host_asn:
                return (False, f"upstreamAsn ({up_asn}) matches host datacenter ASN ({host_asn})")

            is_dc, dc_reason = is_datacenter_asn_or_org(up_asn, up_org)
            if is_dc:
                return (False, f"datacenter ASN/Org blocked ({dc_reason})")

            return (True, f"verified residential exit {exit_ip} ({up_asn} {up_org})")

        return await asyncio.to_thread(_fetch)

    async def evaluate_and_dispatch(self, sidecar: SidecarDefinition, now_ts: Optional[float] = None) -> Dict[str, Any]:
        """Evaluate single-leader fence + all anti-ban gates for `sidecar` and dispatch once with 0 retries."""
        now = float(now_ts if now_ts is not None else time.time())

        # Gate 0: Single-Leader Lease Fence (`active_runner == scheduler_role` + `residential_social_cutover` binding)
        leader_ok, leader_reason = verify_leader_fence(
            fence_path=self.leader_fence_path,
            expected_runner=self.scheduler_role,
            require_fence_file=self.require_leader_fence,
            is_social_job=sidecar.is_social,
        )
        if not leader_ok:
            return self._record_event(sidecar.sidecar_id, "PAUSED_NOT_ACTIVE_LEADER", leader_reason)

        if sidecar.is_social:
            # Gate 1: Single-Active-Host Social Cutover Fence (`ENABLE_SOCIAL_SIDECARS=0` default)
            if not self.enable_social_sidecars:
                return self._record_event(
                    sidecar.sidecar_id,
                    "PAUSED_SOCIAL_SIDECARS_DISABLED",
                    "Set ENABLE_SOCIAL_SIDECARS=1 only after pausing MacBook social schedules",
                )

            # Gate 2: Verified Residential ISP Proxy Egress + Non-Datacenter ASN
            proxy_ok, proxy_reason = await self._verify_residential_proxy_healthy()
            if not proxy_ok:
                return self._record_event(sidecar.sidecar_id, "PAUSED_NO_VERIFIED_RESIDENTIAL_PROXY", proxy_reason)

            # Gate 3: All 7 Circuit-Breaker Files + Missing/Corrupt Fail-Close + Meta Blast-Radius Audit
            cb_ok, cb_reason = self.auditor.check_sidecar_allowed(sidecar)
            if not cb_ok:
                return self._record_event(sidecar.sidecar_id, "PAUSED_CIRCUIT_BREAKER", cb_reason)

            # Gate 4: Cross-Process `fcntl.flock` Social Lock + Persisted Non-Round Cooldown Ledger
            if self._inproc_social_mutex.locked():
                return self._record_event(sidecar.sidecar_id, "DEFERRED_ANTI_WAVE_STAGGER", "in-process social wave active")

            async with self._inproc_social_mutex:
                with self.wave_mutex.try_acquire_wave(job_id=sidecar.sidecar_id, now_ts=now, reserve_cooldown=True) as (
                    acquired,
                    wave_reason,
                    _cooldown_sec,
                ):
                    if not acquired:
                        return self._record_event(sidecar.sidecar_id, "DEFERRED_ANTI_WAVE_STAGGER", wave_reason)

                    # Re-verify circuit breaker inside the exclusive cross-process lock right before dispatch
                    cb_ok2, cb_reason2 = self.auditor.check_sidecar_allowed(sidecar)
                    if not cb_ok2:
                        return self._record_event(sidecar.sidecar_id, "PAUSED_CIRCUIT_BREAKER", cb_reason2)

                    return await self._dispatch_to_bridge_once(sidecar)

        return await self._dispatch_to_bridge_once(sidecar)

    async def _dispatch_to_bridge_once(self, sidecar: SidecarDefinition) -> Dict[str, Any]:
        """Dispatch `POST /api/chat/new` with optional organic second jitter, bounded timeout, and strictly 0 retries (Law #6)."""
        lo_j, hi_j = self.dispatch_jitter_range_sec
        if hi_j > 0 and hi_j >= lo_j:
            j_sec = int(self._jitter_fn(lo_j, hi_j))
            if j_sec == 30:
                j_sec = 37
            if j_sec > 0:
                await asyncio.sleep(float(j_sec))

        def _post() -> Dict[str, Any]:
            headers = {"Content-Type": "application/json"}
            if self.bridge_token:
                headers["Authorization"] = f"Bearer {self.bridge_token}"
            body = json.dumps({"projectId": sidecar.project_id, "text": sidecar.prompt}).encode("utf-8")
            req = urllib.request.Request(f"{self.bridge_url}/api/chat/new", data=body, headers=headers, method="POST")
            with urllib.request.urlopen(req, timeout=min(30.0, self.per_run_timeout_sec)) as resp:
                return json.loads(resp.read().decode("utf-8"))

        try:
            res = await asyncio.wait_for(asyncio.to_thread(_post), timeout=self.per_run_timeout_sec)
            if res.get("ok"):
                return self._record_event(sidecar.sidecar_id, "DISPATCHED", f"chatId={res.get('chatId')}")
            return self._record_event(sidecar.sidecar_id, "FAILED_NO_RETRY", str(res.get("error") or "bridge error"))
        except Exception as exc:
            return self._record_event(sidecar.sidecar_id, "FAILED_NO_RETRY", str(exc))

    async def tick_once(self, utc_now: Optional[dt.datetime] = None) -> List[Dict[str, Any]]:
        now_dt = (utc_now or dt.datetime.now(dt.timezone.utc)).replace(second=0, microsecond=0)
        sidecars, cfg_err = load_sidecar_definitions_checked(self.gemini_config_dir)
        if cfg_err:
            ev = self._record_event("__config__", "PAUSED_CORRUPT_CONFIG", cfg_err)
            return [ev]

        results: List[Dict[str, Any]] = []

        # Bound dedupe set memory
        if len(self._fired_minute_keys) > 4000:
            self._fired_minute_keys.clear()

        for sc in sidecars:
            try:
                tz = ZoneInfo(sc.timezone_name)
            except Exception:
                tz = dt.timezone.utc  # type: ignore
            local_dt = now_dt.astimezone(tz)
            minute_key = f"{sc.sidecar_id}:{local_dt.strftime('%Y-%m-%dT%H:%M')}"
            if minute_key in self._fired_minute_keys:
                continue
            if cron_matches_datetime(sc.cron_expr, local_dt):
                self._fired_minute_keys.add(minute_key)
                ev = await self.evaluate_and_dispatch(sc)
                results.append(ev)
        return results


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="24/7 Antigravity Sidecar Cron Dispatcher with platform-ban-guard")
    p.add_argument(
        "--gemini-config-dir",
        default=os.environ.get("GEMINI_CONFIG_DIR", str(Path.home() / ".gemini" / "config")),
    )
    p.add_argument(
        "--projects-root",
        default=os.environ.get("PROJECTS_ROOT", str(Path.home() / "Projects")),
    )
    p.add_argument("--bridge-url", default=os.environ.get("ANTIGRAVITY_BRIDGE_URL", "http://127.0.0.1:17389"))
    p.add_argument("--proxy-health-url", default=os.environ.get("CHROME_PROXY_HEALTH_URL", "http://127.0.0.1:19223/__proxy_health__"))
    p.add_argument(
        "--leader-fence-file",
        default=os.environ.get("AGY_CRON_LEADER_FENCE_PATH", ""),
        help="Path to cron_leader_fence.json (defaults to <gemini-config-dir>/cron_leader_fence.json)",
    )
    p.add_argument(
        "--scheduler-role",
        default=os.environ.get("AGY_CRON_RUNNER_ROLE", "cloud"),
        choices=("cloud", "mac"),
    )
    p.add_argument(
        "--require-leader-fence",
        action="store_true",
        default=os.environ.get("AGY_REQUIRE_LEADER_FENCE", "1").strip().lower() in ("1", "true", "yes"),
    )
    return p.parse_args(argv)


async def _async_main() -> int:
    args = parse_args()
    cfg_dir = Path(args.gemini_config_dir).expanduser()
    fence_path = Path(args.leader_fence_file).expanduser() if args.leader_fence_file else (cfg_dir / "cron_leader_fence.json")
    enable_social = os.environ.get("ENABLE_SOCIAL_SIDECARS", "0").strip().lower() in ("1", "true", "yes")
    scheduler = AgySidecarScheduler(
        gemini_config_dir=cfg_dir,
        projects_root=Path(args.projects_root).expanduser(),
        bridge_url=args.bridge_url,
        bridge_token=os.environ.get("BRIDGE_AUTH_TOKEN", ""),
        proxy_health_url=args.proxy_health_url,
        enable_social_sidecars=enable_social,
        leader_fence_path=fence_path,
        scheduler_role=args.scheduler_role,
        require_leader_fence=bool(args.require_leader_fence),
        dispatch_jitter_range_sec=(11, 49),
    )
    print(
        f"[agy-sidecar-scheduler] Started (role={args.scheduler_role}, require_fence={bool(args.require_leader_fence)}, "
        f"ENABLE_SOCIAL_SIDECARS={int(enable_social)}, config={cfg_dir})",
        flush=True,
    )
    stop_ev = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_ev.set)
        except NotImplementedError:
            pass

    while not stop_ev.is_set():
        await scheduler.tick_once()
        try:
            # Non-round organic tick interval (19.3..24.7s, never exact round 20.0s/30.0s)
            await asyncio.wait_for(stop_ev.wait(), timeout=random.uniform(19.3, 24.7))
        except asyncio.TimeoutError:
            pass
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(_async_main()))
