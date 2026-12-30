#!/usr/bin/env python3
"""
Deterministic Two-Contour Runtime Policy, Anti-Ban Session Firewall & Rule/Guard Migrator
(`cloud-sync/runtime_contour_policy.py`).

Enforces:
1. Default-Deny Two-Contour Classification (`mac_local` vs `cloud_24x7`):
   - `mac_local`: All authenticated `:9222` social/messaging/marketplace/ATS browser sessions
     (residential ISP IP + macOS Keychain + `BrowserRecorderTray`), Xcode / `xcodebuild` / `iphone`
     USB WDA MCP, macOS CoreAudio tap (`mac_audio_tap.swift`), `WalkAndTalkEngine` (`mlx-audio` +
     `Ollama` + `Kokoro`/`Piper`), `AntigravityHUD.app`, and any unknown or browser-touching job.
   - `cloud_24x7`: Explicit verified allowlist of zero-browser OAuth/API MCPs, headless `agy` CLI
     orchestrator, `lifelog` cloud orchestrator (`:17420`), `day_copilot`, Cognee RAG (`03:30`
     nightly sync), `personal-cfo` cron, and draft-only social staging (`pending_review`, `approved=0`).
2. Forbidden Sync & Cross-Host Session Leak Guard (`FORBIDDEN_SYNC_PATTERNS`):
   - Blocks `tdlib_data/`, `td.binlog`, `*.session` (preventing Telegram `406 AUTH_KEY_DUPLICATED`),
     browser profiles (`google-flow-chrome`, `agent-chrome`, `browser-profile`), Chromium cookie/auth
     files (`Cookies*`, `Login Data*`, `Local State`, `IndexedDB`, `Local Storage`), dot-prefixed
     `.*_session_state*.json` / `.*_session_backup*.json`, `.wwebjs_auth`, `baileys_auth_info`,
     `search-job/**/CREDENTIALS.local.md`, symlinks (`--no-links`), and SSH `:9222` port forwarding.
3. Hard `< 20,000`-Byte Rule Size Cap (`MAX_RULE_FILE_BYTES = 20_000`) on `GEMINI.md` and `AGENTS.md`
   both before and after `$MAC_HOME <-> $CLOUD_HOME` path rewriting.
4. 8-File Fail-Closed Circuit-Breaker OR-Merge (`twitter`, `linkedin`, `threads`, `instagram`,
   `facebook`, `fb_marketplace`, `gear_global`, `vk`) + out-of-band `tg_join_guard.json` union,
   preserving full in-place JSON schemas (`dailyHardLimits`, `targetCreators`), propagating Meta
   shared-identity blast radius (`threads <-> instagram`, `facebook <-> fb_marketplace <-> gear_global`),
   and requiring explicit `--kirill-confirmed-unlock` scoped to `--unlock-platform` + `--unlock-reason`.
"""

from __future__ import annotations

import copy
import fnmatch
import hashlib
import json
import os
import platform
import re
import shutil
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, FrozenSet, Iterable, List, Mapping, Optional, Sequence, Set, Tuple


CONTOUR_MAC_LOCAL = "mac_local"
CONTOUR_CLOUD_24X7 = "cloud_24x7"

MAX_RULE_FILE_BYTES = 20_000
RULE_FILENAMES: FrozenSet[str] = frozenset({"GEMINI.md", "AGENTS.md"})

ROUND_BANNED_MINUTES: FrozenSet[int] = frozenset({0, 15, 30, 45})
ORGANIC_MINUTES: Tuple[int, ...] = tuple(
    m for m in range(1, 60) if m not in ROUND_BANNED_MINUTES and m % 5 != 0
)
MIN_SOCIAL_WAVE_SPACING_MINUTES = 11
MIN_SHARED_IDENTITY_SPACING_MINUTES = 23


class PolicyViolationError(RuntimeError):
    """Raised whenever a sync, config, or runtime rule violates a hard safety invariant."""


# ---------------------------------------------------------------------------
# 1. MCP, Sidecar & Workload Two-Contour Classification
# ---------------------------------------------------------------------------

MAC_LOCAL_ONLY_MCPS: FrozenSet[str] = frozenset(
    {
        "iphone",
        "instagram",
        "twitter",
        "threads",
        "facebook",
        "linkedin",
        "reddit",
        "hn_reddit",
        "youtube",
        "vk",
        "tiktok",
        "chotot",
        "zalo",
        "whatsapp",
    }
)

CLOUD_24X7_SAFE_MCPS: FrozenSet[str] = frozenset(
    {
        "agentsocial",  # BYOA/BYOR Studio API & draft staging (`approved=0`, zero browser scraping)
        "cognee",
        "customs_declarant",
        "day_copilot",
        "google_workspace",
        "growth_analytics",
        "langfuse_livekit",
        "lifelog",
        "sentry",
        "stores_monetization",
        "telegram",  # Isolated per-host QR TDLib or loopback RPC gateway (`tdlib_data` never copied)
        "todoist",
        "travel_booking",  # Official Aviasales / hotel APIs (browser tools blocked on cloud without proxy)
        "yougile",
        "zoho_mail",
    }
)

VERIFIED_CLOUD_24X7_WORKLOADS: FrozenSet[str] = frozenset(
    {
        "daily-gmail-triage",
        "gmail",
        "vocaai-daily-diagnostics",
        "stores-monetization-digest",
        "com.solotounicorn.stores-monetization-digest",
        "day-copilot",
        "com.solotounicorn.day-copilot",
        "personal-cfo-cron",
        "personal-cfo-cron-sync",
        "com.solotounicorn.personal-cfo-cron",
        "lifelog-cloud-orchestrator",
        "agy-linux-bridge",
    }
)

VERIFIED_CLOUD_24X7_COMMAND_PATTERNS: Tuple[str, ...] = (
    "gmail_triage_logger.mjs",
    "vocaai_diagnostics.py",
    "stores-digest",
    "-m day_copilot daemon",
    "cfo_cli.py cron-sync",
    "run_cfo_cron.sh",
)

# The Cognee index is rebuilt from material that only exists on the Mac (vault, project docs,
# transcripts). On the cloud node the same job prunes the index down to almost nothing, so the
# rebuild stays on the Mac and the cloud receives signed snapshots (`cognee_snapshot.py`).
MAC_SOURCE_BOUND_WORKLOADS: FrozenSet[str] = frozenset(
    {
        "cognee-nightly-sync",
        "com.solotounicorn.cognee-nightly-sync",
        "cognee-cloud-snapshot",
        "com.solotounicorn.cognee-cloud-snapshot",
    }
)
MAC_SOURCE_BOUND_COMMAND_PATTERNS: Tuple[str, ...] = (
    "cognee-memory/nightly_sync.sh",
    "cognee_snapshot.py push",
)

MAC_HARDWARE_OR_BROWSER_KEYWORDS: Tuple[str, ...] = (
    ":9222",
    "cdp",
    "playwright",
    "patchright",
    "puppeteer",
    "xcodebuild",
    "developer_dir",
    "iphone_mcp",
    "webdriveragent",
    "mac_audio_tap",
    "coreaudio",
    "avaudioengine",
    "mlx-audio",
    "walkandtalk",
    "antigravityhud",
    "browserrecordertray",
    "recorder_daemon.mjs",
    "windowsplitter",
    "ollama.app",
    "apple health",
    "daily-health-sync",
    "twitter",
    "x.com",
    "linkedin",
    "instagram",
    "threads",
    "facebook",
    "fb_marketplace",
    "hcmc-gear",
    "vk.com",
    "vk.ru",
    "vk_",
    "reddit",
    "youtube.js",
    "studio.youtube.com",
    "tiktok",
    "zalo",
    "whatsapp",
    "chotot",
    "glassdoor",
    "wellfound",
    "greenhouse.io",
    "lever.co",
    "myworkdayjobs",
    "ashbyhq",
)

