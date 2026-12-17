#!/usr/bin/env python3
"""
Headless 24/7 Antigravity Scheduled Sidecar Cron Dispatcher (`agy_sidecar_scheduler.py`).

Executes migrated `~/.gemini/config/sidecars/*/sidecar.json` cron schedules on Linux by
creating isolated per-sidecar conversations via `agy_linux_bridge.py` (`http://127.0.0.1:17389/api/chat/new`),
while strictly enforcing ALL 10 Hard Anti-Ban Engineering Laws (`platform-ban-guard`):

1. Single-Active-Host Cutover Fence (`ENABLE_SOCIAL_SIDECARS=0` default, Laws #5 & #9):
   - Prevents dual-host stacked waves while MacBook LaunchAgents / Desktop sidecars are active.
2. Verified Non-Datacenter Residential ISP Proxy Gate (Law #9):
   - Queries `http://127.0.0.1:19223/__proxy_health__` (`chrome_proxy_forwarder.py`) and blocks
     every social/messaging/marketplace sidecar unless `proxyConfigured`, `upstreamHealthy`,
     and `exitIpVerifiedNonDatacenter` are ALL `True`.
3. All 7 Circuit-Breaker Guard Files + Corrupt-JSON Fail-Close + Meta Blast-Radius (Laws #4, #9, #10):
   - Checks all 7 guard JSONs across `social-media` and `hcmc-gear-sale`.
   - Any unreadable/corrupt guard file is treated as `automationBlocked: True` (fail-closed).
   - Shared Meta Accounts Center blast-radius: `threads` <-> `instagram` block each other;
     any Facebook or FB Marketplace guard blocks all `facebook` and `fb_marketplace` runs.
   - LinkedIn `allowedOperationsWhileBlocked` is default-deny unless an explicit `operation`
     is declared and present in `allowedOperationsWhileBlocked`.
   - NEVER modifies or clears `automationBlocked: true`.
4. Anti-Wave Staggering, Non-Round Jitter & Zero Retries (Laws #5 & #6, Global Rule 1):
   - Global single-flight social execution lock + organic non-round `19m 13s .. 28m 47s`
     (`1153s .. 1727s`) inter-social-sidecar cooldown gap + bounded wall-clock timeout with `0` retries.
"""

from __future__ import annotations

import argparse
import asyncio
import datetime as dt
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
from typing import Any, Callable, Dict, List, Optional, Sequence, Set, Tuple
from zoneinfo import ZoneInfo


SOCIAL_SURFACE_KEYWORDS: Dict[str, Tuple[str, ...]] = {
    "instagram": ("instagram", "reels_studio", "ig_"),
    "threads": ("threads",),
    "twitter": ("twitter", "twitter-x", "x.com"),
    "linkedin": ("linkedin",),
    "facebook": ("facebook", "fb_groups"),
    "fb_marketplace": ("fb_marketplace", "marketplace", "hcmc-gear-sale"),
    "chotot": ("chotot", "hcmc-gear-sale"),
    "youtube": ("youtube",),
    "reddit": ("reddit", "hn_reddit"),
    "tiktok": ("tiktok",),
    "zalo": ("zalo",),
    "whatsapp": ("whatsapp",),
}

GENERIC_SOCIAL_MARKERS: Tuple[str, ...] = (
    "social-media",
    "social_evening",
    "creator-growth",
    "comment-responder",
    "feed-radar",
)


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
    """Inspect slug + `agent_permissions` + prompt `args` to detect authenticated social/marketplace surfaces."""
    blob_parts = [sidecar_id.lower(), json.dumps(raw_obj.get("agent_permissions") or {}).lower()]
    for a in raw_obj.get("args") or []:
        blob_parts.append(str(a).lower())
    haystack = " ".join(blob_parts)

    matched: Set[str] = set()
    for platform, keywords in SOCIAL_SURFACE_KEYWORDS.items():
        for kw in keywords:
            if re.search(rf"(?<![a-z0-9]){re.escape(kw)}(?![a-z0-9])", haystack):
                matched.add(platform)
                break

    is_social = bool(matched) or any(m in haystack for m in GENERIC_SOCIAL_MARKERS)
    return is_social, matched


