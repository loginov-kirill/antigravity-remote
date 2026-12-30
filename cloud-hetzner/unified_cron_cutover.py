#!/usr/bin/env python3
"""
Unified Desktop-to-Cloud Cron Cutover, Single-Leader Lease Guard & Datacenter-IP Social Firewall
(`cloud-hetzner/unified_cron_cutover.py`).

Responsibilities:
1. Full Background Agent Inventory & Strict Default-Deny 3-Tier Classifier:
   - Discovers every recurring automation configured on MacBook across:
     (a) Antigravity Desktop automation projects & `sidecars/*` (`:17389/api/status` `isAutomation: true`,
         `~/.gemini/config/{config.json,sidecars,sidecars_disabled,projects}`, `~/.gemini/antigravity/sidecar_data`)
     (b) macOS `~/Library/LaunchAgents/*.plist`
     (c) Local `crontab`
   - Deterministically classifies every job into 3 tiers:
     * `cloud_cron_safe`: Explicit verified allowlist of zero-browser OAuth/API/DB/email/diagnostics/finance/digest/RAG/orchestrator
       jobs that run 24/7 in cloud `cron` / `agy_sidecar_scheduler.py` with collision-free organic non-round jitter
       (never `:00`, `:15`, `:30`, `:45`, or `1800s` per Global Rule 1).
     * `residential_ip_guarded`: Any job touching authenticated personal social, messaging, marketplace, or job-board
       web sessions (`X`, `LinkedIn`, `Instagram`, `Threads`, `Facebook`, `VK`, `Reddit`, `YouTube`, `TikTok`,
       `Zalo`, `WhatsApp`, `Cho Tot`, ATS portals), PLUS the fail-closed default for any unknown job.
       Splits cloud drafting/orchestration (`approved=0`) from residential browser execution behind a hard
       fail-closed Datacenter-IP & ASN Firewall (`0` retries).
     * `mac_hardware_local`: Strictly local macOS hardware/AppKit/CoreAudio/USB/HID/GPU daemons (`AntigravityHUD`,
       `BrowserRecorderTray`, `agent-browser-recorder`, `iphone-bridge`, `WindowSplitter`, `Ollama`, `lifelog-daemon`
       local Mac audio tap). Never migrated to Linux and never paused during cloud cutover.
2. Zero-Overlap Single-Leader Lease Fence & Desktop Automation Deactivator:
   - Atomic `cron_leader_fence.json` (`active_runner: "mac" | "cloud"`, monotonic `epoch`, CSPRNG `lease_token`, `fcntl.flock`).
   - Safe idempotent CLI commands:
     `inventory`, `verify-no-overlap`, `stage-cloud-crontab`, `cutover-to-cloud --pause-desktop`,
     `rollback-to-mac`, and `run-guarded`.
   - Strict ordering: `cutover-to-cloud --pause-desktop --apply` verifies remote Cloud health FIRST (never dropping Mac
     jobs while VPS is still booting), pauses Mac schedules & passes local `verify-no-overlap`, and ONLY THEN promotes
     Cloud to `active_runner: "cloud"`. `rollback-to-mac --apply` fences Cloud FIRST before restoring Mac schedules.
3. Safety & Mobile Sync:
   - Routes 100% of cutover & critical firewall/guard alerts strictly to `Lifelog` (`http://127.0.0.1:17420/api/v1/notify`),
     with zero Telegram bot pings and zero long dashes.
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import os
import plistlib
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, Optional, Sequence, Set, Tuple

CLOUD_DIR = Path(__file__).resolve().parent
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

from agy_sidecar_scheduler import (  # noqa: E402
    CircuitBreakerAuditor,
    SidecarDefinition,
    SocialWaveMutex,
    classify_sidecar_platforms,
    verify_leader_fence,
)
from chrome_proxy_forwarder import (  # noqa: E402
    is_datacenter_asn_or_org,
    is_valid_global_ip,
    normalize_asn,
)


TIER_CLOUD_CRON_SAFE = "cloud_cron_safe"
TIER_RESIDENTIAL_IP_GUARDED = "residential_ip_guarded"
TIER_MAC_HARDWARE_LOCAL = "mac_hardware_local"

ROUND_BANNED_MINUTES: frozenset[int] = frozenset({0, 15, 30, 45})
ORGANIC_CANDIDATE_MINUTES: Tuple[int, ...] = tuple(
    m for m in range(1, 60) if m not in ROUND_BANNED_MINUTES and m % 10 != 0 and m % 5 != 0
)

# Explicit macOS hardware / AppKit UI / CoreAudio / IOKit HID / USB WDA / Metal GPU jobs.
MAC_HARDWARE_LOCAL_LABELS: frozenset[str] = frozenset(
    {
        # The Cognee index is rebuilt from material that only exists on the Mac (vault, project
        # docs, transcripts). A cloud-side rebuild prunes it, so the rebuild and the signed
        # snapshot push (`cognee_snapshot.py`) both stay on the Mac for good.
        "com.solotounicorn.cognee-nightly-sync",
        "com.solotounicorn.cognee-cloud-snapshot",
        "com.solotounicorn.AntigravityHUD",
        "com.solotounicorn.WindowSplitter",
        "com.solotounicorn.browser-recorder-tray",
        "com.solotounicorn.agent-browser-recorder",
        "com.solotounicorn.iphone-bridge",
        "com.solotounicorn.lifelog-daemon",
        "com.ollama.serve",
        "com.google.antigravity-cli-daemon",
        "com.google.GoogleUpdater.wake",
        "com.google.keystone.agent",
        "com.google.keystone.xpcservice",
        "ax.max.noswoosh",
        "com.user.capslocktobackspace",
        "com.user.keyrepeat",
        "com.user.quickshot",
        "com.user.spacecarousel",
        "io.sideloadly.daemon",
    }
)

MAC_HARDWARE_KEYWORDS: Tuple[str, ...] = (
    "antigravityhud.app",
    "windowsplitter.app",
    "browserrecordertray",
    "recorder_daemon.mjs",
    "iphone-mcp",
    "mac_bridge_server.py",
    "ollama.app",
    "hidutil",
    "keyrepeat",
    "quickshot",
    "space_carousel.py",
    "noswoosh",
    "sideloadly",
    "googleupdater",
    "keystone",
    "apple health xml",
)

# Strict explicit allowlist of verified zero-browser OAuth/API/DB/RAG jobs (`Defect 9D`).
# Any job NOT matching `MAC_HARDWARE_LOCAL` and NOT matching this allowlist (or containing any
# social/browser keyword) defaults to `TIER_RESIDENTIAL_IP_GUARDED` (fail-closed).
VERIFIED_CLOUD_CRON_SAFE_ALLOWLIST: frozenset[str] = frozenset(
    {
        "daily-gmail-triage",
        "vocaai-daily-diagnostics",
        "daily-health-sync",
        "gmail",
        "com.solotounicorn.stores-monetization-digest",
        "com.solotounicorn.day-copilot",
        "com.solotounicorn.antigravity-chat-vault",
        "com.solotounicorn.personal-cfo-cron",
        "personal-cfo-cron-sync",
    }
)

VERIFIED_CLOUD_CRON_COMMAND_PATTERNS: Tuple[str, ...] = (
    "stores-digest",
    "-m day_copilot daemon",
    "antigravity_chat_vault.py",
    "cfo_cli.py cron-sync",
    "run_cfo_cron.sh",
    "gmail_triage_logger.mjs",
    "vocaai_diagnostics.py",
)

# Mac jobs that stay active locally even after cloud cutover (either because they are `mac_hardware_local`
# or because `antigravity-chat-vault` archives Mac-local transcripts independently without duplicate alerts).
KEEP_ACTIVE_ON_MAC_AFTER_CUTOVER: frozenset[str] = frozenset(
    {
        "com.solotounicorn.antigravity-chat-vault",
    }
)

RESIDENTIAL_SURFACE_PATTERNS: Dict[str, Tuple[str, ...]] = {
    "twitter": ("twitter", "twitter-x", "x.com", "twitter.js"),
    "linkedin": ("linkedin", "linkedin.js", "linkedin_weekly_connector"),
    "instagram": ("instagram", "ig_autopilot", "reels_studio"),
    "threads": ("threads", "threads.js"),
    "facebook": ("facebook", "facebook.js", "fb_groups", "facebook-bangkok"),
    "fb_marketplace": ("fb_marketplace", "gear_inbox", "hcmc-gear"),
    "vk": ("vk", "vk_", "mcp(vk", "vk.com", "vk.ru", "vkontakte", "vk_mcp", "vk.js"),
    "reddit": ("reddit", "hn_reddit"),
    "youtube": ("youtube", "youtube.js", "studio.youtube.com", "scout-youtube"),
    "tiktok": ("tiktok", "tiktok.js"),
    "zalo": ("zalo", "scan-zalo", "reply-zalo"),
    "whatsapp": ("whatsapp", "web.whatsapp.com"),
    "chotot": ("chotot", "scan-chotot", "reply-chotot"),
    "social_studio": (
        "post_scheduler.js run-due",
        "anomaly_spike_bot.js",
        "supervisor.js",
        "social-evening-analyst",
        "creator-growth-autopilot",
        "agent social studio",
    ),
    "job_boards": (
        "glassdoor",
        "indeed.com",
        "wellfound",
        "otta.com",
        "greenhouse.io",
        "lever.co",
        "myworkdayjobs",
        "ashbyhq",
    ),
}


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sanitize_lifelog_plain_text(raw_text: str, max_chars: int = 380) -> str:
    """Enforce Global Rules 4 & 10: plain text, zero HTML tags, zero long dashes, <= max_chars."""
    txt = re.sub(r"<[^>]+>", "", raw_text or "")
    for dash in ("\u2014", "\u2013", "\u2015", "\u2012", "\u2212", "--"):
        txt = txt.replace(dash, ", ")
    txt = txt.replace(" - ", ", ")
    lines = [re.sub(r"\s+,", ",", re.sub(r"\s+", " ", ln)).strip() for ln in txt.splitlines() if ln.strip()]
    joined = "\n".join(lines)
    if len(joined) > max_chars:
        joined = joined[: max_chars - 3].rstrip() + "..."
    return joined


class LifelogNotifier:
    """
    Push-only notifier targeting Kirill's `Lifelog` app (`http://127.0.0.1:17420/api/v1/notify`).
    Strictly zero Telegram bot (`@myxaaibot`) calls anywhere (Global Rule 10).
    """

    def __init__(
        self,
        api_url: str = "",
        auth_token: str = "",
        token_paths: Optional[Sequence[Path]] = None,
    ) -> None:
        self.api_url = (api_url or os.environ.get("LIFELOG_API_URL") or "http://127.0.0.1:17420").rstrip("/")
        self._explicit_token = (auth_token or os.environ.get("LIFELOG_AUTH_TOKEN") or "").strip()
        default_paths = [
            Path.home() / "Library" / "Application Support" / "Lifelog" / "auth_token.txt",
            Path("/var/lib/antigravity-cloud/lifelog/auth_token.txt"),
        ]
        if os.environ.get("LIFELOG_AUTH_TOKEN_PATH"):
            default_paths.insert(0, Path(os.environ["LIFELOG_AUTH_TOKEN_PATH"]))
        self._token_paths = list(token_paths) if token_paths is not None else default_paths

    def resolve_token(self) -> str:
        if self._explicit_token:
            return self._explicit_token
        for p in self._token_paths:
            try:
                if p.is_file():
                    tok = p.read_text(encoding="utf-8").strip()
                    if tok:
                        return tok
            except Exception:
                continue
        return ""

    def notify(
        self,
        title: str,
        body: str,
        severity: str = "info",
        advisor_key: str = "operations",
    ) -> Dict[str, Any]:
        clean_title = sanitize_lifelog_plain_text(title, max_chars=90)
        clean_body = sanitize_lifelog_plain_text(body, max_chars=360)
        payload = {
            "title": clean_title,
            "body": clean_body,
            "text": f"{clean_title}\n{clean_body}".strip(),
            "severity": severity,
            "advisor_key": advisor_key,
        }
        headers = {"Content-Type": "application/json"}
        tok = self.resolve_token()
        if tok:
            headers["Authorization"] = f"Bearer {tok}"

        req = urllib.request.Request(
            f"{self.api_url}/api/v1/notify",
            data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                parsed = json.loads(raw) if raw.strip().startswith("{") else {"status": resp.status}
                return {"ok": 200 <= resp.status < 300, "response": parsed}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}


@dataclass
class AutomationJobRecord:
    job_id: str
    source: str  # "antigravity_sidecar" | "antigravity_automation_project" | "macos_launchagent" | "local_crontab"
    tier: str    # TIER_CLOUD_CRON_SAFE | TIER_RESIDENTIAL_IP_GUARDED | TIER_MAC_HARDWARE_LOCAL
    enabled_on_mac: bool
    schedule_raw: str
    timezone_name: str
    command_or_prompt: str
    project_id: str = ""
    source_path: str = ""
    platforms: List[str] = field(default_factory=list)
    orchestration_plane: str = ""  # "cloud_cron" | "cloud_cron_draft_only" | "mac_local_only"
    execution_plane: str = ""      # "cloud_direct" | "residential_egress_only" | "mac_local_only"
    pause_on_mac_cutover: bool = False
    has_round_schedule: bool = False
    has_legacy_telegram_flag: bool = False
    classification_reason: str = ""


def detect_residential_platforms(text_blob: str) -> Set[str]:
    lowered = (text_blob or "").lower()
    matched: Set[str] = set()
    for plat, patterns in RESIDENTIAL_SURFACE_PATTERNS.items():
        for pat in patterns:
            if pat.endswith("_") or "(" in pat:
                if re.search(rf"(?<![a-z0-9]){re.escape(pat)}", lowered):
                    matched.add(plat)
                    break
            elif " " in pat or "." in pat or "/" in pat or "_" in pat or "-" in pat:
                if pat in lowered:
                    matched.add(plat)
                    break
            else:
                if re.search(rf"(?<![a-z0-9]){re.escape(pat)}(?![a-z0-9])", lowered):
                    matched.add(plat)
                    break
    return matched


def has_round_interval_or_cron(schedule_raw: str) -> bool:
    """Detect banned exact round intervals (`1800s`, `:00`, `:15`, `:30`, `:45`, multiples of 5m, or any `*/N` starting at `:00`)."""
    s = (schedule_raw or "").strip()
    if not s or s in ("keepalive", "manual", "none"):
        return False
    m_int = re.match(r"^interval:(\d+)s$", s)
    if m_int:
        sec = int(m_int.group(1))
        return sec % 300 == 0 or sec % 60 == 0

    tokens = [t for t in s.split() if not t.startswith(("CRON_TZ=", "TZ="))]
    if len(tokens) == 5:
        min_field = tokens[0]
        if min_field.startswith("*/") or min_field in ("0", "00", "15", "30", "45"):
            return True
        parts = [part.strip() for part in min_field.split(",") if part.strip()]
        if parts and any(part.isdigit() and (int(part) in ROUND_BANNED_MINUTES or int(part) % 5 == 0) for part in parts):
            return True
    return False


def deterministic_organic_jitter(job_id: str, used_slots: Optional[Set[Tuple[str, int]]] = None) -> Tuple[int, int]:
    """
    Compute deterministic non-round `(minute_1_to_59, jitter_seconds_11_to_58)` for `job_id`.
    Never selects minutes `{0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55}` or seconds `{0, 30}`.
    """
    digest = hashlib.sha256(job_id.encode("utf-8")).digest()
    base_idx = int.from_bytes(digest[:2], "big") % len(ORGANIC_CANDIDATE_MINUTES)
    sec_candidates = [s for s in range(11, 59) if s not in (15, 20, 25, 30, 35, 40, 45, 50, 55)]
    jitter_sec = sec_candidates[int.from_bytes(digest[2:4], "big") % len(sec_candidates)]
    return (ORGANIC_CANDIDATE_MINUTES[base_idx], jitter_sec)


def normalize_cron_organic_jitter(
    job_id: str,
    cron_5_field: str,
    used_hour_minute_slots: Optional[Set[Tuple[str, int]]] = None,
) -> Tuple[str, int]:
    """
    Convert any 5-field cron expression into a collision-free organic non-round cron expression + sub-minute second offset.
    Guarantees zero `:00`, `:15`, `:30`, `:45` minute triggers and zero `*/15` / `*/30` round step intervals.
    """
    parts = cron_5_field.strip().split()
    _, jitter_sec = deterministic_organic_jitter(job_id)
    if len(parts) != 5:
        return (cron_5_field, jitter_sec)

    min_f, hr_f, dom_f, mon_f, dow_f = parts
    slots = used_hour_minute_slots if used_hour_minute_slots is not None else set()
    digest = hashlib.sha256(job_id.encode("utf-8")).digest()
    seed = int.from_bytes(digest[:4], "big")

    def _pick_non_colliding_minute(preferred_base: int, hour_key: str) -> int:
        # Walk organic non-round candidates starting near preferred_base + deterministic offset
        candidates = sorted(
            ORGANIC_CANDIDATE_MINUTES,
            key=lambda m: (abs(m - ((preferred_base + (seed % 7) + 3) % 60)), m),
        )
        for cand in candidates:
            if (hour_key, cand) not in slots:
                slots.add((hour_key, cand))
                return cand
        fallback = ORGANIC_CANDIDATE_MINUTES[seed % len(ORGANIC_CANDIDATE_MINUTES)]
        slots.add((hour_key, fallback))
        return fallback

    # Step intervals like `*/5`, `*/10`, `*/15`, `*/20`, `*/30` -> staggered explicit non-round minutes (never `:00`!)
    if min_f.startswith("*/"):
        try:
            step = max(1, int(min_f.split("/", 1)[1]))
        except ValueError:
            step = 30
        if step >= 30:
            m1 = _pick_non_colliding_minute(11, hr_f)
            m2 = _pick_non_colliding_minute((m1 + 31) % 60, hr_f)
            new_min = ",".join(str(x) for x in sorted({m1, m2}))
            return (f"{new_min} {hr_f} {dom_f} {mon_f} {dow_f}", jitter_sec)
        eff_step = max(12, step)
        mins_out: List[int] = []
        for base in list(range(3, 60, eff_step))[:5]:
            mins_out.append(_pick_non_colliding_minute(base, hr_f))
        new_min = ",".join(str(x) for x in sorted(set(mins_out)))
        return (f"{new_min} {hr_f} {dom_f} {mon_f} {dow_f}", jitter_sec)

    # Comma list or single integer minute
    min_tokens = [t.strip() for t in min_f.split(",") if t.strip()]
    if min_tokens and all(t.isdigit() for t in min_tokens):
        rebuilt_mins: List[int] = []
        for tok in min_tokens:
            val = int(tok)
            if val in ROUND_BANNED_MINUTES or val % 5 == 0 or (hr_f, val) in slots:
                rebuilt_mins.append(_pick_non_colliding_minute(val, hr_f))
            else:
                slots.add((hr_f, val))
                rebuilt_mins.append(val)
        new_min = ",".join(str(x) for x in sorted(set(rebuilt_mins)))
        return (f"{new_min} {hr_f} {dom_f} {mon_f} {dow_f}", jitter_sec)

    return (cron_5_field, jitter_sec)


def scrub_legacy_telegram_flags(command_str: str) -> str:
    """Replace legacy `--notify-telegram` / `--telegram` CLI flags with `--notify-lifelog` (Global Rule 10)."""
    out = re.sub(r"(?<![\w-])--notify-telegram(?![\w-])", "--notify-lifelog", command_str)
    out = re.sub(r"(?<![\w-])--telegram(?![\w-])", "--notify-lifelog", out)
    return out


def classify_automation_job(
    job_id: str,
    source: str,
    schedule_raw: str,
    timezone_name: str,
    command_or_prompt: str,
    enabled_on_mac: bool,
    project_id: str = "",
    source_path: str = "",
) -> AutomationJobRecord:
    """
    Deterministic, default-deny 3-tier classifier (`Defect 9D`):
    1. `mac_hardware_local` for explicit macOS hardware / AppKit / CoreAudio / USB / HID / Metal GPU daemons.
    2. `residential_ip_guarded` if ANY social / messaging / marketplace / TikTok / VK / ATS surface is touched.
    3. `cloud_cron_safe` ONLY if explicitly present in `VERIFIED_CLOUD_CRON_SAFE_ALLOWLIST` (or matching
       `VERIFIED_CLOUD_CRON_COMMAND_PATTERNS`) AND zero residential browser surfaces were detected.
    4. Default-deny fallback: any unrecognized job is classified `residential_ip_guarded`.
    """
    combined = f"{job_id} {command_or_prompt} {source_path}"
    lowered = combined.lower()
    has_round = has_round_interval_or_cron(schedule_raw)
    has_tg_flag = bool(re.search(r"(?<![\w-])--(notify-)?telegram(?![\w-])", command_or_prompt))

    # 1. Strictly local macOS hardware / UI / audio / USB / GPU daemons
    if job_id in MAC_HARDWARE_LOCAL_LABELS or any(k in lowered for k in MAC_HARDWARE_KEYWORDS):
        return AutomationJobRecord(
            job_id=job_id,
            source=source,
            tier=TIER_MAC_HARDWARE_LOCAL,
            enabled_on_mac=enabled_on_mac,
            schedule_raw=schedule_raw,
            timezone_name=timezone_name,
            command_or_prompt=command_or_prompt,
            project_id=project_id,
            source_path=source_path,
            platforms=[],
            orchestration_plane="mac_local_only",
            execution_plane="mac_local_only",
            pause_on_mac_cutover=False,
            has_round_schedule=has_round,
            has_legacy_telegram_flag=has_tg_flag,
            classification_reason="macOS local hardware/AppKit/CoreAudio/USB/GPU daemon",
        )

    # 2. Detect any authenticated personal social / messaging / marketplace / job-board surfaces
    platforms = sorted(detect_residential_platforms(combined))
    if platforms:
        # Determine whether drafting/orchestration can stage drafts (`approved=0`) in cloud while browser execution stays residential
        has_draft_split = any(
            k in lowered
            for k in (
                "creator-growth-autopilot",
                "social-evening-analyst",
                "post_scheduler.js",
                "newsjack_radar.js",
                "git_content_harvester.js",
                "anomaly_spike_bot.js",
            )
        )
        return AutomationJobRecord(
            job_id=job_id,
            source=source,
            tier=TIER_RESIDENTIAL_IP_GUARDED,
            enabled_on_mac=enabled_on_mac,
            schedule_raw=schedule_raw,
            timezone_name=timezone_name,
            command_or_prompt=command_or_prompt,
            project_id=project_id,
            source_path=source_path,
            platforms=platforms,
            orchestration_plane="cloud_cron_draft_only" if has_draft_split else "residential_egress_required",
            execution_plane="residential_egress_only",
            pause_on_mac_cutover=True,
            has_round_schedule=has_round,
            has_legacy_telegram_flag=has_tg_flag,
            classification_reason=f"Touches authenticated social/consumer web surfaces ({', '.join(platforms)})",
        )

    # 3. Strict explicit allowlist for zero-browser OAuth / API / DB / RAG jobs
    is_allowlisted = (
        job_id in VERIFIED_CLOUD_CRON_SAFE_ALLOWLIST
        or any(pat in command_or_prompt for pat in VERIFIED_CLOUD_CRON_COMMAND_PATTERNS)
    )
    if is_allowlisted:
        pause_mac = job_id not in KEEP_ACTIVE_ON_MAC_AFTER_CUTOVER
        return AutomationJobRecord(
            job_id=job_id,
            source=source,
            tier=TIER_CLOUD_CRON_SAFE,
            enabled_on_mac=enabled_on_mac,
            schedule_raw=schedule_raw,
            timezone_name=timezone_name,
            command_or_prompt=command_or_prompt,
            project_id=project_id,
            source_path=source_path,
            platforms=[],
            orchestration_plane="cloud_cron",
            execution_plane="cloud_direct",
            pause_on_mac_cutover=pause_mac,
            has_round_schedule=has_round,
            has_legacy_telegram_flag=has_tg_flag,
            classification_reason="Verified zero-browser OAuth/API/DB/RAG allowlist",
        )

    # 4. Fail-closed default-deny for unrecognized jobs (`Defect 9D`)
    return AutomationJobRecord(
        job_id=job_id,
        source=source,
        tier=TIER_RESIDENTIAL_IP_GUARDED,
        enabled_on_mac=enabled_on_mac,
        schedule_raw=schedule_raw,
        timezone_name=timezone_name,
        command_or_prompt=command_or_prompt,
        project_id=project_id,
        source_path=source_path,
        platforms=["unrecognized_default_guarded"],
        orchestration_plane="residential_egress_required",
        execution_plane="residential_egress_only",
        pause_on_mac_cutover=True,
        has_round_schedule=has_round,
        has_legacy_telegram_flag=has_tg_flag,
        classification_reason="Unrecognized job defaulted to residential_ip_guarded (fail-closed)",
    )


def _plist_calendar_to_cron(start_cal: Any) -> str:
    if isinstance(start_cal, dict):
        entries = [start_cal]
    elif isinstance(start_cal, list):
        entries = [x for x in start_cal if isinstance(x, dict)]
    else:
        return "manual"
    if not entries:
        return "manual"

    if len(entries) == 1:
        e = entries[0]
        m = str(e.get("Minute", 0))
        h = str(e.get("Hour", "*"))
        dom = str(e.get("Day", "*"))
        mon = str(e.get("Month", "*"))
        dow = str(e.get("Weekday", "*"))
        return f"{m} {h} {dom} {mon} {dow}"

    # Group multiple `{Hour, Minute}` entries when `Minute` is uniform across hours
    mins = {int(e.get("Minute", 0)) for e in entries}
    hrs = sorted({int(e["Hour"]) for e in entries if "Hour" in e})
    if len(mins) == 1 and len(hrs) == len(entries):
        m_only = next(iter(mins))
        hr_csv = ",".join(str(h) for h in hrs)
        return f"{m_only} {hr_csv} * * *"

    # Mixed hour:minute pairs -> return semicolon-joined 5-field crons
    parts_out = []
    for e in entries:
        m = e.get("Minute", 0)
        h = e.get("Hour", "*")
        parts_out.append(f"{m} {h} * * *")
    return " ; ".join(parts_out)


def _fetch_bridge_automation_projects(bridge_url: str, bridge_token: str = "") -> List[Dict[str, Any]]:
    if not bridge_url:
        return []
    headers: Dict[str, str] = {}
    if bridge_token:
        headers["Authorization"] = f"Bearer {bridge_token}"
    req = urllib.request.Request(f"{bridge_url.rstrip('/')}/api/status", headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=3.0) as resp:
            if resp.status != 200:
                return []
            data = json.loads(resp.read().decode("utf-8"))
            return [p for p in (data.get("projects") or []) if isinstance(p, dict) and p.get("isAutomation")]
    except Exception:
        return []


def _query_launchctl_loaded_labels() -> Set[str]:
    if sys.platform != "darwin":
        return set()
    try:
        out = subprocess.check_output(["launchctl", "list"], text=True, stderr=subprocess.DEVNULL, timeout=4.0)
        labels: Set[str] = set()
        for line in out.splitlines()[1:]:
            cols = line.strip().split()
            if len(cols) >= 3:
                labels.add(cols[2])
        return labels
    except Exception:
        return set()


def _read_local_crontab() -> str:
    try:
        proc = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=4.0)
        if proc.returncode == 0:
            return proc.stdout
    except Exception:
        pass
    return ""


def discover_full_inventory(
    gemini_config_dir: Optional[Path] = None,
    antigravity_dir: Optional[Path] = None,
    launch_agents_dir: Optional[Path] = None,
    bridge_url: str = "http://127.0.0.1:17389",
    bridge_token: str = "",
    crontab_text: Optional[str] = None,
    loaded_launchctl_labels: Optional[Set[str]] = None,
) -> List[AutomationJobRecord]:
    """
    Discover and classify every recurring background automation across:
    (a) Antigravity Desktop automation projects & `sidecars/*` / `sidecars_disabled/*`
    (b) macOS `~/Library/LaunchAgents/*.plist`
    (c) Local `crontab`
    """
    cfg_dir = (gemini_config_dir or (Path.home() / ".gemini" / "config")).expanduser()
    agy_dir = (antigravity_dir or (Path.home() / ".gemini" / "antigravity")).expanduser()
    la_dir = (launch_agents_dir or (Path.home() / "Library" / "LaunchAgents")).expanduser()

    records: List[AutomationJobRecord] = []
    seen_sidecar_ids: Set[str] = set()

    # Read `config.json` sidecar metadata (`projectId` & `enabled`)
    cfg_sidecars: Dict[str, Dict[str, Any]] = {}
    cfg_json_path = cfg_dir / "config.json"
    if cfg_json_path.is_file():
        try:
            cfg_obj = json.loads(cfg_json_path.read_text(encoding="utf-8"))
            if isinstance(cfg_obj, dict) and isinstance(cfg_obj.get("sidecars"), dict):
                for k, v in cfg_obj["sidecars"].items():
                    if isinstance(v, dict):
                        cfg_sidecars[str(k)] = v
        except Exception:
            pass

    # (a1) Scheduled sidecars in `sidecars/` (active dir) and `sidecars_disabled/` (paused dir)
    for folder_name, in_active_dir in (("sidecars", True), ("sidecars_disabled", False)):
        s_root = cfg_dir / folder_name
        if not s_root.is_dir():
            continue
        for child in sorted(s_root.iterdir()):
            sj = child / "sidecar.json"
            if not child.is_dir() or not sj.is_file() or child.name in seen_sidecar_ids:
                continue
            try:
                obj = json.loads(sj.read_text(encoding="utf-8"))
                if not isinstance(obj, dict):
                    continue
            except Exception:
                continue

            seen_sidecar_ids.add(child.name)
            meta = cfg_sidecars.get(child.name, {})
            cfg_enabled = meta.get("enabled", True) is not False
            sj_enabled = obj.get("enabled", True) is not False
            is_enabled = bool(in_active_dir and cfg_enabled and sj_enabled)

            args = obj.get("args") or []
            sched_raw = str(args[0]).strip() if args else "manual"
            tz_name = "Asia/Ho_Chi_Minh"
            cron_tokens: List[str] = []
            for tok in sched_raw.split():
                if tok.startswith(("CRON_TZ=", "TZ=")):
                    tz_name = tok.split("=", 1)[1].strip() or tz_name
                else:
                    cron_tokens.append(tok)
            cron_clean = " ".join(cron_tokens) if len(cron_tokens) == 5 else sched_raw
            prompt = str(args[-1]).strip() if len(args) >= 2 else json.dumps(obj)
            proj_id = str(meta.get("projectId") or child.name)

            # Include `agent_permissions` in classification probe so MCP grants (`zalo`, `facebook`, etc.) are caught
            probe_text = f"{prompt}\n{json.dumps(obj.get('agent_permissions') or {})}"
            rec = classify_automation_job(
                job_id=child.name,
                source="antigravity_sidecar",
                schedule_raw=cron_clean,
                timezone_name=tz_name,
                command_or_prompt=probe_text,
                enabled_on_mac=is_enabled,
                project_id=proj_id,
                source_path=str(sj),
            )
            # Keep clean prompt (without full permissions dump) for display/staging
            rec.command_or_prompt = prompt
            records.append(rec)

    # (a2) Live `/api/status` `isAutomation: true` projects + `projects/*.json` + `sidecar_data/*`
    known_proj_ids = {r.project_id for r in records if r.project_id}
    for sc_id, sc_meta in cfg_sidecars.items():
        # Skip 0-schedule `/` UI plugin sidecars (`android-cli-plugin/*`)
        if "/" in sc_id:
            if sc_meta.get("projectId"):
                known_proj_ids.add(str(sc_meta["projectId"]))
            continue

    bridge_auto_projects = _fetch_bridge_automation_projects(bridge_url=bridge_url, bridge_token=bridge_token)
    for bp in bridge_auto_projects:
        pid = str(bp.get("id") or "").strip()
        pname = str(bp.get("name") or pid).strip()
        if not pid or pid in known_proj_ids or pname in seen_sidecar_ids or "/" in pname:
            continue
        known_proj_ids.add(pid)
        records.append(
            classify_automation_job(
                job_id=pname,
                source="antigravity_automation_project",
                schedule_raw="none",
                timezone_name="Asia/Ho_Chi_Minh",
                command_or_prompt=f"Antigravity automation project container: {pname}",
                enabled_on_mac=False,
                project_id=pid,
                source_path=str(cfg_dir / "projects" / f"{pid}.json"),
            )
        )

    ui_plugin_prefixes = {sc_id.split("/", 1)[0] for sc_id in cfg_sidecars if "/" in sc_id}
    if (agy_dir / "sidecar_data").is_dir():
        for sd in sorted((agy_dir / "sidecar_data").iterdir()):
            if (
                not sd.is_dir()
                or sd.name in seen_sidecar_ids
                or "/" in sd.name
                or sd.name in ui_plugin_prefixes
            ):
                continue
            if any(r.job_id == sd.name for r in records):
                continue
            records.append(
                classify_automation_job(
                    job_id=sd.name,
                    source="antigravity_automation_project",
                    schedule_raw="none",
                    timezone_name="Asia/Ho_Chi_Minh",
                    command_or_prompt=f"Antigravity sidecar_data directory: {sd.name}",
                    enabled_on_mac=False,
                    project_id="",
                    source_path=str(sd),
                )
            )

    # (b) macOS `~/Library/LaunchAgents/*.plist`
    loaded_labels = loaded_launchctl_labels if loaded_launchctl_labels is not None else _query_launchctl_loaded_labels()
    if la_dir.is_dir():
        for plist_path in sorted(la_dir.glob("*.plist")):
            try:
                pl = plistlib.loads(plist_path.read_bytes())
                if not isinstance(pl, dict):
                    continue
            except Exception:
                continue
            label = str(pl.get("Label") or plist_path.stem).strip()
            prog_args = pl.get("ProgramArguments")
            if isinstance(prog_args, list) and prog_args:
                cmd_str = " ".join(str(x) for x in prog_args)
            elif pl.get("Program"):
                cmd_str = str(pl["Program"])
            else:
                cmd_str = label

            if pl.get("StartInterval") is not None:
                sched_str = f"interval:{int(pl['StartInterval'])}s"
            elif pl.get("StartCalendarInterval") is not None:
                sched_str = _plist_calendar_to_cron(pl["StartCalendarInterval"])
            elif pl.get("KeepAlive"):
                sched_str = "keepalive"
            else:
                sched_str = "run_at_load"

            disabled_flag = bool(pl.get("Disabled") is True)
            is_enabled = (not disabled_flag) and (not loaded_labels or label in loaded_labels)
            records.append(
                classify_automation_job(
                    job_id=label,
                    source="macos_launchagent",
                    schedule_raw=sched_str,
                    timezone_name="Asia/Ho_Chi_Minh",
                    command_or_prompt=cmd_str,
                    enabled_on_mac=is_enabled,
                    project_id="",
                    source_path=str(plist_path),
                )
            )

    # (c) Local `crontab`
    raw_cron = crontab_text if crontab_text is not None else _read_local_crontab()
    active_tz = "Asia/Ho_Chi_Minh"
    macro_map = {
        "@hourly": "0 * * * *",
        "@daily": "0 0 * * *",
        "@midnight": "0 0 * * *",
        "@weekly": "0 0 * * 0",
        "@monthly": "0 0 1 * *",
    }
    for idx, raw_line in enumerate(raw_cron.splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith(("CRON_TZ=", "TZ=")) and " " not in line:
            active_tz = line.split("=", 1)[1].strip().strip('"').strip("'") or active_tz
            continue
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", line) and len(line.split()) == 1:
            continue

        cron_expr = ""
        cmd_part = ""
        first_tok = line.split()[0].lower()
        if first_tok in macro_map:
            cron_expr = macro_map[first_tok]
            cmd_part = line[len(first_tok) :].strip()
        elif first_tok == "@reboot":
            cron_expr = "run_at_load"
            cmd_part = line[len("@reboot") :].strip()
        else:
            parts = line.split(None, 5)
            if len(parts) >= 6:
                cron_expr = " ".join(parts[:5])
                cmd_part = parts[5].strip()
        if not cron_expr or not cmd_part:
            continue
        slug = re.sub(r"[^a-zA-Z0-9._-]+", "-", Path(cmd_part.split()[0]).stem).strip("-") or "cron"
        job_id = f"crontab.{idx}.{slug}"
        records.append(
            classify_automation_job(
                job_id=job_id,
                source="local_crontab",
                schedule_raw=cron_expr,
                timezone_name=active_tz,
                command_or_prompt=cmd_part,
                enabled_on_mac=True,
                project_id="",
                source_path="crontab",
            )
        )

    return records


class DatacenterIpFirewall:
    """
    Hard Fail-Closed Datacenter-IP & ASN Firewall (`Law #9`).
    Personal social/messaging/marketplace browser sessions MUST NEVER execute directly from a
    Contabo, Hetzner, Netcup, DigitalOcean, AWS, GCP, OVH, or commercial-VPN datacenter IP.
    Applies identical non-datacenter IP + ASN + ISP/Org verification to both:
    - `chrome_proxy_forwarder.py` (`http://127.0.0.1:19223/__proxy_health__`), AND
    - Optional Mac residential reverse tunnel (`RESIDENTIAL_TUNNEL_HEALTH_URL`).
    Fails closed (`0` retries) whenever residential egress is unreachable, lacks ASN/Org metadata,
    matches `hostPublicIp` / `hostPublicAsn`, or matches any datacenter/hosting/VPN ASN or keyword.
    """

    def __init__(
        self,
        proxy_health_url: str = "http://127.0.0.1:19223/__proxy_health__",
        residential_tunnel_health_url: str = "",
        timeout_sec: float = 4.0,
    ) -> None:
        self.proxy_health_url = (proxy_health_url or "").strip()
        self.residential_tunnel_health_url = (
            residential_tunnel_health_url or os.environ.get("RESIDENTIAL_TUNNEL_HEALTH_URL") or ""
        ).strip()
        self.timeout_sec = timeout_sec

    def _verify_single_health_endpoint(self, url: str, label: str) -> Tuple[bool, str, Dict[str, Any]]:
        if not url:
            return (False, f"{label} URL not configured", {})
        req = urllib.request.Request(url, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_sec) as resp:
                if resp.status != 200:
                    return (False, f"{label} returned HTTP {resp.status}", {})
                data = json.loads(resp.read().decode("utf-8"))
                if not isinstance(data, dict):
                    return (False, f"{label} returned non-object JSON", {})
        except Exception as exc:
            return (False, f"{label} unreachable ({exc})", {})

        if not data.get("proxyConfigured"):
            return (False, f"{label}: proxyConfigured is False", data)
        if not data.get("upstreamHealthy"):
            return (False, f"{label}: upstreamHealthy is False ({data.get('lastError')})", data)
        if data.get("isDatacenterExit") is True:
            return (False, f"{label}: flagged datacenter exit ({data.get('lastError')})", data)
        if not data.get("exitIpVerifiedNonDatacenter"):
            return (False, f"{label}: exitIpVerifiedNonDatacenter is False ({data.get('lastError')})", data)

        host_ip = str(data.get("hostPublicIp") or "").strip()
        exit_ip = str(data.get("upstreamExitIp") or "").strip()
        host_asn = normalize_asn(str(data.get("hostPublicAsn") or ""))
        exit_asn = normalize_asn(str(data.get("upstreamAsn") or ""))
        exit_org = str(data.get("upstreamOrg") or "").strip()

        if not is_valid_global_ip(host_ip):
            return (False, f"{label}: hostPublicIp '{host_ip}' missing or non-global (fail-closed)", data)
        if not is_valid_global_ip(exit_ip):
            return (False, f"{label}: upstreamExitIp '{exit_ip}' missing or non-global (fail-closed)", data)
        if exit_ip == host_ip:
            return (False, f"{label}: upstreamExitIp ({exit_ip}) equals host datacenter IP", data)
        if not exit_asn or not exit_org:
            return (False, f"{label}: missing upstreamAsn/upstreamOrg metadata (fail-closed)", data)
        if host_asn and exit_asn == host_asn:
            return (False, f"{label}: upstreamAsn ({exit_asn}) equals host datacenter ASN", data)

        is_dc, dc_reason = is_datacenter_asn_or_org(exit_asn, exit_org)
        if is_dc:
            return (False, f"{label}: datacenter/VPN ASN blocked ({dc_reason})", data)

        return (True, f"{label}: verified residential ISP {exit_ip} ({exit_asn} {exit_org})", data)

    def verify_residential_egress(self) -> Tuple[bool, str, Dict[str, Any]]:
        """Verify residential proxy or verified Mac residential tunnel (0 retries, strict ASN check on both)."""
        ok_p, reason_p, data_p = self._verify_single_health_endpoint(self.proxy_health_url, "chrome_proxy_forwarder")
        if ok_p:
            return (True, reason_p, data_p)

        if self.residential_tunnel_health_url:
            ok_t, reason_t, data_t = self._verify_single_health_endpoint(
                self.residential_tunnel_health_url, "mac_residential_tunnel"
            )
            if ok_t:
                return (True, reason_t, data_t)
            return (False, f"{reason_p}; {reason_t}", data_t or data_p)

        return (False, reason_p, data_p)


class LeaderFenceManager:
    """
    Atomic Single-Leader Lease Fence (`cron_leader_fence.json`).
    Guarantees monotonic `epoch` transitions under `fcntl.flock` so MacBook and Cloud VPS
    never execute duplicating schedules concurrently.
    """

    def __init__(self, fence_path: Path) -> None:
        self.fence_path = fence_path
        self.lock_path = fence_path.parent / ".cron_leader_fence.lock"

    def read_fence(self) -> Optional[Dict[str, Any]]:
        if not self.fence_path.is_file():
            return None
        try:
            obj = json.loads(self.fence_path.read_text(encoding="utf-8"))
            return obj if isinstance(obj, dict) else None
        except Exception:
            return None

    def write_fence_atomic(
        self,
        active_runner: str,
        host_id: Optional[str] = None,
        cloud_host: str = "",
        lease_token: Optional[str] = None,
        explicit_epoch: Optional[int] = None,
        extra: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        self.fence_path.parent.mkdir(parents=True, exist_ok=True)
        lock_fd = os.open(str(self.lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            prev = self.read_fence() or {}
            prev_epoch = int(prev.get("epoch") or 0)
            next_epoch = int(explicit_epoch) if explicit_epoch is not None else (prev_epoch + 1)
            tok = lease_token if lease_token is not None else f"lease_{secrets.token_hex(16)}"
            payload: Dict[str, Any] = {
                "schema_version": 1,
                "active_runner": active_runner.strip().lower(),
                "lease_token": tok,
                "epoch": next_epoch,
                "updated_at": utc_now_iso(),
                "host_id": host_id or socket.gethostname(),
                "cloud_host": cloud_host or str(prev.get("cloud_host") or ""),
            }
            if extra:
                payload.update(extra)

            tmp_path = self.fence_path.parent / f".cron_leader_fence.{os.getpid()}.tmp"
            raw = (json.dumps(payload, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
            fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                os.write(fd, raw)
                os.fsync(fd)
            finally:
                os.close(fd)
            os.replace(str(tmp_path), str(self.fence_path))
            return payload
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except Exception:
                pass
            os.close(lock_fd)


def stage_cloud_crontab(
    inventory: Sequence[AutomationJobRecord],
    mac_home: str = "",
    linux_home: str = "/home/agy",
    cloud_state_dir: str = "/var/lib/antigravity-cloud",
    enable_residential_social: bool = False,
) -> Dict[str, Any]:
    """
    Synthesize collision-free, non-round organic Linux `crontab` + sidecar schedule map.
    - Never emits `:00`, `:15`, `:30`, `:45` minute triggers or `1800s` round intervals (Global Rule 1 & Law #5).
    - Wraps every cron command in `unified_cron_cutover.py run-guarded` enforcing single-leader lease fence,
      per-job `fcntl.flock`, non-round second jitter, bounded timeout (`0` retries), and (for `residential_ip_guarded`)
      hard Datacenter-IP/ASN Firewall + all 7 circuit-breaker guard checks + `SocialWaveMutex`.
    - Scrubs legacy `--notify-telegram` flags to `--notify-lifelog` (Global Rule 10).
    """
    src_home = (mac_home or str(Path.home())).rstrip("/")
    dst_home = linux_home.rstrip("/")
    cutover_script = f"{dst_home}/Projects/antigravity-remote/cloud-hetzner/unified_cron_cutover.py"
    fence_file = f"{dst_home}/.gemini/config/cron_leader_fence.json"

    used_slots: Set[Tuple[str, int]] = set()
    lines: List[str] = [
        "# ==============================================================================",
        "# Antigravity Unified 24/7 Cloud Crontab (Managed by unified_cron_cutover.py)",
        "# Single-Leader Lease Guard + Organic Non-Round Jitter + Datacenter-IP Firewall",
        "# ==============================================================================",
        "SHELL=/bin/bash",
        f"PATH={dst_home}/.local/bin:/usr/local/bin:/usr/bin:/bin",
        "CRON_TZ=Asia/Ho_Chi_Minh",
        f"AGY_CRON_LEADER_FENCE_PATH={fence_file}",
        f"AGY_CRON_RUNNER_ROLE=cloud",
        "",
    ]

    staged_entries: List[Dict[str, Any]] = []
    sidecar_schedule_overrides: Dict[str, Dict[str, Any]] = {}

    def _rewrite_linux_cmd(cmd: str) -> str:
        s = scrub_legacy_telegram_flags(cmd)
        s = s.replace(f"{src_home}/.local/bin/node", "/usr/bin/node")
        s = s.replace("/opt/homebrew/bin/node", "/usr/bin/node")
        s = s.replace(src_home, dst_home)
        return s

    for rec in inventory:
        if rec.tier == TIER_MAC_HARDWARE_LOCAL:
            continue
        if rec.source == "antigravity_automation_project" or rec.schedule_raw in ("none", "manual", "run_at_load"):
            continue
        # `day-copilot` runs as `day-copilot-cloud.service` under systemd; record systemd delegation
        if rec.job_id == "com.solotounicorn.day-copilot" or rec.schedule_raw == "keepalive":
            if rec.tier == TIER_CLOUD_CRON_SAFE:
                lines.append(f"# [SYSTEMD_MANAGED] {rec.job_id} -> day-copilot-cloud.service (24/7 daemon)")
            else:
                lines.append(f"# [RESIDENTIAL_GUARDED_DAEMON] {rec.job_id} (requires residential proxy + VNC)")
            continue

        # Convert LaunchAgent `interval:<N>s` into organic non-round cron expression
        raw_cron_list: List[str] = []
        if rec.schedule_raw.startswith("interval:"):
            sec = int(rec.schedule_raw.split(":", 1)[1].rstrip("s"))
            if sec <= 900:
                raw_cron_list = ["*/15 * * * *"]
            elif sec <= 1800:
                raw_cron_list = ["*/30 * * * *"]
            else:
                hrs = max(1, round(sec / 3600))
                raw_cron_list = [f"0 */{hrs} * * *"]
        elif " ; " in rec.schedule_raw:
            raw_cron_list = [c.strip() for c in rec.schedule_raw.split(" ; ") if c.strip()]
        else:
            raw_cron_list = [rec.schedule_raw]

        for sub_idx, base_cron in enumerate(raw_cron_list):
            slot_id = rec.job_id if sub_idx == 0 else f"{rec.job_id}#{sub_idx + 1}"
            organic_cron, jitter_sec = normalize_cron_organic_jitter(slot_id, base_cron, used_slots)

            if rec.source == "antigravity_sidecar":
                sidecar_schedule_overrides[rec.job_id] = {
                    "original_cron": base_cron,
                    "organic_cron": organic_cron,
                    "jitter_sec": jitter_sec,
                    "tier": rec.tier,
                    "enabled_on_mac": rec.enabled_on_mac,
                }
                # Scheduled Antigravity sidecars are dispatched by `agy-sidecar-scheduler.service`;
                # also emit an explicit reference/optional cron trigger comment so crontab + scheduler never double-fire!
                lines.append(
                    f"# [SIDECAR:{rec.tier}] {rec.job_id} -> agy-sidecar-scheduler.service "
                    f"(CRON_TZ={rec.timezone_name} {organic_cron} +{jitter_sec}s, mac_enabled={rec.enabled_on_mac})"
                )
                staged_entries.append(
                    {
                        "job_id": rec.job_id,
                        "source": rec.source,
                        "tier": rec.tier,
                        "dispatcher": "agy-sidecar-scheduler.service",
                        "original_schedule": base_cron,
                        "organic_cron": organic_cron,
                        "jitter_sec": jitter_sec,
                        "active_in_cloud": bool(
                            rec.enabled_on_mac
                            and (rec.tier == TIER_CLOUD_CRON_SAFE or enable_residential_social)
                        ),
                    }
                )
                continue

            linux_cmd = _rewrite_linux_cmd(rec.command_or_prompt)
            guarded_line = (
                f"{organic_cron} /usr/bin/python3 {cutover_script} run-guarded "
                f"--job-id {rec.job_id} --tier {rec.tier} --runner-role cloud "
                f"--fence-file {fence_file} --jitter-sec {jitter_sec} -- {linux_cmd}"
            )
            is_active_line = bool(
                rec.enabled_on_mac and (rec.tier == TIER_CLOUD_CRON_SAFE or enable_residential_social)
            )
            if is_active_line:
                lines.append(f"# [{rec.tier}] {rec.job_id} (shifted from '{base_cron}' -> '{organic_cron}' +{jitter_sec}s)")
                lines.append(guarded_line)
            else:
                reason_tag = (
                    "DISABLED_UNTIL_RESIDENTIAL_PROXY_AND_VNC"
                    if rec.tier == TIER_RESIDENTIAL_IP_GUARDED
                    else "DISABLED_ON_SOURCE"
                )
                lines.append(f"# [{rec.tier}:{reason_tag}] {rec.job_id} (shifted '{base_cron}' -> '{organic_cron}' +{jitter_sec}s)")
                lines.append(f"# {guarded_line}")

            staged_entries.append(
                {
                    "job_id": rec.job_id,
                    "source": rec.source,
                    "tier": rec.tier,
                    "dispatcher": "cloud_crontab",
                    "original_schedule": base_cron,
                    "organic_cron": organic_cron,
                    "jitter_sec": jitter_sec,
                    "active_in_cloud": is_active_line,
                    "command": linux_cmd,
                }
            )

    # Also stage `personal-cfo` organic cron-sync if not yet in Mac LaunchAgents so finance ledger runs 24/7 on Cloud
    if not any("cfo_cli.py" in str(e.get("command", "")) or "personal-cfo" in e["job_id"] for e in staged_entries):
        cfo_cron, cfo_jitter = normalize_cron_organic_jitter("personal-cfo-cron-sync", "0 */6 * * *", used_slots)
        cfo_cmd = (
            f"test -f {dst_home}/Projects/personal-cfo/cfo_cli.py && "
            f"{dst_home}/Projects/personal-cfo/.venv/bin/python {dst_home}/Projects/personal-cfo/cfo_cli.py cron-sync"
        )
        lines.append(f"# [{TIER_CLOUD_CRON_SAFE}] personal-cfo-cron-sync (organic '{cfo_cron}' +{cfo_jitter}s)")
        lines.append(
            f"{cfo_cron} /usr/bin/python3 {cutover_script} run-guarded "
            f"--job-id personal-cfo-cron-sync --tier {TIER_CLOUD_CRON_SAFE} --runner-role cloud "
            f"--fence-file {fence_file} --jitter-sec {cfo_jitter} -- /bin/bash -lc \"{cfo_cmd}\""
        )
        staged_entries.append(
            {
                "job_id": "personal-cfo-cron-sync",
                "source": "cloud_native_cron",
                "tier": TIER_CLOUD_CRON_SAFE,
                "dispatcher": "cloud_crontab",
                "original_schedule": "0 */6 * * *",
                "organic_cron": cfo_cron,
                "jitter_sec": cfo_jitter,
                "active_in_cloud": True,
                "command": cfo_cmd,
            }
        )

    crontab_body = "\n".join(lines) + "\n"
    return {
        "crontab_text": crontab_body,
        "staged_entries": staged_entries,
        "sidecar_schedule_overrides": sidecar_schedule_overrides,
    }


def verify_no_overlap(
    inventory: Sequence[AutomationJobRecord],
    local_fence_path: Path,
    remote_fence: Optional[Dict[str, Any]] = None,
    staged_crontab_entries: Optional[Sequence[Dict[str, Any]]] = None,
    proxy_health: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """
    Audit single-leader invariants, dual-host overlap, round-schedule compliance, and residential firewall safety.
    Returns `{"ok": bool, "active_runner": str, "violations": [...], "warnings": [...]}`.
    """
    violations: List[str] = []
    warnings: List[str] = []

    local_fence = LeaderFenceManager(local_fence_path).read_fence()
    if local_fence_path.exists() and local_fence is None:
        violations.append(f"Corrupt or unreadable local leader fence file: {local_fence_path}")

    local_runner = str((local_fence or {}).get("active_runner") or "mac").strip().lower()
    residential_cutover = bool((local_fence or {}).get("residential_social_cutover") is True)
    if local_fence is not None and not str(local_fence.get("lease_token") or "").strip():
        violations.append("Local leader fence has empty lease_token")

    # 1. Cross-host fence consistency check
    if remote_fence is not None:
        remote_runner = str(remote_fence.get("active_runner") or "").strip().lower()
        remote_tok = str(remote_fence.get("lease_token") or "").strip()
        remote_res_cutover = bool(remote_fence.get("residential_social_cutover") is True)
        if not remote_tok:
            violations.append("Remote cloud leader fence has empty lease_token")
        if local_runner == "mac" and remote_runner == "cloud":
            violations.append(
                "SPLIT-BRAIN OVERLAP: Mac fence has active_runner='mac' while Cloud fence has active_runner='cloud'!"
            )
        if local_runner == "cloud" and remote_runner == "cloud":
            local_tok = str((local_fence or {}).get("lease_token") or "").strip()
            if local_tok and remote_tok and local_tok != remote_tok:
                violations.append("Lease token mismatch between Mac and Cloud leader fences")
            if remote_res_cutover != residential_cutover:
                violations.append(
                    f"SPLIT-BRAIN SOCIAL PLANE: Mac residential_social_cutover={residential_cutover} vs Cloud={remote_res_cutover}"
                )

    # 2. When `active_runner == "cloud"`, verify zero Mac overlap for every cut-over plane (`cloud_cron_safe` always,
    #    plus `residential_ip_guarded` whenever `residential_social_cutover == True`)
    if local_runner == "cloud":
        still_active_on_mac = [
            r.job_id
            for r in inventory
            if r.enabled_on_mac
            and r.pause_on_mac_cutover
            and (r.tier == TIER_CLOUD_CRON_SAFE or residential_cutover)
        ]
        if still_active_on_mac:
            violations.append(
                f"DUAL-HOST OVERLAP: active_runner='cloud' (residential_social_cutover={residential_cutover}) "
                f"while Mac jobs remain enabled: {', '.join(still_active_on_mac)}"
            )

    # 3. Audit staged cloud schedules for banned round intervals & unverified residential social activation
    for entry in staged_crontab_entries or []:
        oc = str(entry.get("organic_cron") or "")
        jsec = int(entry.get("jitter_sec") or 0)
        if has_round_interval_or_cron(oc):
            violations.append(f"Round cron expression detected in staged cloud crontab for {entry.get('job_id')}: {oc}")
        if jsec in (0, 30) or jsec % 30 == 0:
            violations.append(f"Round jitter_sec ({jsec}s) detected for {entry.get('job_id')}")
        if entry.get("tier") == TIER_RESIDENTIAL_IP_GUARDED and entry.get("active_in_cloud"):
            if not proxy_health or not proxy_health.get("exitIpVerifiedNonDatacenter"):
                violations.append(
                    f"DATACENTER-IP BAN RISK: residential_ip_guarded job '{entry.get('job_id')}' active in cloud without verified residential proxy!"
                )

    # 4. Informational pre-cutover warnings on raw Mac inventory (legacy `:00`/`:30` or `--notify-telegram`)
    for r in inventory:
        if r.enabled_on_mac and r.tier != TIER_MAC_HARDWARE_LOCAL:
            if r.has_round_schedule:
                warnings.append(
                    f"Mac source schedule '{r.job_id}' ({r.schedule_raw}) uses round boundary (auto-jittered on cloud stage)"
                )
            if r.has_legacy_telegram_flag:
                warnings.append(
                    f"Mac source job '{r.job_id}' carries legacy --notify-telegram flag (auto-scrubbed to --notify-lifelog on cloud stage)"
                )

    return {
        "ok": len(violations) == 0,
        "active_runner": local_runner,
        "residential_social_cutover": residential_cutover,
        "local_fence_exists": local_fence is not None,
        "epoch": int((local_fence or {}).get("epoch") or 0),
        "violations": violations,
        "warnings": warnings,
    }


def _verify_proxy_health_dict(data: Dict[str, Any], label: str = "cloud_proxy_health") -> Tuple[bool, str]:
    if not isinstance(data, dict):
        return (False, f"{label}: non-object JSON")
    if not data.get("proxyConfigured"):
        return (False, f"{label}: proxyConfigured is False")
    if not data.get("upstreamHealthy"):
        return (False, f"{label}: upstreamHealthy is False ({data.get('lastError')})")
    if data.get("isDatacenterExit") is True:
        return (False, f"{label}: flagged datacenter exit ({data.get('lastError')})")
    if not data.get("exitIpVerifiedNonDatacenter"):
        return (False, f"{label}: exitIpVerifiedNonDatacenter is False ({data.get('lastError')})")

    host_ip = str(data.get("hostPublicIp") or "").strip()
    exit_ip = str(data.get("upstreamExitIp") or "").strip()
    host_asn = normalize_asn(str(data.get("hostPublicAsn") or ""))
    exit_asn = normalize_asn(str(data.get("upstreamAsn") or ""))
    exit_org = str(data.get("upstreamOrg") or "").strip()

    if not is_valid_global_ip(host_ip):
        return (False, f"{label}: hostPublicIp '{host_ip}' missing or non-global (fail-closed)")
    if not is_valid_global_ip(exit_ip):
        return (False, f"{label}: upstreamExitIp '{exit_ip}' missing or non-global (fail-closed)")
    if exit_ip == host_ip:
        return (False, f"{label}: upstreamExitIp ({exit_ip}) equals host datacenter IP")
    if not exit_asn or not exit_org:
        return (False, f"{label}: missing upstreamAsn/upstreamOrg metadata (fail-closed)")
    if host_asn and exit_asn == host_asn:
        return (False, f"{label}: upstreamAsn ({exit_asn}) equals host datacenter ASN")

    is_dc, dc_reason = is_datacenter_asn_or_org(exit_asn, exit_org)
    if is_dc:
        return (False, f"{label}: datacenter/VPN ASN blocked ({dc_reason})")
    return (True, f"{label}: verified residential ISP {exit_ip} ({exit_asn} {exit_org})")


def _default_ssh_probe_cloud_proxy_ready(cloud_host: str, ssh_key: str = "") -> Tuple[bool, str]:
    """Verify remote Cloud `/__proxy_health__` has a verified non-datacenter residential ISP exit BEFORE cutting over social jobs."""
    if not cloud_host:
        return (False, "No --cloud-host specified for residential proxy pre-flight")
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new"]
    if ssh_key:
        cmd.extend(["-i", ssh_key])
    cmd.extend([cloud_host, "curl -fsSL --max-time 5 http://127.0.0.1:19223/__proxy_health__"])
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=14.0)
        if proc.returncode != 0:
            return (False, f"Remote /__proxy_health__ check failed ({proc.stderr.strip() or proc.returncode})")
        data = json.loads(proc.stdout)
        return _verify_proxy_health_dict(data, label="remote_cloud_proxy_health")
    except Exception as exc:
        return (False, f"Remote /__proxy_health__ invalid or unreachable ({exc})")


def _default_ssh_probe_cloud_ready(cloud_host: str, ssh_key: str = "") -> Tuple[bool, str]:
    """Verify remote Cloud SSH + `http://127.0.0.1:17389/api/ping` BEFORE disabling any Mac automations."""
    if not cloud_host:
        return (False, "No --cloud-host specified (refusing to disable live Mac automations without reachable cloud target)")
    cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new"]
    if ssh_key:
        cmd.extend(["-i", ssh_key])
    cmd.extend([cloud_host, "curl -fsSL --max-time 5 http://127.0.0.1:17389/api/ping"])
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=14.0)
        if proc.returncode != 0:
            return (False, f"Cloud bridge ping failed over SSH ({proc.stderr.strip() or proc.returncode})")
        if "ok" not in proc.stdout.lower() and "pong" not in proc.stdout.lower() and not proc.stdout.strip():
            return (False, "Cloud bridge /api/ping returned empty response")
        return (True, f"Cloud bridge healthy at {cloud_host}")
    except Exception as exc:
        return (False, f"Cloud host unreachable ({exc})")


def _default_push_remote_cloud_state(
    cloud_host: str,
    ssh_key: str,
    fence_payload: Dict[str, Any],
    crontab_text: Optional[str],
    projects_root: Path,
    remote_home: str = "/home/agy",
) -> Tuple[bool, str]:
    """Sync 6 required guard JSONs, optional staged crontab, and atomic `cron_leader_fence.json` to Cloud."""
    ssh_base = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new"]
    if ssh_key:
        ssh_base.extend(["-i", ssh_key])

    # 1. Sync circuit-breaker guard files first so Cloud has up-to-date `automationBlocked` states (`Defect 4A`)
    auditor = CircuitBreakerAuditor(projects_root)
    for _key, local_guard in auditor._guard_file_map().items():
        if not local_guard.is_file():
            continue
        rel = local_guard.relative_to(projects_root)
        remote_guard = f"{remote_home}/Projects/{rel.as_posix()}"
        remote_parent = str(Path(remote_guard).parent.as_posix())
        sync_script = (
            f"mkdir -p '{remote_parent}' && cat > '{remote_guard}.tmp' && mv '{remote_guard}.tmp' '{remote_guard}'"
        )
        p = subprocess.run(
            [*ssh_base, cloud_host, sync_script],
            input=local_guard.read_text(encoding="utf-8"),
            capture_output=True,
            text=True,
            timeout=12.0,
        )
        if p.returncode != 0:
            return (False, f"Failed syncing guard file {rel}: {p.stderr.strip()}")

    # 2. Install staged cloud crontab if provided
    if crontab_text is not None:
        p_cron = subprocess.run(
            [*ssh_base, cloud_host, f"mkdir -p '{remote_home}/.gemini/config' && tee '{remote_home}/.gemini/config/cloud_unified.cron' >/dev/null && crontab -"],
            input=crontab_text,
            capture_output=True,
            text=True,
            timeout=12.0,
        )
        if p_cron.returncode != 0:
            return (False, f"Failed installing remote cloud crontab: {p_cron.stderr.strip()}")

    # 3. Atomically write remote `cron_leader_fence.json` LAST (`Defect 5B`)
    fence_json = json.dumps(fence_payload, indent=2, ensure_ascii=False) + "\n"
    remote_fence = f"{remote_home}/.gemini/config/cron_leader_fence.json"
    p_fence = subprocess.run(
        [
            *ssh_base,
            cloud_host,
            f"mkdir -p '{remote_home}/.gemini/config' && umask 077 && cat > '{remote_fence}.tmp' && mv '{remote_fence}.tmp' '{remote_fence}'",
        ],
        input=fence_json,
        capture_output=True,
        text=True,
        timeout=12.0,
    )
    if p_fence.returncode != 0:
        return (False, f"Failed promoting remote cron_leader_fence.json: {p_fence.stderr.strip()}")
    return (True, "Synced guard files, crontab, and leader fence to cloud")


def cutover_to_cloud(
    gemini_config_dir: Path,
    projects_root: Path,
    launch_agents_dir: Path,
    pause_desktop: bool = True,
    apply_changes: bool = False,
    cloud_host: str = "",
    ssh_key: str = "",
    enable_residential_social: bool = False,
    include_social_launchagents: bool = False,
    cloud_probe_fn: Optional[Callable[[str, str], Tuple[bool, str]]] = None,
    cloud_proxy_probe_fn: Optional[Callable[[str, str], Tuple[bool, str]]] = None,
    remote_push_fn: Optional[Callable[[str, str, Dict[str, Any], Optional[str], Path], Tuple[bool, str]]] = None,
    launchctl_runner: Optional[Callable[[List[str]], int]] = None,
    crontab_getter: Optional[Callable[[], str]] = None,
    crontab_setter: Optional[Callable[[str], None]] = None,
    notifier: Optional[LifelogNotifier] = None,
) -> Dict[str, Any]:
    """
    Zero-Overlap Cutover State Machine (`Defect 4A` & `Defect 5B`):
    - Without `apply_changes=True`: 100% read-only dry-run returning exact planned actions (`0` mutations).
    - With `apply_changes=True`:
      1. Verify all 6 required circuit-breaker guard JSONs exist locally (`CircuitBreakerAuditor.audit_all_guards_present`).
      2. Verify remote Cloud SSH + `/api/ping` reachable BEFORE touching Mac automations (`0` dropped runs while VPS boots!).
      3. Save timestamped `cutover_backup_manifest.json` snapshot.
      4. Fence Mac FIRST (`active_runner = "fenced_transition"`).
      5. Pause Mac Antigravity Desktop sidecars (`config.json` + move `sidecars/<id>` -> `sidecars_disabled/<id>`),
         unload duplicating Mac `LaunchAgents`, and comment migrated Mac `crontab` lines.
      6. Verify local zero-overlap (`0` active duplicating Mac jobs).
      7. Sync guard JSONs + staged cloud crontab + promote Cloud & local `cron_leader_fence.json` to `active_runner = "cloud"`.
      8. Send 1 concise plain-text notification to `Lifelog` (`0` `@myxaaibot` pings).
    """
    raw_mac_cron = crontab_getter() if crontab_getter is not None else _read_local_crontab()
    inventory = discover_full_inventory(
        gemini_config_dir=gemini_config_dir,
        launch_agents_dir=launch_agents_dir,
        crontab_text=raw_mac_cron,
        bridge_url="" if crontab_getter is not None else "http://127.0.0.1:17389",
    )
    staged = stage_cloud_crontab(
        inventory=inventory,
        mac_home=str(Path.home()),
        enable_residential_social=enable_residential_social,
    )

    sidecars_to_pause = [
        r for r in inventory
        if r.source == "antigravity_sidecar"
        and r.enabled_on_mac
        and r.pause_on_mac_cutover
        and (r.tier == TIER_CLOUD_CRON_SAFE or include_social_launchagents or enable_residential_social)
    ]
    launchagents_to_pause = [
        r for r in inventory
        if r.source == "macos_launchagent"
        and r.enabled_on_mac
        and r.pause_on_mac_cutover
        and (r.tier == TIER_CLOUD_CRON_SAFE or include_social_launchagents or enable_residential_social)
    ]
    crons_to_pause = [
        r for r in inventory
        if r.source == "local_crontab"
        and r.enabled_on_mac
        and r.pause_on_mac_cutover
        and (r.tier == TIER_CLOUD_CRON_SAFE or include_social_launchagents or enable_residential_social)
    ]

    plan_summary = {
        "apply": apply_changes,
        "pause_desktop": pause_desktop,
        "cloud_host": cloud_host,
        "sidecars_to_pause": [r.job_id for r in sidecars_to_pause],
        "launchagents_to_pause": [r.job_id for r in launchagents_to_pause],
        "crons_to_pause": [r.job_id for r in crons_to_pause],
        "staged_cloud_jobs": len(staged["staged_entries"]),
    }

    if not apply_changes:
        return {
            "ok": True,
            "mode": "dry_run",
            "message": "Dry-run preview complete (pass --apply once cloud server is reachable to execute cutover).",
            "plan": plan_summary,
            "staged_crontab": staged["crontab_text"],
        }

    # Step 1: Audit all 6 required baseline guard JSONs before cutover (`Defect 4A`)
    auditor = CircuitBreakerAuditor(projects_root)
    guards_ok, guard_issues = auditor.audit_all_guards_present()
    if not guards_ok:
        return {
            "ok": False,
            "mode": "aborted_pre_cutover_guards",
            "error": "Circuit-breaker guard audit failed (0 Mac changes made)",
            "guard_issues": guard_issues,
        }

    # Step 2: Verify Cloud reachability (AND verified residential proxy health if social plane is cutting over)
    # BEFORE disabling a single Mac schedule!
    probe = cloud_probe_fn or _default_ssh_probe_cloud_ready
    cloud_ok, cloud_msg = probe(cloud_host, ssh_key)
    if not cloud_ok:
        return {
            "ok": False,
            "mode": "aborted_cloud_unreachable",
            "error": f"Cloud pre-flight failed (0 Mac automations touched): {cloud_msg}",
            "plan": plan_summary,
        }

    residential_plane_cutover = bool(enable_residential_social or include_social_launchagents)
    if residential_plane_cutover:
        proxy_probe = cloud_proxy_probe_fn or _default_ssh_probe_cloud_proxy_ready
        proxy_ok, proxy_msg = proxy_probe(cloud_host, ssh_key)
        if not proxy_ok:
            return {
                "ok": False,
                "mode": "aborted_residential_proxy_unverified",
                "error": f"Refusing social cutover without verified residential proxy on cloud (0 Mac changes): {proxy_msg}",
                "plan": plan_summary,
            }

    # Step 3: Write atomic backup manifest
    manifest_id = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "_" + secrets.token_hex(3)
    backup_dir = gemini_config_dir / "cutover_backups" / manifest_id
    paused_la_dir = backup_dir / "paused_launchagents"
    paused_la_dir.mkdir(parents=True, exist_ok=True)

    fence_path = gemini_config_dir / "cron_leader_fence.json"
    fence_mgr = LeaderFenceManager(fence_path)
    prev_fence = fence_mgr.read_fence()

    cfg_path = gemini_config_dir / "config.json"
    raw_cfg_text = cfg_path.read_text(encoding="utf-8") if cfg_path.is_file() else ""
    if raw_cfg_text:
        (backup_dir / "config.json.bak").write_text(raw_cfg_text, encoding="utf-8")

    manifest: Dict[str, Any] = {
        "manifest_id": manifest_id,
        "created_at": utc_now_iso(),
        "cloud_host": cloud_host,
        "previous_fence": prev_fence,
        "previous_crontab": raw_mac_cron,
        "had_config_json": bool(raw_cfg_text),
        "paused_sidecars": [],
        "paused_launchagents": [],
        "paused_crons": [r.job_id for r in crons_to_pause],
    }

    # Step 4: Fence Mac FIRST (`fenced_transition`) so Mac triggers pause immediately (`Defect 5B`)
    transition_fence = fence_mgr.write_fence_atomic(
        active_runner="fenced_transition",
        cloud_host=cloud_host,
    )

    # Step 5: Pause Mac Desktop sidecars, duplicating LaunchAgents, and local crontab
    if pause_desktop:
        # 5a. Update `config.json` + move active migrated `sidecars/<id>` -> `sidecars_disabled/<id>`
        cfg_obj: Dict[str, Any] = json.loads(raw_cfg_text) if raw_cfg_text else {}
        sc_map = cfg_obj.setdefault("sidecars", {})
        disabled_root = gemini_config_dir / "sidecars_disabled"
        disabled_root.mkdir(parents=True, exist_ok=True)

        for rec in sidecars_to_pause:
            prev_enabled = True
            if isinstance(sc_map.get(rec.job_id), dict):
                prev_enabled = sc_map[rec.job_id].get("enabled", True) is not False
                sc_map[rec.job_id]["enabled"] = False
            else:
                sc_map[rec.job_id] = {"enabled": False, "projectId": rec.project_id}

            src_sc_dir = gemini_config_dir / "sidecars" / rec.job_id
            dst_sc_dir = disabled_root / rec.job_id
            moved_dir = False
            if src_sc_dir.is_dir():
                if dst_sc_dir.exists():
                    shutil.rmtree(dst_sc_dir)
                shutil.move(str(src_sc_dir), str(dst_sc_dir))
                moved_dir = True

            manifest["paused_sidecars"].append(
                {
                    "sidecar_id": rec.job_id,
                    "previous_config_enabled": prev_enabled,
                    "moved_to_sidecars_disabled": moved_dir,
                }
            )

        if raw_cfg_text or sidecars_to_pause:
            cfg_path.write_text(json.dumps(cfg_obj, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

        # 5b. Unload (`bootout`) & move duplicating LaunchAgents into `paused_la_dir`
        run_lctl = launchctl_runner or (
            lambda cmd: subprocess.run(cmd, capture_output=True).returncode if sys.platform == "darwin" else 0
        )
        uid_str = str(os.getuid())
        for rec in launchagents_to_pause:
            plist_p = Path(rec.source_path)
            if not plist_p.is_file():
                continue
            run_lctl(["launchctl", "bootout", f"gui/{uid_str}", str(plist_p)])
            dst_plist = paused_la_dir / plist_p.name
            shutil.move(str(plist_p), str(dst_plist))
            manifest["paused_launchagents"].append(
                {
                    "label": rec.job_id,
                    "original_plist_path": str(plist_p),
                    "backup_plist_path": str(dst_plist),
                }
            )

        # 5c. Comment migrated lines in Mac `crontab`
        if crons_to_pause and raw_mac_cron.strip():
            paused_cmds = {r.command_or_prompt for r in crons_to_pause}
            new_cron_lines: List[str] = []
            for ln in raw_mac_cron.splitlines():
                s = ln.strip()
                if s and not s.startswith("#") and any(cmd in s for cmd in paused_cmds):
                    new_cron_lines.append(f"# [PAUSED_BY_CLOUD_CUTOVER:{manifest_id}] {ln}")
                else:
                    new_cron_lines.append(ln)
            updated_cron = "\n".join(new_cron_lines) + "\n"
            if crontab_setter is not None:
                crontab_setter(updated_cron)
            else:
                subprocess.run(["crontab", "-"], input=updated_cron, text=True, check=False)

    manifest_path = backup_dir / "cutover_backup_manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    latest_link = gemini_config_dir / "cutover_backups" / "latest_manifest.json"
    shutil.copy2(manifest_path, latest_link)

    # Step 6: Verify paused Mac schedules before promoting Cloud
    post_mac_cron = crontab_getter() if crontab_getter is not None else _read_local_crontab()
    post_inv = discover_full_inventory(
        gemini_config_dir=gemini_config_dir,
        launch_agents_dir=launch_agents_dir,
        crontab_text=post_mac_cron,
        bridge_url="" if crontab_getter is not None else "http://127.0.0.1:17389",
    )
    paused_ids = {r.job_id for r in [*sidecars_to_pause, *launchagents_to_pause, *crons_to_pause]}
    still_live = [r.job_id for r in post_inv if r.job_id in paused_ids and r.enabled_on_mac]
    if still_live:
        return {
            "ok": False,
            "mode": "aborted_mac_pause_incomplete",
            "error": f"Failed to pause Mac schedules before cloud promotion: {still_live}",
            "manifest_path": str(manifest_path),
        }

    # Step 7: Build final `active_runner = "cloud"` fence & push to Cloud, then finalize local fence
    next_epoch = int(transition_fence["epoch"]) + 1
    shared_lease = f"lease_{secrets.token_hex(16)}"
    cloud_fence_candidate = {
        "schema_version": 1,
        "active_runner": "cloud",
        "residential_social_cutover": residential_plane_cutover,
        "lease_token": shared_lease,
        "epoch": next_epoch,
        "updated_at": utc_now_iso(),
        "host_id": socket.gethostname(),
        "cloud_host": cloud_host,
        "manifest_id": manifest_id,
    }

    pusher = remote_push_fn or (
        lambda host, key, fence_obj, cron_txt, proj_dir: _default_push_remote_cloud_state(
            host, key, fence_obj, cron_txt, proj_dir
        )
    )
    push_ok, push_msg = pusher(cloud_host, ssh_key, cloud_fence_candidate, staged["crontab_text"], projects_root)
    if not push_ok:
        return {
            "ok": False,
            "mode": "aborted_remote_push_failed",
            "error": f"Remote cloud promotion failed ({push_msg}); run rollback-to-mac --manifest {manifest_path} --apply",
            "manifest_path": str(manifest_path),
        }

    final_fence = fence_mgr.write_fence_atomic(
        active_runner="cloud",
        cloud_host=cloud_host,
        lease_token=shared_lease,
        explicit_epoch=next_epoch,
        extra={
            "manifest_id": manifest_id,
            "residential_social_cutover": residential_plane_cutover,
        },
    )

    # Step 8: Notify Lifelog (zero @myxaaibot pings!)
    active_notif = notifier or LifelogNotifier()
    notif_res = active_notif.notify(
        title="Cloud Cron Cutover Active",
        body=(
            f"Leader switched to cloud ({cloud_host}, epoch {next_epoch}). "
            f"Paused {len(sidecars_to_pause)} Mac sidecars and {len(launchagents_to_pause)} Mac LaunchAgents with 0 overlap."
        ),
        severity="info",
        advisor_key="operations",
    )

    return {
        "ok": True,
        "mode": "applied",
        "manifest_path": str(manifest_path),
        "leader_fence": final_fence,
        "paused_sidecars": [r.job_id for r in sidecars_to_pause],
        "paused_launchagents": [r.job_id for r in launchagents_to_pause],
        "lifelog_notified": notif_res.get("ok", False),
    }


def rollback_to_mac(
    gemini_config_dir: Path,
    projects_root: Path,
    manifest_path: Optional[Path] = None,
    apply_changes: bool = False,
    cloud_host: str = "",
    ssh_key: str = "",
    force_offline_cloud: bool = False,
    remote_push_fn: Optional[Callable[[str, str, Dict[str, Any], Optional[str], Path], Tuple[bool, str]]] = None,
    launchctl_runner: Optional[Callable[[List[str]], int]] = None,
    crontab_setter: Optional[Callable[[str], None]] = None,
    notifier: Optional[LifelogNotifier] = None,
) -> Dict[str, Any]:
    """
    Reverse Zero-Overlap Rollback (`Defect 5B`):
    1. Fence Cloud FIRST (`active_runner = "mac"` + clear cloud crontab) so Cloud stops firing immediately.
    2. Restore Mac `sidecars/`, `config.json`, `LaunchAgents/*.plist` (`launchctl bootstrap`), and `crontab`.
    3. Promote local Mac `cron_leader_fence.json` to `active_runner = "mac"`.
    """
    resolved_manifest = manifest_path or (gemini_config_dir / "cutover_backups" / "latest_manifest.json")
    if not resolved_manifest.is_file():
        return {"ok": False, "error": f"Backup manifest not found: {resolved_manifest}"}

    manifest = json.loads(resolved_manifest.read_text(encoding="utf-8"))
    target_cloud = cloud_host or str(manifest.get("cloud_host") or "")

    if not apply_changes:
        return {
            "ok": True,
            "mode": "dry_run",
            "manifest_id": manifest.get("manifest_id"),
            "cloud_host": target_cloud,
            "restore_sidecars": [x["sidecar_id"] for x in manifest.get("paused_sidecars", [])],
            "restore_launchagents": [x["label"] for x in manifest.get("paused_launchagents", [])],
        }

    fence_path = gemini_config_dir / "cron_leader_fence.json"
    fence_mgr = LeaderFenceManager(fence_path)
    cur_fence = fence_mgr.read_fence() or {}
    next_epoch = int(cur_fence.get("epoch") or 0) + 1
    mac_lease = f"lease_{secrets.token_hex(16)}"

    remote_fenced_payload = {
        "schema_version": 1,
        "active_runner": "mac",
        "residential_social_cutover": False,
        "lease_token": mac_lease,
        "epoch": next_epoch,
        "updated_at": utc_now_iso(),
        "host_id": socket.gethostname(),
        "cloud_host": target_cloud,
        "rolled_back_from": manifest.get("manifest_id"),
    }

    # Step 1: Fence Cloud FIRST before re-enabling Mac schedules (`Defect 5B`)
    if target_cloud:
        pusher = remote_push_fn or (
            lambda host, key, fence_obj, cron_txt, proj_dir: _default_push_remote_cloud_state(
                host, key, fence_obj, cron_txt, proj_dir
            )
        )
        fenced_cron = "# Cloud crontab paused by rollback-to-mac\n"
        ok_rem, msg_rem = pusher(target_cloud, ssh_key, remote_fenced_payload, fenced_cron, projects_root)
        if not ok_rem and not force_offline_cloud:
            return {
                "ok": False,
                "mode": "aborted_cloud_fence_failed",
                "error": f"Could not fence Cloud before Mac restore ({msg_rem}); pass --force-offline-cloud only if VPS is terminated",
            }

    # Step 2: Restore Mac `sidecars/`, `config.json`, `LaunchAgents`, and `crontab`
    disabled_root = gemini_config_dir / "sidecars_disabled"
    active_root = gemini_config_dir / "sidecars"
    active_root.mkdir(parents=True, exist_ok=True)

    for sc_entry in manifest.get("paused_sidecars", []):
        sc_id = sc_entry["sidecar_id"]
        if sc_entry.get("moved_to_sidecars_disabled"):
            src_d = disabled_root / sc_id
            dst_d = active_root / sc_id
            if src_d.is_dir() and not dst_d.exists():
                shutil.move(str(src_d), str(dst_d))

    bak_cfg = resolved_manifest.parent / "config.json.bak"
    if bak_cfg.is_file():
        shutil.copy2(bak_cfg, gemini_config_dir / "config.json")
    elif manifest.get("paused_sidecars") and (gemini_config_dir / "config.json").is_file():
        cfg_obj = json.loads((gemini_config_dir / "config.json").read_text(encoding="utf-8"))
        for sc_entry in manifest.get("paused_sidecars", []):
            sc_id = sc_entry["sidecar_id"]
            if isinstance((cfg_obj.get("sidecars") or {}).get(sc_id), dict):
                cfg_obj["sidecars"][sc_id]["enabled"] = bool(sc_entry.get("previous_config_enabled", True))
        (gemini_config_dir / "config.json").write_text(
            json.dumps(cfg_obj, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )

    run_lctl = launchctl_runner or (
        lambda cmd: subprocess.run(cmd, capture_output=True).returncode if sys.platform == "darwin" else 0
    )
    uid_str = str(os.getuid())
    restored_las: List[str] = []
    for la_entry in manifest.get("paused_launchagents", []):
        bak_p = Path(la_entry["backup_plist_path"])
        orig_p = Path(la_entry["original_plist_path"])
        if bak_p.is_file():
            orig_p.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(bak_p), str(orig_p))
            run_lctl(["launchctl", "bootstrap", f"gui/{uid_str}", str(orig_p)])
            restored_las.append(la_entry["label"])

    prev_cron = str(manifest.get("previous_crontab") or "")
    if manifest.get("paused_crons"):
        if crontab_setter is not None:
            crontab_setter(prev_cron)
        else:
            subprocess.run(["crontab", "-"], input=prev_cron, text=True, check=False)

    # Step 3: Promote local Mac `cron_leader_fence.json` to `active_runner = "mac"`
    final_fence = fence_mgr.write_fence_atomic(
        active_runner="mac",
        cloud_host=target_cloud,
        lease_token=mac_lease,
        explicit_epoch=next_epoch,
        extra={
            "rolled_back_from": manifest.get("manifest_id"),
            "residential_social_cutover": False,
        },
    )

    active_notif = notifier or LifelogNotifier()
    notif_res = active_notif.notify(
        title="Rolled Back Cron Leader to Mac",
        body=(
            f"Cloud fenced first, restored {len(manifest.get('paused_sidecars', []))} Mac sidecars "
            f"and {len(restored_las)} LaunchAgents (epoch {next_epoch})."
        ),
        severity="warning",
        advisor_key="operations",
    )

    return {
        "ok": True,
        "mode": "applied",
        "leader_fence": final_fence,
        "restored_sidecars": [x["sidecar_id"] for x in manifest.get("paused_sidecars", [])],
        "restored_launchagents": restored_las,
        "lifelog_notified": notif_res.get("ok", False),
    }


def run_guarded_job(
    job_id: str,
    tier: str,
    command: Sequence[str],
    runner_role: str = "cloud",
    fence_file: Optional[Path] = None,
    lock_dir: Optional[Path] = None,
    projects_root: Optional[Path] = None,
    jitter_sec: int = 0,
    max_runtime_sec: float = 887.0,
    enable_social_env: Optional[bool] = None,
    firewall: Optional[DatacenterIpFirewall] = None,
    sleep_fn: Callable[[float], None] = time.sleep,
    notifier: Optional[LifelogNotifier] = None,
) -> Dict[str, Any]:
    """
    Single-flight, leader-fenced, anti-ban guarded cron execution wrapper (`0` retries).
    1. Verifies `cron_leader_fence.json` (`active_runner == runner_role`; fail-closed on missing/corrupt fence on Cloud).
    2. Acquires non-blocking per-job `fcntl.flock` so overlapping invocations never stack.
    3. For `residential_ip_guarded`:
       - Checks `ENABLE_SOCIAL_SIDECARS=1`,
       - Enforces `DatacenterIpFirewall` (verified non-datacenter IP + ASN/Org on proxy or Mac tunnel),
       - Checks all 7 `CircuitBreakerAuditor` guard files (missing required or corrupt JSON = fail-closed),
       - Acquires shared cross-process `SocialWaveMutex` (`social_single_flight.lock` + `19m 13s .. 28m 47s` cooldown).
    4. Applies organic non-round `jitter_sec` sleep (never firing at `:00`s) and runs command once with bounded timeout (`0` retries).
    """
    if not command:
        return {"ok": False, "decision": "INVALID_EMPTY_COMMAND", "exit_code": 2}

    cfg_dir = Path(os.environ.get("GEMINI_CONFIG_DIR", str(Path.home() / ".gemini" / "config"))).expanduser()
    resolved_fence = fence_file or (cfg_dir / "cron_leader_fence.json")
    resolved_locks = lock_dir or (cfg_dir / ".locks")
    resolved_projects = projects_root or Path(os.environ.get("PROJECTS_ROOT", str(Path.home() / "Projects"))).expanduser()
    resolved_locks.mkdir(parents=True, exist_ok=True)

    # 1. Leader Fence Check (Cloud ALWAYS requires valid fence file + `residential_social_cutover` binding -> fail-closed)
    require_fence = runner_role.strip().lower() == "cloud"
    leader_ok, leader_reason = verify_leader_fence(
        fence_path=resolved_fence,
        expected_runner=runner_role,
        require_fence_file=require_fence,
        is_social_job=(tier == TIER_RESIDENTIAL_IP_GUARDED),
    )
    if not leader_ok:
        return {"ok": False, "decision": "SKIPPED_NOT_ACTIVE_LEADER", "detail": leader_reason, "exit_code": 0}

    # 2. Per-Job Non-Blocking `fcntl.flock`
    safe_slug = re.sub(r"[^a-zA-Z0-9._-]+", "_", job_id)
    job_lock_path = resolved_locks / f"job_{safe_slug}.lock"
    jfd = os.open(str(job_lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    jlocked = False
    try:
        try:
            fcntl.flock(jfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            jlocked = True
        except BlockingIOError:
            return {"ok": False, "decision": "SKIPPED_JOB_ALREADY_RUNNING", "detail": job_id, "exit_code": 0}

        # 3. Residential Social / Marketplace Anti-Ban Gates (`0` retries)
        if tier == TIER_RESIDENTIAL_IP_GUARDED:
            social_enabled = (
                enable_social_env
                if enable_social_env is not None
                else (os.environ.get("ENABLE_SOCIAL_SIDECARS", "0").strip().lower() in ("1", "true", "yes"))
            )
            if not social_enabled:
                return {
                    "ok": False,
                    "decision": "BLOCKED_SOCIAL_CUTOVER_FENCE",
                    "detail": "ENABLE_SOCIAL_SIDECARS=0",
                    "exit_code": 0,
                }

            fw = firewall or DatacenterIpFirewall()
            fw_ok, fw_reason, _fw_data = fw.verify_residential_egress()
            if not fw_ok:
                if notifier:
                    notifier.notify(
                        title=f"Blocked Social Cron ({job_id})",
                        body=f"Datacenter IP firewall blocked execution: {fw_reason}",
                        severity="warning",
                        advisor_key="security",
                    )
                return {
                    "ok": False,
                    "decision": "BLOCKED_DATACENTER_IP_FIREWALL",
                    "detail": fw_reason,
                    "exit_code": 77,
                }

            # Check all 7 circuit-breaker guard files
            cmd_joined = " ".join(command)
            _is_soc, plats = classify_sidecar_platforms(job_id, {"args": ["* * * * *", cmd_joined]})
            synthetic_sc = SidecarDefinition(
                sidecar_id=job_id,
                cron_expr="* * * * *",
                timezone_name="UTC",
                prompt=cmd_joined,
                project_id=job_id,
                platforms=plats,
                is_social=True,
            )
            cb_auditor = CircuitBreakerAuditor(resolved_projects)
            cb_ok, cb_reason = cb_auditor.check_sidecar_allowed(synthetic_sc)
            if not cb_ok:
                return {
                    "ok": False,
                    "decision": "BLOCKED_CIRCUIT_BREAKER",
                    "detail": cb_reason,
                    "exit_code": 78,
                }

            wave_mutex = SocialWaveMutex(state_dir=resolved_locks)
            with wave_mutex.try_acquire_wave(job_id=job_id, reserve_cooldown=True) as (
                acquired,
                wave_reason,
                _reserved_sec,
            ):
                if not acquired:
                    return {
                        "ok": False,
                        "decision": "DEFERRED_ANTI_WAVE_STAGGER",
                        "detail": wave_reason,
                        "exit_code": 0,
                    }
                return _execute_command_once(
                    job_id=job_id,
                    command=command,
                    jitter_sec=jitter_sec,
                    max_runtime_sec=max_runtime_sec,
                    sleep_fn=sleep_fn,
                )

        return _execute_command_once(
            job_id=job_id,
            command=command,
            jitter_sec=jitter_sec,
            max_runtime_sec=max_runtime_sec,
            sleep_fn=sleep_fn,
        )
    finally:
        if jlocked:
            try:
                fcntl.flock(jfd, fcntl.LOCK_UN)
            except Exception:
                pass
        os.close(jfd)


def _execute_command_once(
    job_id: str,
    command: Sequence[str],
    jitter_sec: int,
    max_runtime_sec: float,
    sleep_fn: Callable[[float], None],
) -> Dict[str, Any]:
    if jitter_sec > 0:
        eff_jitter = jitter_sec if jitter_sec % 30 != 0 else (jitter_sec + 7)
        sleep_fn(float(eff_jitter))

    clean_cmd = [scrub_legacy_telegram_flags(c) for c in command]
    try:
        proc = subprocess.run(clean_cmd, timeout=max_runtime_sec, check=False)
        return {
            "ok": proc.returncode == 0,
            "decision": "EXECUTED" if proc.returncode == 0 else "FAILED_NO_RETRY",
            "detail": f"job={job_id} rc={proc.returncode}",
            "exit_code": int(proc.returncode),
        }
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "decision": "TIMEOUT_NO_RETRY",
            "detail": f"job={job_id} exceeded {max_runtime_sec}s (0 retries)",
            "exit_code": 124,
        }
    except Exception as exc:
        return {
            "ok": False,
            "decision": "ERROR_NO_RETRY",
            "detail": str(exc),
            "exit_code": 1,
        }


def _format_inventory_table(records: Sequence[AutomationJobRecord]) -> str:
    by_tier: Dict[str, List[AutomationJobRecord]] = {
        TIER_CLOUD_CRON_SAFE: [],
        TIER_RESIDENTIAL_IP_GUARDED: [],
        TIER_MAC_HARDWARE_LOCAL: [],
    }
    for r in records:
        by_tier.setdefault(r.tier, []).append(r)

    lines: List[str] = [
        f"Antigravity Unified Background Automation Inventory ({len(records)} total jobs discovered)",
        f"  - {TIER_CLOUD_CRON_SAFE}: {len(by_tier[TIER_CLOUD_CRON_SAFE])}",
        f"  - {TIER_RESIDENTIAL_IP_GUARDED}: {len(by_tier[TIER_RESIDENTIAL_IP_GUARDED])}",
        f"  - {TIER_MAC_HARDWARE_LOCAL}: {len(by_tier[TIER_MAC_HARDWARE_LOCAL])}",
        "",
    ]
    for tier in (TIER_CLOUD_CRON_SAFE, TIER_RESIDENTIAL_IP_GUARDED, TIER_MAC_HARDWARE_LOCAL):
        items = by_tier[tier]
        lines.append(f"=== [{tier}] ({len(items)}) ===")
        for r in items:
            state = "ACTIVE" if r.enabled_on_mac else "DISABLED"
            plats = f" platforms={','.join(r.platforms)}" if r.platforms else ""
            pause = " pause_on_cutover=yes" if r.pause_on_mac_cutover else ""
            lines.append(
                f"  * {r.job_id} [{state}] ({r.source}) sched='{r.schedule_raw}' "
                f"exec={r.execution_plane}{plats}{pause}"
            )
        lines.append("")
    return "\n".join(lines)


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Unified Desktop-to-Cloud Cron Cutover, Single-Leader Lease Guard & Datacenter-IP Firewall"
    )
    p.add_argument(
        "--gemini-config-dir",
        default=os.environ.get("GEMINI_CONFIG_DIR", str(Path.home() / ".gemini" / "config")),
    )
    p.add_argument(
        "--projects-root",
        default=os.environ.get("PROJECTS_ROOT", str(Path.home() / "Projects")),
    )
    p.add_argument(
        "--launch-agents-dir",
        default=str(Path.home() / "Library" / "LaunchAgents"),
    )
    sub = p.add_subparsers(dest="subcommand", required=True)

    p_inv = sub.add_parser("inventory", help="Discover and classify all Mac background automations into 3 tiers")
    p_inv.add_argument("--json", action="store_true")
    p_inv.add_argument("--output", default="")

    p_ver = sub.add_parser("verify-no-overlap", help="Verify single-leader fence and zero Mac+Cloud schedule overlap")
    p_ver.add_argument("--json", action="store_true")
    p_ver.add_argument("--cloud-host", default="")
    p_ver.add_argument("--ssh-key", default="")

    p_stg = sub.add_parser("stage-cloud-crontab", help="Synthesize organic non-round cloud crontab with anti-ban guards")
    p_stg.add_argument("--dry-run", action="store_true")
    p_stg.add_argument("--enable-residential-social", action="store_true")
    p_stg.add_argument("--linux-home", default="/home/agy")
    p_stg.add_argument("--output", default="")
    p_stg.add_argument("--json", action="store_true")

    p_cut = sub.add_parser("cutover-to-cloud", help="Atomically pause duplicating Mac schedules and promote Cloud leader")
    p_cut.add_argument("--pause-desktop", action="store_true", default=True)
    p_cut.add_argument("--cloud-host", default="")
    p_cut.add_argument("--ssh-key", default="")
    p_cut.add_argument("--enable-residential-social", action="store_true")
    p_cut.add_argument("--include-social-launchagents", action="store_true")
    p_cut.add_argument("--apply", action="store_true", help="Execute live cutover (default without --apply is dry-run)")

    p_rb = sub.add_parser("rollback-to-mac", help="Fence Cloud first and restore Mac schedules from backup manifest")
    p_rb.add_argument("--manifest", default="")
    p_rb.add_argument("--cloud-host", default="")
    p_rb.add_argument("--ssh-key", default="")
    p_rb.add_argument("--force-offline-cloud", action="store_true")
    p_rb.add_argument("--apply", action="store_true", help="Execute live rollback (default without --apply is dry-run)")

    p_run = sub.add_parser("run-guarded", help="Execute a cron job behind single-leader lease + Datacenter-IP firewall")
    p_run.add_argument("--job-id", required=True)
    p_run.add_argument(
        "--tier",
        required=True,
        choices=(TIER_CLOUD_CRON_SAFE, TIER_RESIDENTIAL_IP_GUARDED, TIER_MAC_HARDWARE_LOCAL),
    )
    p_run.add_argument("--runner-role", default=os.environ.get("AGY_CRON_RUNNER_ROLE", "cloud"), choices=("cloud", "mac"))
    p_run.add_argument("--fence-file", default=os.environ.get("AGY_CRON_LEADER_FENCE_PATH", ""))
    p_run.add_argument("--jitter-sec", type=int, default=0)
    p_run.add_argument("--max-runtime-sec", type=float, default=887.0)
    p_run.add_argument("command", nargs=argparse.REMAINDER)

    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    cfg_dir = Path(args.gemini_config_dir).expanduser()
    proj_root = Path(args.projects_root).expanduser()
    la_dir = Path(args.launch_agents_dir).expanduser()

    if args.subcommand == "inventory":
        inv = discover_full_inventory(gemini_config_dir=cfg_dir, launch_agents_dir=la_dir)
        payload = {
            "generated_at": utc_now_iso(),
            "counts": {
                "total": len(inv),
                TIER_CLOUD_CRON_SAFE: sum(1 for r in inv if r.tier == TIER_CLOUD_CRON_SAFE),
                TIER_RESIDENTIAL_IP_GUARDED: sum(1 for r in inv if r.tier == TIER_RESIDENTIAL_IP_GUARDED),
                TIER_MAC_HARDWARE_LOCAL: sum(1 for r in inv if r.tier == TIER_MAC_HARDWARE_LOCAL),
            },
            "jobs": [asdict(r) for r in inv],
        }
        if args.output:
            Path(args.output).write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        if args.json:
            print(json.dumps(payload, indent=2, ensure_ascii=False))
        else:
            print(_format_inventory_table(inv))
        return 0

    if args.subcommand == "verify-no-overlap":
        inv = discover_full_inventory(gemini_config_dir=cfg_dir, launch_agents_dir=la_dir)
        staged = stage_cloud_crontab(inv)
        remote_fence: Optional[Dict[str, Any]] = None
        if args.cloud_host:
            ssh_cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6"]
            if args.ssh_key:
                ssh_cmd.extend(["-i", args.ssh_key])
            ssh_cmd.extend([args.cloud_host, "cat ~/.gemini/config/cron_leader_fence.json 2>/dev/null || true"])
            try:
                p = subprocess.run(ssh_cmd, capture_output=True, text=True, timeout=10.0)
                if p.returncode == 0 and p.stdout.strip().startswith("{"):
                    remote_fence = json.loads(p.stdout)
            except Exception:
                pass
        report = verify_no_overlap(
            inventory=inv,
            local_fence_path=cfg_dir / "cron_leader_fence.json",
            remote_fence=remote_fence,
            staged_crontab_entries=staged["staged_entries"],
        )
        if args.json:
            print(json.dumps(report, indent=2, ensure_ascii=False))
        else:
            status_word = "OK (ZERO OVERLAP)" if report["ok"] else "VIOLATIONS DETECTED"
            print(f"Verify-No-Overlap: {status_word} | active_runner={report['active_runner']} epoch={report['epoch']}")
            for v in report["violations"]:
                print(f"  [VIOLATION] {v}")
            for w in report["warnings"]:
                print(f"  [NOTE] {w}")
        return 0 if report["ok"] else 1

    if args.subcommand == "stage-cloud-crontab":
        inv = discover_full_inventory(gemini_config_dir=cfg_dir, launch_agents_dir=la_dir)
        staged = stage_cloud_crontab(
            inventory=inv,
            mac_home=str(Path.home()),
            linux_home=args.linux_home,
            enable_residential_social=bool(args.enable_residential_social),
        )
        if args.output and not args.dry_run:
            Path(args.output).write_text(staged["crontab_text"], encoding="utf-8")
        if args.json:
            print(json.dumps(staged, indent=2, ensure_ascii=False))
        else:
            print(staged["crontab_text"])
        return 0

    if args.subcommand == "cutover-to-cloud":
        res = cutover_to_cloud(
            gemini_config_dir=cfg_dir,
            projects_root=proj_root,
            launch_agents_dir=la_dir,
            pause_desktop=bool(args.pause_desktop),
            apply_changes=bool(args.apply),
            cloud_host=args.cloud_host,
            ssh_key=args.ssh_key,
            enable_residential_social=bool(args.enable_residential_social),
            include_social_launchagents=bool(args.include_social_launchagents),
        )
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0 if res.get("ok") else 1

    if args.subcommand == "rollback-to-mac":
        mp = Path(args.manifest).expanduser() if args.manifest else None
        res = rollback_to_mac(
            gemini_config_dir=cfg_dir,
            projects_root=proj_root,
            manifest_path=mp,
            apply_changes=bool(args.apply),
            cloud_host=args.cloud_host,
            ssh_key=args.ssh_key,
            force_offline_cloud=bool(args.force_offline_cloud),
        )
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return 0 if res.get("ok") else 1

    if args.subcommand == "run-guarded":
        cmd = list(args.command or [])
        if cmd and cmd[0] == "--":
            cmd = cmd[1:]
        ff = Path(args.fence_file).expanduser() if args.fence_file else None
        res = run_guarded_job(
            job_id=args.job_id,
            tier=args.tier,
            command=cmd,
            runner_role=args.runner_role,
            fence_file=ff,
            projects_root=proj_root,
            jitter_sec=args.jitter_sec,
            max_runtime_sec=args.max_runtime_sec,
        )
        print(f"[run-guarded] {args.job_id}: {res['decision']} ({res.get('detail', '')})", file=sys.stderr)
        return int(res.get("exit_code", 0 if res.get("ok") else 1))

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