SOCIAL_PLATFORM_KEYWORDS: Dict[str, Tuple[str, ...]] = {
    "twitter": ("twitter", "x.com", "twitter.js"),
    "linkedin": ("linkedin", "linkedin.js"),
    "instagram": ("instagram", "ig_autopilot", "reels_studio"),
    "threads": ("threads", "threads.js"),
    "facebook": ("facebook", "facebook.js", "fb_groups"),
    "fb_marketplace": ("fb_marketplace", "gear_inbox", "hcmc-gear"),
    "vk": ("vk", "vk.com", "vk.ru", "vk.js", "vk_mcp"),
    "reddit": ("reddit", "hn_reddit"),
    "youtube": ("youtube", "youtube.js", "studio.youtube.com"),
    "tiktok": ("tiktok", "tiktok.js"),
    "zalo": ("zalo", "scan-zalo"),
    "whatsapp": ("whatsapp", "web.whatsapp.com"),
    "chotot": ("chotot", "scan-chotot"),
}


def enforce_cloud_social_browser_lock(
    current_system: Optional[str] = None,
    env: Optional[Mapping[str, str]] = None,
) -> None:
    """
    Hard-lock datacenter social browser execution (`Law #9`):
    On non-Darwin hosts, `CLOUD_ALLOW_SOCIAL_BROWSER_MCPS` must remain `'0'` (or unset).
    """
    sys_name = current_system if current_system is not None else platform.system()
    environ = env if env is not None else os.environ
    raw_flag = str(environ.get("CLOUD_ALLOW_SOCIAL_BROWSER_MCPS", "0")).strip().lower()
    if sys_name != "Darwin" and raw_flag not in ("", "0", "false", "no"):
        raise PolicyViolationError(
            "Datacenter social browser execution is hard-locked on non-Darwin cloud hosts "
            "(CLOUD_ALLOW_SOCIAL_BROWSER_MCPS must be 0)."
        )


def assert_no_cdp_port_forwarding(args_or_cmd: Sequence[str] | str) -> None:
    """Forbid SSH `-L` / `-R` port forwarding of Agent Chrome CDP `:9222` across hosts."""
    joined = args_or_cmd if isinstance(args_or_cmd, str) else " ".join(str(x) for x in args_or_cmd)
    if re.search(r"(?:^|\s)-[LR]\s*\S*9222\b", joined) or re.search(r"\b127\.0\.0\.1:9222:127\.0\.0\.1:9222\b", joined):
        raise PolicyViolationError(
            "Forwarding Agent Chrome CDP port :9222 across Mac and Cloud is strictly prohibited "
            "(platform-ban-guard Law #9)."
        )


def detect_social_platforms(text: str) -> Set[str]:
    lower = (text or "").lower()
    matched: Set[str] = set()
    for plat, tokens in SOCIAL_PLATFORM_KEYWORDS.items():
        if any(tok in lower for tok in tokens):
            matched.add(plat)
    return matched


def classify_mcp_server(name: str, entry: Optional[Mapping[str, Any]] = None) -> str:
    """Classify an MCP server entry into `mac_local` or `cloud_24x7` (default-deny -> `mac_local`)."""
    clean = (name or "").strip().lower()
    if clean in MAC_LOCAL_ONLY_MCPS:
        return CONTOUR_MAC_LOCAL
    if entry:
        cmd_blob = json.dumps(dict(entry), ensure_ascii=False).lower()
        if any(tok in cmd_blob for tok in ("iphone_mcp", "webdriveragent", "mac_audio_tap", "xcodebuild")):
            return CONTOUR_MAC_LOCAL
    if clean in CLOUD_24X7_SAFE_MCPS:
        return CONTOUR_CLOUD_24X7
    return CONTOUR_MAC_LOCAL


def classify_workload(
    workload_id: str,
    command_or_prompt: str = "",
    target_project: str = "",
    explicit_contour: str = "",
) -> Tuple[str, str]:
    """
    Deterministically classify any scheduled sidecar, LaunchAgent, cron job, or Lifelog task
    into `(contour, reason)`. Any unknown or browser/hardware-touching workload fails closed
    into `mac_local`.
    """
    if explicit_contour in (CONTOUR_MAC_LOCAL, CONTOUR_CLOUD_24X7):
        if explicit_contour == CONTOUR_CLOUD_24X7:
            probe = f"{workload_id} {command_or_prompt} {target_project}".lower()
            if any(k in probe for k in MAC_HARDWARE_OR_BROWSER_KEYWORDS):
                return (
                    CONTOUR_MAC_LOCAL,
                    "forced_mac_local_due_to_browser_or_apple_hardware_dependency",
                )
        return explicit_contour, "explicit_contour_tag"

    clean_id = (workload_id or "").strip()
    combined = f"{clean_id} {command_or_prompt} {target_project}".lower()

    for kw in MAC_HARDWARE_OR_BROWSER_KEYWORDS:
        if kw in combined:
            return CONTOUR_MAC_LOCAL, f"matched_mac_local_dependency:{kw}"

    if clean_id in MAC_SOURCE_BOUND_WORKLOADS or any(p in combined for p in MAC_SOURCE_BOUND_COMMAND_PATTERNS):
        return CONTOUR_MAC_LOCAL, "mac_source_bound_index_build"

    if clean_id in VERIFIED_CLOUD_24X7_WORKLOADS:
        return CONTOUR_CLOUD_24X7, "verified_cloud_24x7_allowlist_id"

    for pat in VERIFIED_CLOUD_24X7_COMMAND_PATTERNS:
        if pat.lower() in combined:
            return CONTOUR_CLOUD_24X7, f"verified_cloud_24x7_command:{pat}"

    # Pure non-browser engineering/API/RAG tasks in cloud-safe projects can run on cloud_24x7
    safe_projects = {"cognee", "day-copilot", "stores-monetization-mcp", "eng-live-mcp", "personal-cfo"}
    if (target_project or "").strip().lower() in safe_projects:
        return CONTOUR_CLOUD_24X7, f"verified_cloud_24x7_project:{target_project}"

    return CONTOUR_MAC_LOCAL, "default_deny_fail_closed_to_mac_local"


def assert_cloud_draft_only(payload: Mapping[str, Any]) -> None:
    """Law #8: Any social post/reply staged from `cloud_24x7` must stay in human review (`approved=0`)."""
    status = str(payload.get("status") or "").strip()
    approved_raw = payload.get("approved", None)
    is_unapproved = approved_raw in (0, False)
    if status != "pending_review" or not is_unapproved:
        raise PolicyViolationError(
            f"Cloud contour social staging requires status='pending_review' and approved=0 "
            f"(got status={status!r}, approved={approved_raw!r})."
        )


# ---------------------------------------------------------------------------
# 2. Forbidden Sync Blocklist (`406 AUTH_KEY_DUPLICATED` & Cookie Isolation)
# ---------------------------------------------------------------------------

FORBIDDEN_DIR_NAMES: FrozenSet[str] = frozenset(
    {
        "tdlib_data",
        "tdlib_data_cloud",
        "google-flow-chrome",
        "agent-chrome",
        "browser-profile",
        "00_Agent_Browser_Recordings",
        "browser_recordings",
        ".wwebjs_auth",
        ".wwebjs_cache",
        "baileys_auth_info",
        "IndexedDB",
        "Local Storage",
        "Session Storage",
        "Service Worker",
        "SharedStorage",
        "Network",
        ".venv",
        "venv",
        "node_modules",
        "__pycache__",
        "DerivedData",
        ".build",
        "xcuserdata",
    }
)

FORBIDDEN_DIR_GLOBS: Tuple[str, ...] = (
    "*browser_session*",
    ".*browser_session*",
    "*chrome_profile*",
    ".*chrome_profile*",
)