def load_sidecar_definitions(gemini_config_dir: Path) -> List[SidecarDefinition]:
    sidecar_project_ids: Dict[str, str] = {}
    cfg_path = gemini_config_dir / "config.json"
    if cfg_path.is_file():
        try:
            cfg_obj = json.loads(cfg_path.read_text(encoding="utf-8"))
            for sc_id, sc_meta in (cfg_obj.get("sidecars") or {}).items():
                if isinstance(sc_meta, dict) and sc_meta.get("projectId"):
                    sidecar_project_ids[str(sc_id)] = str(sc_meta["projectId"])
        except Exception:
            pass

    out: List[SidecarDefinition] = []
    sidecars_dir = gemini_config_dir / "sidecars"
    if not sidecars_dir.is_dir():
        return out

    for child in sorted(sidecars_dir.iterdir()):
        sj = child / "sidecar.json"
        if not child.is_dir() or not sj.is_file():
            continue
        try:
            obj = json.loads(sj.read_text(encoding="utf-8"))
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
    return out


class CircuitBreakerAuditor:
    """
    Fail-closed reader for all 7 platform circuit-breaker files across `social-media` & `hcmc-gear-sale`.
    NEVER modifies or clears `automationBlocked: true` (Law #10).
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
    def _read_guard_fail_closed(path: Path) -> Tuple[bool, List[str], str]:
        """Return `(blocked, allowed_ops_while_blocked, reason)`. Corrupt JSON = fail-closed `True`."""
        if not path.exists():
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

    def check_sidecar_allowed(self, sidecar: SidecarDefinition) -> Tuple[bool, str]:
        if not sidecar.is_social:
            return (True, "non-social")

        gmap = self._guard_file_map()
        states: Dict[str, Tuple[bool, List[str], str]] = {
            key: self._read_guard_fail_closed(path) for key, path in gmap.items()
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

        for plat in sorted(platforms_to_check):
            if plat not in states:
                continue
            blocked, allowed_ops, reason = states[plat]
            if not blocked:
                continue
            # LinkedIn partial-freeze support ONLY when sidecar declares an explicit allowed operation
            if plat == "linkedin" and sidecar.explicit_operation and sidecar.explicit_operation in allowed_ops:
                continue
            return (False, f"PAUSED_CIRCUIT_BREAKER[{plat}]: {reason}")

        return (True, "ok")


class AgySidecarScheduler:
    """24/7 cron scheduler with fail-closed anti-ban preflight, non-round jitter, and 0 retries."""

    def __init__(
        self,
        gemini_config_dir: Path,
        projects_root: Path,
        bridge_url: str = "http://127.0.0.1:17389",
        bridge_token: str = "",
        proxy_health_url: str = "http://127.0.0.1:19223/__proxy_health__",
        enable_social_sidecars: bool = False,
        social_cooldown_range_sec: Tuple[int, int] = (1153, 1727),  # 19m 13s .. 28m 47s organic jitter
        per_run_timeout_sec: float = 900.0,
        jitter_fn: Optional[Callable[[int, int], int]] = None,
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

        self._fired_minute_keys: Set[str] = set()
        self._social_mutex = asyncio.Lock()
        self._next_social_allowed_ts: float = 0.0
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
            except Exception as exc:
                return (False, f"proxy health unreachable: {exc}")

            if not data.get("proxyConfigured"):
                return (False, "CHROME_PROXY_SERVER is empty")
            if not data.get("upstreamHealthy"):
                return (False, f"upstream proxy unhealthy ({data.get('lastError')})")
            if not data.get("exitIpVerifiedNonDatacenter"):
                return (False, f"exit IP not verified non-datacenter ({data.get('lastError')})")
            return (True, f"verified residential exit {data.get('upstreamExitIp')}")

        return await asyncio.to_thread(_fetch)

    async def evaluate_and_dispatch(self, sidecar: SidecarDefinition, now_ts: Optional[float] = None) -> Dict[str, Any]:
        """Evaluate all anti-ban gates for `sidecar` and dispatch once with 0 retries if permitted."""
        now = float(now_ts if now_ts is not None else time.time())

        if sidecar.is_social:
            # Gate 1: Single-Active-Host Cutover Fence (`ENABLE_SOCIAL_SIDECARS=0` default)
            if not self.enable_social_sidecars:
                return self._record_event(
                    sidecar.sidecar_id,
                    "PAUSED_SOCIAL_SIDECARS_DISABLED",
                    "Set ENABLE_SOCIAL_SIDECARS=1 only after pausing MacBook social schedules",
                )

            # Gate 2: Verified Residential ISP Proxy Egress (`exit_ip != host_datacenter_ip`)
            proxy_ok, proxy_reason = await self._verify_residential_proxy_healthy()
            if not proxy_ok:
                return self._record_event(sidecar.sidecar_id, "PAUSED_NO_VERIFIED_RESIDENTIAL_PROXY", proxy_reason)

            # Gate 3: All 7 Circuit-Breaker Files + Meta Blast-Radius Audit
            cb_ok, cb_reason = self.auditor.check_sidecar_allowed(sidecar)
            if not cb_ok:
                return self._record_event(sidecar.sidecar_id, "PAUSED_CIRCUIT_BREAKER", cb_reason)

            # Gate 4: Global Single-Flight Social Lock + Non-Round Inter-Sidecar Cooldown
            if self._social_mutex.locked() or now < self._next_social_allowed_ts:
                rem = max(0, int(self._next_social_allowed_ts - now))
                return self._record_event(
                    sidecar.sidecar_id,
                    "DEFERRED_ANTI_WAVE_STAGGER",
                    f"cooldown remaining {rem}s",
                )

            async with self._social_mutex:
                # Re-verify circuit breaker right before dispatch
                cb_ok2, cb_reason2 = self.auditor.check_sidecar_allowed(sidecar)
                if not cb_ok2:
                    return self._record_event(sidecar.sidecar_id, "PAUSED_CIRCUIT_BREAKER", cb_reason2)

                cooldown = self._jitter_fn(*self.social_cooldown_range_sec)
                self._next_social_allowed_ts = time.time() + cooldown
                return await self._dispatch_to_bridge_once(sidecar)

        return await self._dispatch_to_bridge_once(sidecar)

    async def _dispatch_to_bridge_once(self, sidecar: SidecarDefinition) -> Dict[str, Any]:
        """Dispatch `POST /api/chat/new` with bounded timeout and strictly 0 retries (Law #6)."""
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
        sidecars = load_sidecar_definitions(self.gemini_config_dir)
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
    return p.parse_args(argv)


async def _async_main() -> int:
    args = parse_args()
    enable_social = os.environ.get("ENABLE_SOCIAL_SIDECARS", "0").strip().lower() in ("1", "true", "yes")
    scheduler = AgySidecarScheduler(
        gemini_config_dir=Path(args.gemini_config_dir).expanduser(),
        projects_root=Path(args.projects_root).expanduser(),
        bridge_url=args.bridge_url,
        bridge_token=os.environ.get("BRIDGE_AUTH_TOKEN", ""),
        proxy_health_url=args.proxy_health_url,
        enable_social_sidecars=enable_social,
    )
    print(
        f"[agy-sidecar-scheduler] Started (ENABLE_SOCIAL_SIDECARS={int(enable_social)}, config={args.gemini_config_dir})",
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
            await asyncio.wait_for(stop_ev.wait(), timeout=20.0)
        except asyncio.TimeoutError:
            pass
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(_async_main()))