FORBIDDEN_FILE_GLOBS: Tuple[str, ...] = (
    "td.binlog*",
    "*.session",
    "*.session-journal",
    "*session_state*.json",
    ".*session_state*.json",
    "*session_backup*.json",
    ".*session_backup*.json",
    ".fb_guard_runtime.local.json",
    "Cookies",
    "Cookies-*",
    "Login Data*",
    "Local State",
    "Preferences",
    "Secure Preferences",
    "Web Data*",
    "SingletonLock",
    "SingletonSocket",
    "SingletonCookie",
    "CREDENTIALS.local.md",
    "LocalSigning.xcconfig",
    "LocalBootstrap.plist",
    "LocalSecrets.json",
    "*.mobileprovision",
    "*.p12",
    "*.lock",
    "*.wal.checkpoint",
)


def _matches_forbidden_dir_segment(seg: str) -> Tuple[bool, str]:
    if seg in FORBIDDEN_DIR_NAMES:
        return True, f"forbidden_directory:{seg}"
    for dpat in FORBIDDEN_DIR_GLOBS:
        if fnmatch.fnmatch(seg, dpat) or fnmatch.fnmatch(seg.lower(), dpat.lower()):
            return True, f"forbidden_directory_glob:{dpat}"
    return False, ""


def is_forbidden_sync_path(rel_or_abs_path: Path | str, check_fs_symlink: bool = True) -> Tuple[bool, str]:
    """
    Return `(True, reason)` if `rel_or_abs_path` must NEVER be copied across Mac and Cloud.
    Rejects symlinks (`os.path.islink`), TDLib auth stores (`tdlib_data`, `td.binlog`),
    browser cookie profiles (`.*_browser_session*`), dotfile session dumps, and J1/J2 `CREDENTIALS.local.md`.
    """
    raw_str = str(rel_or_abs_path)
    p = Path(raw_str)

    if check_fs_symlink and os.path.islink(raw_str):
        return True, "symlink_escape_blocked"

    parts = [seg for seg in p.parts if seg not in ("", "/", ".")]
    if check_fs_symlink and p.is_absolute():
        cur = Path("/")
        for idx, seg in enumerate(parts):
            cur = cur / seg
            # macOS links top-level /var -> private/var, /tmp -> private/tmp, /etc -> private/etc
            if idx == 0 and seg in ("var", "tmp", "etc"):
                continue
            if os.path.islink(str(cur)):
                return True, f"ancestor_symlink_blocked:{cur.name}"

    for seg in parts:
        hit, why = _matches_forbidden_dir_segment(seg)
        if hit:
            return True, why

    leaf = parts[-1] if parts else p.name
    for pat in FORBIDDEN_FILE_GLOBS:
        if fnmatch.fnmatch(leaf, pat) or fnmatch.fnmatch(leaf.lower(), pat.lower()):
            return True, f"forbidden_file_pattern:{pat}"

    norm_lower = "/".join(parts).lower()
    if "search-job/" in norm_lower and leaf.lower() == "credentials.local.md":
        return True, "employer_opsec_credentials_blocked"

    return False, ""


def assert_safe_sync_path(rel_or_abs_path: Path | str, check_fs_symlink: bool = True) -> None:
    blocked, reason = is_forbidden_sync_path(rel_or_abs_path, check_fs_symlink=check_fs_symlink)
    if blocked:
        raise PolicyViolationError(f"Refusing to sync forbidden path '{rel_or_abs_path}': {reason}")


def build_rsync_exclude_args() -> List[str]:
    """Return macOS `openrsync` and Linux GNU `rsync` compatible flags blocking all unsafe paths."""
    flags: List[str] = ["--no-links"]
    for dname in sorted(FORBIDDEN_DIR_NAMES):
        flags.extend(["--exclude", dname])
    for dpat in FORBIDDEN_DIR_GLOBS:
        flags.extend(["--exclude", dpat])
    for fpat in FORBIDDEN_FILE_GLOBS:
        flags.extend(["--exclude", fpat])
    flags.extend(["--exclude", ".DS_Store", "--exclude", "*.pyc", "--exclude", "*.mp4", "--exclude", "*.mov"])
    return flags


# ---------------------------------------------------------------------------
# 3. Rule Size Guard (`< 20,000` Bytes) & Cross-OS Config / Manifest Rewriting
# ---------------------------------------------------------------------------

def atomic_write_bytes(path: Path, data: bytes, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as fp:
            fp.write(data)
            fp.flush()
            os.fsync(fp.fileno())
        os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    finally:
        if os.path.exists(tmp_name):
            try:
                os.unlink(tmp_name)
            except OSError:
                pass


def atomic_write_json(path: Path, payload: Any, mode: int = 0o600) -> None:
    encoded = (json.dumps(payload, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    atomic_write_bytes(path, encoded, mode=mode)


def validate_rule_file_size(path_or_name: Path | str, content_bytes: bytes) -> int:
    """
    Enforce Global Rule 3: Every `GEMINI.md` and `AGENTS.md` must stay strictly `< 20,000` bytes
    so Antigravity never silently truncates rules at `24,000` bytes.
    """
    fname = Path(path_or_name).name
    size = len(content_bytes)
    if fname in RULE_FILENAMES and size >= MAX_RULE_FILE_BYTES:
        raise PolicyViolationError(
            f"Rule file '{path_or_name}' is {size} bytes (hard cap < {MAX_RULE_FILE_BYTES} bytes "
            f"to prevent silent 24,000-byte Antigravity truncation)."
        )
    return size


def rewrite_text_for_contour(
    text: str,
    mac_home: str,
    cloud_home: str,
    target_contour: str,
) -> str:
    """Rewrite home and binary paths cleanly between `mac_local` and `cloud_24x7`."""
    out = text
    clean_mac = mac_home.rstrip("/")
    clean_cloud = cloud_home.rstrip("/")
    if target_contour == CONTOUR_CLOUD_24X7:
        if clean_mac:
            out = out.replace(f"{clean_mac}/.local/bin/node", "/usr/bin/node")
            out = out.replace(f"{clean_mac}/.local/bin/npx", "/usr/bin/npx")
            out = out.replace(clean_mac, clean_cloud)
        out = out.replace("/opt/homebrew/bin/node", "/usr/bin/node")
        out = out.replace("/usr/local/bin/node", "/usr/bin/node")
        out = out.replace("/opt/homebrew/bin/npx", "/usr/bin/npx")
        out = out.replace("/opt/homebrew/bin/python3", "/usr/bin/python3")
        if clean_cloud:
            out = out.replace("/opt/homebrew/bin/uvx", f"{clean_cloud}/.local/bin/uvx")
    elif target_contour == CONTOUR_MAC_LOCAL:
        if clean_cloud and clean_mac:
            out = out.replace(clean_cloud, clean_mac)
    return out


def canonicalize_text_for_hash(text: str, mac_home: str, cloud_home: str) -> str:
    """Normalize OS-specific prefixes so identical rules/configs produce identical SHA-256 digests."""
    out = text
    clean_mac = mac_home.rstrip("/")
    clean_cloud = cloud_home.rstrip("/")
    if clean_mac:
        out = out.replace(f"{clean_mac}/.local/bin/node", "$NODE_BIN")
        out = out.replace(clean_mac, "$AGY_HOME")
    if clean_cloud:
        out = out.replace(f"{clean_cloud}/.local/bin/uvx", "$UVX_BIN")
        out = out.replace(clean_cloud, "$AGY_HOME")
    out = out.replace("/opt/homebrew/bin/node", "$NODE_BIN")
    out = out.replace("/usr/bin/node", "$NODE_BIN")
    out = out.replace("/opt/homebrew/bin/uvx", "$UVX_BIN")
    return out


def compute_canonical_sha256(text: str, mac_home: str, cloud_home: str) -> str:
    norm = canonicalize_text_for_hash(text, mac_home=mac_home, cloud_home=cloud_home)
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()


def _rewrite_json_tree(
    node: Any,
    mac_home: str,
    cloud_home: str,
    target_contour: str,
    is_command_key: bool = False,
) -> Any:
    if isinstance(node, str):
        s = rewrite_text_for_contour(node, mac_home, cloud_home, target_contour)
        if target_contour == CONTOUR_CLOUD_24X7 and is_command_key and s == "node":
            return "/usr/bin/node"
        return s
    if isinstance(node, list):
        return [_rewrite_json_tree(x, mac_home, cloud_home, target_contour, False) for x in node]
    if isinstance(node, dict):
        return {
            k: _rewrite_json_tree(v, mac_home, cloud_home, target_contour, is_command_key=(k == "command"))
            for k, v in node.items()
        }
    return node


def build_contour_hooks_config(
    raw_hooks: Mapping[str, Any],
    mac_home: str,
    cloud_home: str,
    target_contour: str,
) -> Dict[str, Any]:
    """
    Ensure `platform-ban-guard` (`platform_ban_guard_hook.mjs`) is active on `PreToolUse` on BOTH
    `mac_local` and `cloud_24x7` (`Law #10`), rewrite `node` paths portably, and disable macOS-only
    `:9222` `global-browser-recorder` on `cloud_24x7`.
    """
    rewritten: Dict[str, Any] = _rewrite_json_tree(
        copy.deepcopy(dict(raw_hooks)),
        mac_home=mac_home,
        cloud_home=cloud_home,
        target_contour=target_contour,
    )

    def _normalize_hook_commands(obj: Any) -> Any:
        if isinstance(obj, dict):
            out: Dict[str, Any] = {}
            for k, v in obj.items():
                if k == "command" and isinstance(v, str) and target_contour == CONTOUR_CLOUD_24X7:
                    s = re.sub(r"^\S+/bin/node\s+", "node ", v.strip())
                    out[k] = s
                else:
                    out[k] = _normalize_hook_commands(v)
            return out
        if isinstance(obj, list):
            return [_normalize_hook_commands(x) for x in obj]
        return obj

    rewritten = _normalize_hook_commands(rewritten)

    target_home = (cloud_home if target_contour == CONTOUR_CLOUD_24X7 else mac_home).rstrip("/")
    node_cmd = "node" if target_contour == CONTOUR_CLOUD_24X7 else "node"
    hook_script = f"{target_home}/Projects/social-media/scripts/platform_ban_guard_hook.mjs"

    rewritten["platform-ban-guard"] = {
        "enabled": True,
        "PreToolUse": [
            {
                "matcher": "edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file",
                "hooks": [
                    {
                        "type": "command",
                        "command": f"{node_cmd} {hook_script}",
                        "timeout": 5,
                    }
                ],
            }
        ],
    }

    if target_contour == CONTOUR_CLOUD_24X7 and isinstance(rewritten.get("global-browser-recorder"), dict):
        rewritten["global-browser-recorder"]["enabled"] = False

    return rewritten


def build_contour_mcp_config(
    raw_mcp: Mapping[str, Any],
    mac_home: str,
    cloud_home: str,
    target_contour: str,
    cloud_state_dir: str = "/var/lib/antigravity-cloud",
    tdlib_topology: str = "per_host_qr",
    tdlib_gateway_url: str = "http://127.0.0.1:17431",
) -> Tuple[Dict[str, Any], List[str], List[str]]:
    """
    Build contour-isolated `mcp_config.json`:
    - On `cloud_24x7`: strips all `mac_local`-only MCPs (`iphone`, social/messaging browser MCPs),
      isolates Telegram TDLib (`TDLIB_DB_DIR=/var/lib/antigravity-cloud/tdlib_data_cloud` for
      `per_host_qr` or `TDLIB_RPC_GATEWAY_URL` for `single_rpc_gateway`), and binds cloud paths.
    - Returns `(migrated_config, included_names, excluded_names)`.
    """
    if target_contour == CONTOUR_CLOUD_24X7:
        enforce_cloud_social_browser_lock(current_system="Linux")

    cfg = copy.deepcopy(dict(raw_mcp))
    has_wrapper = "mcpServers" in cfg and isinstance(cfg["mcpServers"], dict)
    servers_in: Dict[str, Any] = cfg["mcpServers"] if has_wrapper else cfg
    servers_out: Dict[str, Any] = {}
    included: List[str] = []
    excluded: List[str] = []

    for name, entry in sorted(servers_in.items()):
        if not isinstance(entry, dict):
            continue
        contour = classify_mcp_server(name, entry)
        if target_contour == CONTOUR_CLOUD_24X7 and contour != CONTOUR_CLOUD_24X7:
            excluded.append(name)
            continue

        rewritten = _rewrite_json_tree(
            entry,
            mac_home=mac_home,
            cloud_home=cloud_home,
            target_contour=target_contour,
        )
        env = dict(rewritten.get("env") or {})
        if target_contour == CONTOUR_CLOUD_24X7:
            env.pop("DEVELOPER_DIR", None)
            env.pop("DYLD_FALLBACK_LIBRARY_PATH", None)
            clean_state = cloud_state_dir.rstrip("/")
            if name == "lifelog":
                env.setdefault("LIFELOG_APP_SUPPORT_DIR", f"{clean_state}/lifelog")
                env.setdefault("LIFELOG_API_URL", "http://127.0.0.1:17420")
            elif name == "day_copilot":
                env.setdefault("DAY_COPILOT_DATA_DIR", f"{clean_state}/day-copilot")
                env.setdefault("LIFELOG_DB_PATH", f"{clean_state}/lifelog/lifelog.sqlite")
                env.setdefault("LIFELOG_AUTH_TOKEN_PATH", f"{clean_state}/lifelog/auth_token.txt")
                env.setdefault("ANTIGRAVITY_BRIDGE_URL", "http://127.0.0.1:17389")
                env.setdefault("LIFELOG_API_URL", "http://127.0.0.1:17420")
            elif name == "telegram":
                if tdlib_topology == "single_rpc_gateway":
                    env["TDLIB_TOPOLOGY"] = "single_rpc_gateway"
                    env["TDLIB_RPC_GATEWAY_URL"] = tdlib_gateway_url
                else:
                    env["TDLIB_TOPOLOGY"] = "per_host_qr"
                    env["TDLIB_DB_DIR"] = f"{clean_state}/tdlib_data_cloud"
                    env["TDLIB_RPC_ENABLED"] = "1"
        if env:
            rewritten["env"] = env
        servers_out[name] = rewritten
        included.append(name)

    if has_wrapper:
        cfg["mcpServers"] = servers_out
        return cfg, included, excluded
    return servers_out, included, excluded


# ---------------------------------------------------------------------------
# 4. Organic Non-Round Cron Jitter & Sidecar Contour Fencing
# ---------------------------------------------------------------------------

def jitter_cron_schedule(
    job_id: str,
    raw_schedule: str,
    occupied_minutes_by_hour: Dict[str, List[Tuple[int, Set[str]]]],
    platforms: Optional[Set[str]] = None,
) -> Tuple[str, int]:
    """
    Shift exact `:00`, `:15`, `:30`, `:45`, multiple-of-5, or `*/N` cron minutes onto
    collision-free organic minutes + deterministic non-round second offset (`7..53s`):
    - Enforces `>= 11m` separation between any two social workloads (`Law #5`).
    - Enforces `>= 23m` separation between shared-identity `threads` and `instagram` (`Law #9`).
    """
    plats = set(platforms or set())
    prefixes: List[str] = []
    tokens: List[str] = []
    for tok in (raw_schedule or "").strip().split():
        if tok.startswith(("CRON_TZ=", "TZ=")):
            prefixes.append(tok)
        else:
            tokens.append(tok)

    digest = hashlib.sha256(job_id.encode("utf-8")).digest()
    seed = int.from_bytes(digest[:4], "big")
    jitter_sec = 7 + (int.from_bytes(digest[4:6], "big") % 47)
    if jitter_sec % 5 == 0:
        jitter_sec += 1

    if len(tokens) != 5:
        return raw_schedule, jitter_sec

    min_f, hr_f, dom_f, mon_f, dow_f = tokens
    bucket = occupied_minutes_by_hour.setdefault(hr_f, [])

    def _is_slot_valid(cand: int) -> bool:
        for existing_min, existing_plats in bucket:
            dist = min(abs(cand - existing_min), 60 - abs(cand - existing_min))
            if dist == 0:
                return False
            shared_meta = (
                ("threads" in plats and "instagram" in existing_plats)
                or ("instagram" in plats and "threads" in existing_plats)
                or ("threads" in plats and "threads" in existing_plats)
                or ("instagram" in plats and "instagram" in existing_plats)
            )
            if shared_meta and dist < MIN_SHARED_IDENTITY_SPACING_MINUTES:
                return False
            if plats and existing_plats and dist < MIN_SOCIAL_WAVE_SPACING_MINUTES:
                return False
        return True

    def _pick_minute(target_base: int) -> int:
        shifted = (target_base + (seed % 9) + 2) % 60
        ranked = sorted(ORGANIC_MINUTES, key=lambda m: (min(abs(m - shifted), 60 - abs(m - shifted)), m))
        for cand in ranked:
            if _is_slot_valid(cand):
                bucket.append((cand, set(plats)))
                return cand
        fallback = ranked[0]
        bucket.append((fallback, set(plats)))
        return fallback

    if min_f.startswith("*/"):
        try:
            step = max(12, int(min_f.split("/", 1)[1]))
        except ValueError:
            step = 31
        bases = list(range(3, 60, step))[:4]
        chosen = sorted({_pick_minute(b) for b in bases})
        rebuilt = f"{','.join(str(m) for m in chosen)} {hr_f} {dom_f} {mon_f} {dow_f}"
        return " ".join([*prefixes, rebuilt]).strip(), jitter_sec

    parts = [p.strip() for p in min_f.split(",") if p.strip()]
    if not parts or not all(p.isdigit() for p in parts):
        return raw_schedule, jitter_sec

    out_mins: List[int] = []
    for p in parts:
        val = int(p) % 60
        if val in ROUND_BANNED_MINUTES or val % 5 == 0 or not _is_slot_valid(val):
            out_mins.append(_pick_minute(val))
        else:
            bucket.append((val, set(plats)))
            out_mins.append(val)

    rebuilt = f"{','.join(str(m) for m in sorted(set(out_mins)))} {hr_f} {dom_f} {mon_f} {dow_f}"
    return " ".join([*prefixes, rebuilt]).strip(), jitter_sec


def transform_sidecars_for_contour(
    src_config_dir: Path,
    dst_config_dir: Path,
    mac_home: str,
    cloud_home: str,
    target_contour: str,
) -> Dict[str, Any]:
    """
    Migrate `sidecars/*/sidecar.json` and `config.json` `sidecars` map:
    - Preserves every sidecar's unique `projectId` (`LESSONS_LEARNED.md` #14).
    - On `cloud_24x7`: forces `enabled: false` on every `mac_local`-classified sidecar so headless
      cloud `agy` can NEVER fire a social/browser wave (`Edge Case #5`).
    - Applies collision-free organic cron jitter to enabled sidecars.
    """
    summary: Dict[str, Any] = {
        "enabled_sidecars": [],
        "disabled_mac_local_sidecars": [],
    }
    occupied: Dict[str, List[Tuple[int, Set[str]]]] = {}
    sc_src = src_config_dir / "sidecars"
    sc_dst = dst_config_dir / "sidecars"
    sidecar_contours: Dict[str, str] = {}

    if sc_src.is_dir():
        sc_dst.mkdir(parents=True, exist_ok=True)
        for sc_dir in sorted(sc_src.iterdir()):
            if not sc_dir.is_dir() or is_forbidden_sync_path(sc_dir)[0]:
                continue
            sj = sc_dir / "sidecar.json"
            if not sj.is_file() or os.path.islink(str(sj)):
                continue
            raw_obj = json.loads(sj.read_text(encoding="utf-8"))
            rewritten_sc = _rewrite_json_tree(raw_obj, mac_home, cloud_home, target_contour)
            prompt_blob = json.dumps(rewritten_sc, ensure_ascii=False)
            contour, _reason = classify_workload(sc_dir.name, prompt_blob)
            sidecar_contours[sc_dir.name] = contour
            plats = detect_social_platforms(f"{sc_dir.name} {prompt_blob}")

            if target_contour == CONTOUR_CLOUD_24X7 and contour != CONTOUR_CLOUD_24X7:
                rewritten_sc["enabled"] = False
                rewritten_sc["contourDisabledReason"] = "mac_local_residential_or_hardware_only"
                summary["disabled_mac_local_sidecars"].append(sc_dir.name)
            else:
                sc_args = rewritten_sc.get("args")
                if isinstance(sc_args, list) and sc_args and isinstance(sc_args[0], str):
                    new_sched, jitter_sec = jitter_cron_schedule(sc_dir.name, sc_args[0], occupied, plats)
                    sc_args[0] = new_sched
                    rewritten_sc["organicJitterSeconds"] = jitter_sec
                if rewritten_sc.get("enabled", True) is not False:
                    summary["enabled_sidecars"].append(sc_dir.name)

            atomic_write_json(sc_dst / sc_dir.name / "sidecar.json", rewritten_sc, mode=0o600)

    cfg_src = src_config_dir / "config.json"
    if cfg_src.is_file() and not os.path.islink(str(cfg_src)):
        raw_cfg = json.loads(cfg_src.read_text(encoding="utf-8"))
        rewritten_cfg = _rewrite_json_tree(raw_cfg, mac_home, cloud_home, target_contour)
        sidecars_map = rewritten_cfg.get("sidecars")
        if isinstance(sidecars_map, dict) and target_contour == CONTOUR_CLOUD_24X7:
            for sc_id, sc_meta in sidecars_map.items():
                if not isinstance(sc_meta, dict):
                    continue
                contour = sidecar_contours.get(sc_id) or classify_workload(sc_id, json.dumps(sc_meta))[0]
                if contour != CONTOUR_CLOUD_24X7:
                    # Preserve `projectId` strictly while disabling execution on cloud_24x7
                    sc_meta["enabled"] = False
        atomic_write_json(dst_config_dir / "config.json", rewritten_cfg, mode=0o600)

    return summary


# ---------------------------------------------------------------------------
# 5. 8-File Fail-Closed Circuit-Breaker OR-Merge + Out-of-Band `tg_join_guard.json`
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class GuardSpec:
    platform_key: str
    relative_path: str
    is_limits_schema: bool = False
    is_platform_map_schema: bool = False
    optional_shared_anchor: str = ""
    reason_key: str = "automationBlockedReason"


EIGHT_CIRCUIT_BREAKER_SPECS: Tuple[GuardSpec, ...] = (
    GuardSpec("twitter", "Projects/social-media/twitter-x/target_creators_and_limits.json", is_limits_schema=True),
    GuardSpec("linkedin", "Projects/social-media/linkedin/target_creators_and_limits.json", is_limits_schema=True),
    GuardSpec("threads", "Projects/social-media/threads/target_creators_and_limits.json", is_limits_schema=True),
    GuardSpec(
        "instagram",
        "Projects/social-media/instagram/target_creators_and_limits.json",
        is_limits_schema=True,
        optional_shared_anchor="threads",
    ),
    GuardSpec(
        "facebook",
        "Projects/social-media/archive/facebook/fb_automation_guard.json",
        reason_key="automationBlockReason",
    ),
    GuardSpec(
        "fb_marketplace",
        "Projects/hcmc-gear-sale/config/fb_marketplace_guard.json",
        reason_key="automationBlockReason",
    ),
    GuardSpec(
        "gear_global",
        "Projects/hcmc-gear-sale/.platform_circuit_breaker.json",
        is_platform_map_schema=True,
        reason_key="reason",
    ),
    GuardSpec("vk", ".config/vk-messenger-guard/guard_state.json", reason_key="reason"),
)

SHARED_IDENTITY_BLAST_GROUPS: Tuple[FrozenSet[str], ...] = (
    frozenset({"threads", "instagram"}),
    frozenset({"facebook", "fb_marketplace", "gear_global"}),
)

# Matches `fb_ban_guard.mjs` line 192 (`META_THREADS_FREEZE_PATH`): freezing Threads/Instagram
# also freezes Facebook & FB Marketplace to protect the shared Meta Accounts Center identity.
DIRECTIONAL_BLAST_LINKS: Tuple[Tuple[FrozenSet[str], FrozenSet[str]], ...] = (
    (frozenset({"threads", "instagram"}), frozenset({"facebook", "fb_marketplace", "gear_global"})),
)


def read_guard_state_fail_closed(
    path: Optional[Path],
    *,
    is_platform_map_schema: bool = False,
) -> Tuple[Optional[Dict[str, Any]], bool, str, bool]:
    """
    Read a circuit-breaker JSON file fail-closed, returning `(obj, is_blocked, reason, had_error)`:
    - Missing / symlink / corrupt JSON / invalid schema -> `(None, True, '<why>', True)`
    - `is_platform_map_schema=True` (`.platform_circuit_breaker.json`): `{}` is valid & unblocked;
      blocked if top-level `automationBlocked` is `True` or any nested `<platform>.automationBlocked`
      is `True` (non-dict entries or non-bool `automationBlocked` fail closed to `True`).
    - Standard guard schema: requires boolean `automationBlocked`.
    """
    if path is None or not path.exists():
        return None, True, "missing_guard_file_fail_closed", True
    if os.path.islink(str(path)):
        return None, True, "symlink_guard_file_fail_closed", True
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None, True, "corrupt_guard_json_fail_closed", True
    if not isinstance(obj, dict):
        return None, True, "invalid_guard_schema_fail_closed", True

    if is_platform_map_schema:
        if "automationBlocked" in obj and not isinstance(obj.get("automationBlocked"), bool):
            return obj, True, "invalid_top_level_automationBlocked_fail_closed", True
        blocked = bool(obj.get("automationBlocked") is True)
        reasons: List[str] = []
        if blocked and obj.get("reason"):
            reasons.append(str(obj["reason"]))
        for k, val in obj.items():
            if k in ("automationBlocked", "reason", "blockedAt", "lastUnlockedAt", "lastUnlockReason"):
                continue
            if not isinstance(val, dict):
                return obj, True, f"invalid_platform_map_entry:{k}", True
            if "automationBlocked" in val and not isinstance(val.get("automationBlocked"), bool):
                return obj, True, f"invalid_nested_automationBlocked:{k}", True
            if val.get("automationBlocked") is True:
                blocked = True
                if val.get("reason"):
                    reasons.append(str(val["reason"]))
        return obj, blocked, (reasons[0] if reasons else ""), False

    if "automationBlocked" not in obj or not isinstance(obj.get("automationBlocked"), bool):
        return obj, True, "missing_boolean_automationBlocked_fail_closed", True
    blocked = bool(obj["automationBlocked"])
    reason = str(
        obj.get("automationBlockedReason")
        or obj.get("automationBlockReason")
        or obj.get("reason")
        or ""
    )
    return obj, blocked, reason, False


def _extract_allowed_ops_if_human_curated(
    obj: Optional[Mapping[str, Any]],
    had_error: bool,
) -> Optional[List[str]]:
    """
    Return `allowedOperationsWhileBlocked` ONLY if the guard file was already validly blocked by a
    non-challenge directive (e.g. Kirill's recruiter DM allowlist on LinkedIn). Returns `None` if
    unblocked, corrupt, or tripped by `challenge_circuit_breaker`.
    """
    if had_error or not isinstance(obj, Mapping) or obj.get("automationBlocked") is not True:
        return None
    blocked_by = str(obj.get("automationBlockedBy") or "").strip().lower()
    if "challenge" in blocked_by or "circuit_breaker" in blocked_by:
        return []
    ops = obj.get("allowedOperationsWhileBlocked")
    if isinstance(ops, list) and all(isinstance(x, str) for x in ops):
        return list(ops)
    return []


def merge_circuit_breaker_guards(
    mac_root: Path,
    cloud_root: Path,
    *,
    kirill_confirmed_unlock: bool = False,
    unlock_platforms: Optional[Set[str]] = None,
    unlock_reason: str = "",
    now_iso: str = "2026-12-17T00:00:00Z",
) -> Dict[str, Dict[str, Any]]:
    """
    Bidirectionally OR-merge all 8 `platform-ban-guard` circuit-breaker files across `mac_root`
    and `cloud_root`:
    - Missing or corrupt JSON on EITHER active side trips `automationBlocked: True` (`Law #4 & #10`).
    - Optional shared-anchor files (`instagram` -> `threads`) inherit the anchor's state when
      uncreated on both sides so `threads` is never false-frozen on sync.
    - Propagates shared-account blast radius (`threads <-> instagram`,
      `facebook <-> fb_marketplace <-> gear_global`, plus `threads/instagram -> facebook` per
      `fb_ban_guard.mjs` `META_THREADS_FREEZE_PATH`) (`Law #9`).
    - Preserves full in-place schemas (`dailyHardLimits`, `hardLimits`, `targetCreators`) and
      intersects `allowedOperationsWhileBlocked` on pre-existing human freezes while forcing `[]`
      on any newly tripped or challenge/corrupt freeze (`Edge Case #2`).
    - Blocks any `True -> False` unlock unless `kirill_confirmed_unlock=True`, explicit
      `unlock_platforms` (`{'twitter'}` or `{'all'}`), and non-empty `unlock_reason` are provided.
    """
    allowed_unlocks: Set[str] = set()
    if kirill_confirmed_unlock:
        if not unlock_platforms or not unlock_reason.strip():
            raise PolicyViolationError(
                "Unlocking automationBlocked requires explicit --unlock-platform (<name|all>) "
                "and non-empty --unlock-reason."
            )
        if "all" in unlock_platforms:
            allowed_unlocks = {s.platform_key for s in EIGHT_CIRCUIT_BREAKER_SPECS}
        else:
            allowed_unlocks = set(unlock_platforms)

    raw_states: Dict[str, Dict[str, Any]] = {}
    blocked_by_platform: Dict[str, bool] = {}
    reason_by_platform: Dict[str, str] = {}

    for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
        mac_path = mac_root / spec.relative_path
        cloud_path = cloud_root / spec.relative_path
        mac_exists = mac_path.exists() or os.path.islink(str(mac_path))
        cloud_exists = cloud_path.exists() or os.path.islink(str(cloud_path))

        if spec.optional_shared_anchor and not mac_exists and not cloud_exists:
            anchor_blocked = blocked_by_platform.get(spec.optional_shared_anchor, True)
            anchor_reason = reason_by_platform.get(spec.optional_shared_anchor, "")
            if anchor_blocked and spec.platform_key in allowed_unlocks:
                anchor_blocked = False
                anchor_reason = ""
            raw_states[spec.platform_key] = {
                "mac_obj": None,
                "cloud_obj": None,
                "should_write": False,
                "had_error": False,
                "pre_blocked_both": False,
                "preserved_ops": [],
            }
            blocked_by_platform[spec.platform_key] = anchor_blocked
            reason_by_platform[spec.platform_key] = anchor_reason
            continue

        mac_obj, mac_blocked, mac_reason, mac_err = read_guard_state_fail_closed(
            mac_path,
            is_platform_map_schema=spec.is_platform_map_schema,
        )
        if not cloud_exists and mac_obj is not None and not mac_err:
            cloud_obj, cloud_blocked, cloud_reason, cloud_err = (
                copy.deepcopy(mac_obj),
                mac_blocked,
                mac_reason,
                False,
            )
        elif not mac_exists and cloud_exists:
            cloud_obj, cloud_blocked, cloud_reason, cloud_err = read_guard_state_fail_closed(
                cloud_path,
                is_platform_map_schema=spec.is_platform_map_schema,
            )
            mac_blocked = True
            mac_err = True
            mac_reason = "missing_mac_guard_file_fail_closed"
        else:
            cloud_obj, cloud_blocked, cloud_reason, cloud_err = read_guard_state_fail_closed(
                cloud_path,
                is_platform_map_schema=spec.is_platform_map_schema,
            )

        was_blocked = mac_blocked or cloud_blocked
        had_err = mac_err or cloud_err
        combined_reason = mac_reason or cloud_reason or "circuit_breaker_tripped"

        mac_ops = _extract_allowed_ops_if_human_curated(mac_obj, mac_err)
        cloud_ops = _extract_allowed_ops_if_human_curated(cloud_obj, cloud_err)
        if not had_err and mac_ops is not None and cloud_ops is not None:
            preserved_ops = [op for op in mac_ops if op in cloud_ops]
            pre_blocked_both = True
        else:
            preserved_ops = []
            pre_blocked_both = False

        if was_blocked and spec.platform_key in allowed_unlocks and not had_err:
            final_blocked = False
            combined_reason = ""
        else:
            final_blocked = was_blocked

        raw_states[spec.platform_key] = {
            "mac_obj": mac_obj,
            "cloud_obj": cloud_obj,
            "should_write": True,
            "had_error": had_err,
            "pre_blocked_both": pre_blocked_both,
            "preserved_ops": preserved_ops,
        }
        blocked_by_platform[spec.platform_key] = final_blocked
        reason_by_platform[spec.platform_key] = combined_reason

    # Law #9: Symmetric shared-account blast-radius propagation
    for group in SHARED_IDENTITY_BLAST_GROUPS:
        if any(blocked_by_platform.get(p, False) for p in group):
            src_reasons = [
                reason_by_platform[p]
                for p in sorted(group)
                if blocked_by_platform.get(p) and reason_by_platform.get(p)
            ]
            propagated_reason = src_reasons[0] if src_reasons else "shared_account_blast_radius_freeze"
            for p in group:
                if p not in allowed_unlocks:
                    if not blocked_by_platform.get(p, False):
                        raw_states[p]["pre_blocked_both"] = False
                        raw_states[p]["preserved_ops"] = []
                    blocked_by_platform[p] = True
                    if not reason_by_platform.get(p):
                        reason_by_platform[p] = f"linked_account_freeze:{propagated_reason}"

    # Law #9: Directional Meta Accounts Center propagation (`threads/instagram -> facebook/marketplace`)
    for src_group, dst_group in DIRECTIONAL_BLAST_LINKS:
        if any(blocked_by_platform.get(p, False) for p in src_group):
            src_reasons = [
                reason_by_platform[p]
                for p in sorted(src_group)
                if blocked_by_platform.get(p) and reason_by_platform.get(p)
            ]
            propagated_reason = src_reasons[0] if src_reasons else "shared_meta_threads_freeze"
            for dst_p in dst_group:
                if dst_p not in allowed_unlocks:
                    if not blocked_by_platform.get(dst_p, False):
                        raw_states[dst_p]["pre_blocked_both"] = False
                        raw_states[dst_p]["preserved_ops"] = []
                    blocked_by_platform[dst_p] = True
                    if not reason_by_platform.get(dst_p):
                        reason_by_platform[dst_p] = f"shared_meta_freeze:{propagated_reason}"

    results: Dict[str, Dict[str, Any]] = {}
    for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
        st = raw_states[spec.platform_key]
        final_blocked = blocked_by_platform[spec.platform_key]
        final_reason = reason_by_platform[spec.platform_key]

        if not st["should_write"]:
            results[spec.platform_key] = {
                "automationBlocked": final_blocked,
                "reason": final_reason if final_blocked else "",
                "inheritedFrom": spec.optional_shared_anchor,
            }
            continue

        mac_obj = st["mac_obj"]
        cloud_obj = st["cloud_obj"]
        allowed_ops = st["preserved_ops"] if (final_blocked and st["pre_blocked_both"]) else []

        for side_root, existing_obj in ((mac_root, mac_obj), (cloud_root, cloud_obj)):
            target_path = side_root / spec.relative_path
            base: Dict[str, Any] = copy.deepcopy(existing_obj or mac_obj or cloud_obj or {})

            if spec.is_platform_map_schema:
                if final_blocked:
                    fb_entry = dict(base.get("facebook")) if isinstance(base.get("facebook"), dict) else {}
                    fb_entry["automationBlocked"] = True
                    fb_entry["platform"] = "facebook"
                    fb_entry["reason"] = final_reason or "circuit_breaker_tripped"
                    fb_entry.setdefault("blockedAt", now_iso)
                    base["facebook"] = fb_entry
                elif spec.platform_key in allowed_unlocks:
                    base.pop("automationBlocked", None)
                    for k in list(base.keys()):
                        if isinstance(base.get(k), dict) and base[k].get("automationBlocked") is True:
                            base[k]["automationBlocked"] = False
                            base[k]["lastUnlockedAt"] = now_iso
                            base[k]["lastUnlockReason"] = unlock_reason.strip()
                atomic_write_json(target_path, base, mode=0o600)
                continue

            if spec.is_limits_schema:
                limits = dict(base.get("dailyHardLimits") or {})
                limits.setdefault("maxFollowsPerDay", 0)
                limits.setdefault("maxUnfollowsPerDay", 0)
                limits["tripleTouchRetired"] = True
                if spec.platform_key == "threads":
                    limits.setdefault("maxOutboundCreatorRepliesPerDay", 0)
                base["dailyHardLimits"] = limits

            base["automationBlocked"] = final_blocked
            if final_blocked:
                base["allowedOperationsWhileBlocked"] = allowed_ops
                r_key = spec.reason_key
                base[r_key] = final_reason or "circuit_breaker_tripped"
                if r_key == "reason":
                    base.setdefault("blockedAt", now_iso)
                else:
                    base.setdefault("automationBlockedAt", now_iso)
            else:
                if spec.platform_key in allowed_unlocks:
                    base["lastUnlockedAt"] = now_iso
                    base["lastUnlockReason"] = unlock_reason.strip()
                    for rk in ("reason", "automationBlockedReason", "automationBlockReason"):
                        if rk in base:
                            base[rk] = None

            atomic_write_json(target_path, base, mode=0o600)

        results[spec.platform_key] = {
            "automationBlocked": final_blocked,
            "reason": final_reason if final_blocked else "",
        }

    return results


def merge_tg_join_guard_files(
    mac_guard_path: Path,
    cloud_guard_path: Path,
    *,
    kirill_confirmed_unlock: bool = False,
    unlock_reason: str = "",
) -> Dict[str, Any]:
    """
    Out-of-band merge for `tg_join_guard.json` (`Edge Case #1`):
    - Strictly validates `path.name == 'tg_join_guard.json'` and `not os.path.islink(path)`
      so raw `tdlib_data/database/td.binlog` is NEVER touched or copied.
    - Unions `joinTimestamps` (retaining last 7 days / max 200 entries), takes `max(blockedUntilEpoch)`,
      and OR-merges `automationBlocked` fail-closed.
    """
    for p in (mac_guard_path, cloud_guard_path):
        if p.name != "tg_join_guard.json":
            raise PolicyViolationError(f"Expected filename 'tg_join_guard.json', got '{p.name}'.")
        if os.path.islink(str(p)):
            raise PolicyViolationError(f"Symlink rejected for tg_join_guard.json: '{p}'.")

    def _load_one(path: Path, allow_missing: bool) -> Tuple[bool, float, List[float], bool]:
        if not path.exists():
            if allow_missing:
                return False, 0.0, [], False
            return True, 0.0, [], True
        try:
            obj = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(obj, dict) or not isinstance(obj.get("automationBlocked"), bool):
                return True, 0.0, [], True
            blocked = bool(obj["automationBlocked"])
            until = float(obj.get("blockedUntilEpoch") or 0.0)
            ts_raw = obj.get("joinTimestamps") or []
            if not isinstance(ts_raw, list):
                return True, until, [], True
            ts = [float(x) for x in ts_raw if isinstance(x, (int, float))]
            return blocked, until, ts, False
        except Exception:
            return True, 0.0, [], True

    both_missing = not mac_guard_path.exists() and not cloud_guard_path.exists()
    if both_missing:
        merged = {
            "automationBlocked": False,
            "blockedUntilEpoch": 0,
            "joinTimestamps": [],
        }
        atomic_write_json(mac_guard_path, merged, mode=0o600)
        atomic_write_json(cloud_guard_path, merged, mode=0o600)
        return merged

    m_b, m_u, m_ts, m_corrupt = _load_one(mac_guard_path, allow_missing=cloud_guard_path.exists())
    c_b, c_u, c_ts, c_corrupt = _load_one(cloud_guard_path, allow_missing=mac_guard_path.exists())

    union_ts = sorted({round(x, 6) for x in [*m_ts, *c_ts]})[-200:]
    max_until = max(m_u, c_u)
    blocked = m_b or c_b or m_corrupt or c_corrupt
    if blocked and kirill_confirmed_unlock and not (m_corrupt or c_corrupt):
        if not unlock_reason.strip():
            raise PolicyViolationError("Unlocking tg_join_guard.json requires non-empty --unlock-reason.")
        blocked = False
        max_until = 0.0

    merged_payload: Dict[str, Any] = {
        "automationBlocked": blocked,
        "blockedUntilEpoch": int(max_until) if max_until == int(max_until) else max_until,
        "joinTimestamps": union_ts,
    }
    if not blocked and kirill_confirmed_unlock and unlock_reason.strip():
        merged_payload["lastUnlockReason"] = unlock_reason.strip()

    atomic_write_json(mac_guard_path, merged_payload, mode=0o600)
    atomic_write_json(cloud_guard_path, merged_payload, mode=0o600)
    return merged_payload


def sync_gemini_config_tree(
    src_config_dir: Path,
    dst_config_dir: Path,
    *,
    mac_home: str,
    cloud_home: str,
    target_contour: str,
    dst_cli_dir: Optional[Path] = None,
    cloud_state_dir: str = "/var/lib/antigravity-cloud",
    tdlib_topology: str = "per_host_qr",
) -> Dict[str, Any]:
    """
    Synchronize `~/.gemini/config` (`GEMINI.md`, `skills`, `hooks`, `hooks.json`, `mcp_config.json`,
    `projects`, `sidecars`, `config.json`) cleanly to `dst_config_dir` for `target_contour`.
    Validates `< 20,000`-byte cap on every `GEMINI.md` / `AGENTS.md` both before and after rewrite.
    """
    dst_config_dir.mkdir(parents=True, exist_ok=True)
    summary: Dict[str, Any] = {
        "target_contour": target_contour,
        "rule_files_checked": [],
        "skills_synced": [],
        "included_mcps": [],
        "excluded_mcps": [],
        "enabled_sidecars": [],
        "disabled_mac_local_sidecars": [],
        "projects_synced": 0,
    }

    text_exts = {".md", ".json", ".mjs", ".js", ".py", ".sh", ".toml", ".yaml", ".yml"}

    def _copy_safe_tree(src: Path, dst: Path) -> None:
        for item in sorted(src.iterdir()):
            if is_forbidden_sync_path(item)[0]:
                continue
            target = dst / item.name
            if item.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                _copy_safe_tree(item, target)
            elif item.is_file():
                raw_bytes = item.read_bytes()
                validate_rule_file_size(item, raw_bytes)
                if item.suffix.lower() in text_exts:
                    raw_txt = raw_bytes.decode("utf-8", errors="replace")
                    rewritten_txt = rewrite_text_for_contour(raw_txt, mac_home, cloud_home, target_contour)
                    rewritten_bytes = rewritten_txt.encode("utf-8")
                    validate_rule_file_size(target, rewritten_bytes)
                    atomic_write_bytes(target, rewritten_bytes, mode=0o644)
                else:
                    atomic_write_bytes(target, raw_bytes, mode=0o644)
                if item.name in RULE_FILENAMES:
                    summary["rule_files_checked"].append(
                        {"file": str(item.relative_to(src_config_dir)), "bytes": len(target.read_bytes())}
                    )

    for entry in sorted(src_config_dir.iterdir()):
        if entry.name in ("mcp_config.json", "hooks.json", "projects", "sidecars", "sidecars_disabled", "config.json"):
            continue
        if is_forbidden_sync_path(entry)[0]:
            continue
        dst_entry = dst_config_dir / entry.name
        if entry.is_dir():
            dst_entry.mkdir(parents=True, exist_ok=True)
            _copy_safe_tree(entry, dst_entry)
            if entry.name == "skills":
                summary["skills_synced"] = sorted(
                    d.name for d in dst_entry.iterdir() if d.is_dir() and (d / "SKILL.md").is_file()
                )
        elif entry.is_file():
            raw_bytes = entry.read_bytes()
            validate_rule_file_size(entry, raw_bytes)
            if entry.suffix.lower() in text_exts:
                rewritten_txt = rewrite_text_for_contour(
                    raw_bytes.decode("utf-8", errors="replace"),
                    mac_home,
                    cloud_home,
                    target_contour,
                )
                out_bytes = rewritten_txt.encode("utf-8")
                validate_rule_file_size(dst_entry, out_bytes)
                atomic_write_bytes(dst_entry, out_bytes, mode=0o644)
            else:
                atomic_write_bytes(dst_entry, raw_bytes, mode=0o644)
            if entry.name in RULE_FILENAMES:
                summary["rule_files_checked"].append({"file": entry.name, "bytes": len(dst_entry.read_bytes())})

    # Hooks (`hooks.json`)
    hooks_src = src_config_dir / "hooks.json"
    raw_hooks = json.loads(hooks_src.read_text(encoding="utf-8")) if hooks_src.is_file() else {}
    contour_hooks = build_contour_hooks_config(raw_hooks, mac_home, cloud_home, target_contour)
    atomic_write_json(dst_config_dir / "hooks.json", contour_hooks, mode=0o600)

    # MCP config (`mcp_config.json` + optional CLI mirror)
    mcp_src = src_config_dir / "mcp_config.json"
    if mcp_src.is_file() and not os.path.islink(str(mcp_src)):
        raw_mcp = json.loads(mcp_src.read_text(encoding="utf-8"))
        migrated_mcp, inc, exc = build_contour_mcp_config(
            raw_mcp,
            mac_home=mac_home,
            cloud_home=cloud_home,
            target_contour=target_contour,
            cloud_state_dir=cloud_state_dir,
            tdlib_topology=tdlib_topology,
        )
        summary["included_mcps"] = inc
        summary["excluded_mcps"] = exc
        atomic_write_json(dst_config_dir / "mcp_config.json", migrated_mcp, mode=0o600)
        if dst_cli_dir is not None:
            dst_cli_dir.mkdir(parents=True, exist_ok=True)
            atomic_write_json(dst_cli_dir / "mcp_config.json", migrated_mcp, mode=0o600)

    # Projects (`projects/*.json`)
    proj_src = src_config_dir / "projects"
    if proj_src.is_dir():
        proj_dst = dst_config_dir / "projects"
        proj_dst.mkdir(parents=True, exist_ok=True)
        for jf in sorted(proj_src.glob("*.json")):
            if os.path.islink(str(jf)):
                continue
            obj = json.loads(jf.read_text(encoding="utf-8"))
            rewritten_proj = _rewrite_json_tree(obj, mac_home, cloud_home, target_contour)
            atomic_write_json(proj_dst / jf.name, rewritten_proj, mode=0o600)
            summary["projects_synced"] += 1

    # Sidecars (`sidecars/*/sidecar.json` + `config.json`)
    sc_summary = transform_sidecars_for_contour(
        src_config_dir=src_config_dir,
        dst_config_dir=dst_config_dir,
        mac_home=mac_home,
        cloud_home=cloud_home,
        target_contour=target_contour,
    )
    summary.update(sc_summary)
    return summary
