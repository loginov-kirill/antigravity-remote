#!/usr/bin/env python3
"""
Non-macOS MCPs, Global Anti-Ban Hooks & Scheduled Sidecars Migration Utility
(`mcp_sidecar_migrator.py`).

Rewrites macOS Antigravity configurations cleanly for Linux 24/7 cloud hosts
(Netcup RS 4000/8000, Contabo, Hetzner Ubuntu 24.04):
1. `mcp_config.json` -> Linux `~/.gemini/config/mcp_config.json` & `~/.gemini/antigravity-cli/mcp_config.json`:
   - Rewrites `<mac_home>` -> `<linux_home>` across `command`, `args`, `cwd`, and `env`
   - Normalizes macOS binary paths (`<mac_home>/.local/bin/node` & `/opt/homebrew/bin/node` -> `/usr/bin/node`,
     `/opt/homebrew/bin/npx` -> `/usr/bin/npx`, `/opt/homebrew/bin/uvx` -> `<linux_home>/.local/bin/uvx`)
   - Excludes strictly macOS-hardware MCPs (`iphone` USB WebDriverAgent requiring Xcode `DEVELOPER_DIR`)
   - Injects Linux cloud data directory & CDP `:9222` / fail-closed Chrome launcher environment variables
     into `lifelog`, `day_copilot`, `google_flow`, and `telegram` (TDLib RPC).
2. `hooks.json` -> Linux `~/.gemini/config/hooks.json`:
   - Rewrites `<mac_home>` -> `<linux_home>` and macOS `node` paths -> `/usr/bin/node`
   - Registers & enables the global `platform-ban-guard` `PreToolUse` hook (`platform_ban_guard_hook.mjs`)
     across all file-writing tools (`edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file`)
     without mutating tracked git files inside `Projects/social-media`.
3. `projects/*.json` & `sidecars/*/sidecar.json`:
   - Rewrites `<mac_home>` -> `<linux_home>` and filters out macOS-only Apple Health sidecars (`daily-health-sync`).
4. `cognee-memory/{run_mcp.sh,nightly_sync.sh}`:
   - Replaces macOS `DYLD_FALLBACK_LIBRARY_PATH` and BSD `stat -f%z` with Linux-compatible equivalents.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
import re
import shutil
from pathlib import Path
from typing import Any, Dict, List, Set, Tuple


MACOS_ONLY_MCP_SERVERS: Set[str] = {"iphone"}
# Created by deploy_cloud_ops_addons.sh. Must match day-copilot-cloud.service.
CLOUD_COGNEE_REPLICA_VIEW_DIR = "/opt/agy-cloud-ops/cognee-replica-view"
MACOS_ONLY_SIDECARS: Set[str] = {"daily-health-sync"}
_ORGANIC_MINUTES: Tuple[int, ...] = tuple(m for m in range(1, 60) if m % 5 != 0)


def _jitter_round_sidecar_cron(sidecar_id: str, raw_sched: str, used_slots: Set[Tuple[str, int]]) -> str:
    """Shift exact `:00`, `:15`, `:30`, `:45`, multiple-of-5, or `*/N` step cron minutes onto collision-free organic minutes."""
    prefixes: List[str] = []
    cron_tokens: List[str] = []
    for tok in raw_sched.strip().split():
        if tok.startswith(("CRON_TZ=", "TZ=")):
            prefixes.append(tok)
        else:
            cron_tokens.append(tok)
    if len(cron_tokens) != 5:
        return raw_sched
    min_f, hr_f, dom_f, mon_f, dow_f = cron_tokens
    seed = int.from_bytes(hashlib.sha256(sidecar_id.encode("utf-8")).digest()[:4], "big")

    def _pick(base_val: int) -> int:
        ranked = sorted(_ORGANIC_MINUTES, key=lambda m: (abs(m - ((base_val + (seed % 7) + 3) % 60)), m))
        for cand in ranked:
            if (hr_f, cand) not in used_slots:
                used_slots.add((hr_f, cand))
                return cand
        fallback = ranked[0]
        used_slots.add((hr_f, fallback))
        return fallback

    if min_f.startswith("*/"):
        try:
            step = max(1, int(min_f.split("/", 1)[1]))
        except ValueError:
            step = 30
        eff_step = max(12, step)
        bases = list(range(3, 60, eff_step))[:5]
        out_step_mins = sorted({_pick(b) for b in bases})
        rebuilt_step = f"{','.join(str(x) for x in out_step_mins)} {hr_f} {dom_f} {mon_f} {dow_f}"
        return (" ".join([*prefixes, rebuilt_step])).strip()

    parts = [p.strip() for p in min_f.split(",") if p.strip()]
    if not parts or not all(p.isdigit() for p in parts):
        return raw_sched
    out_mins: List[int] = []
    for p in parts:
        val = int(p)
        if val % 5 == 0 or (hr_f, val) in used_slots:
            out_mins.append(_pick(val))
        else:
            used_slots.add((hr_f, val))
            out_mins.append(val)
    rebuilt = f"{','.join(str(x) for x in sorted(set(out_mins)))} {hr_f} {dom_f} {mon_f} {dow_f}"
    return (" ".join([*prefixes, rebuilt])).strip()


def _rewrite_str(
    val: str,
    mac_home: str,
    linux_home: str,
    is_command_field: bool = False,
) -> str:
    s = val
    if mac_home:
        s = s.replace(f"{mac_home}/.local/bin/node", "/usr/bin/node")
        s = s.replace(f"{mac_home}/.local/bin/npx", "/usr/bin/npx")
        s = s.replace(mac_home, linux_home)
    s = s.replace("/opt/homebrew/bin/node", "/usr/bin/node")
    s = s.replace("/usr/local/bin/node", "/usr/bin/node")
    s = s.replace("/opt/homebrew/bin/npx", "/usr/bin/npx")
    s = s.replace("/opt/homebrew/bin/uvx", f"{linux_home}/.local/bin/uvx")
    s = s.replace("/opt/homebrew/bin/python3", "/usr/bin/python3")
    if is_command_field and s == "node":
        return "/usr/bin/node"
    return s


def _rewrite_value(obj: Any, mac_home: str, linux_home: str, is_command: bool = False) -> Any:
    if isinstance(obj, str):
        return _rewrite_str(obj, mac_home, linux_home, is_command_field=is_command)
    if isinstance(obj, list):
        return [_rewrite_value(x, mac_home, linux_home, is_command=False) for x in obj]
    if isinstance(obj, dict):
        out: Dict[str, Any] = {}
        for k, v in obj.items():
            out[k] = _rewrite_value(v, mac_home, linux_home, is_command=(k == "command"))
        return out
    return obj


def transform_mcp_config(
    raw_config: Dict[str, Any],
    mac_home: str,
    linux_home: str,
    cloud_state_dir: str = "/var/lib/antigravity-cloud",
    excluded_mcps: Set[str] = MACOS_ONLY_MCP_SERVERS,
) -> Dict[str, Any]:
    """Rewrite `mcp_config.json` for Linux without mutating the input dict."""
    cfg = copy.deepcopy(raw_config)
    has_wrapper = "mcpServers" in cfg and isinstance(cfg["mcpServers"], dict)
    servers_in: Dict[str, Any] = cfg["mcpServers"] if has_wrapper else cfg
    servers_out: Dict[str, Any] = {}

    failclosed_chrome = f"{linux_home}/Projects/antigravity-remote/cloud-hetzner/chrome_failclosed_launcher.sh"

    for name, entry in servers_in.items():
        if name in excluded_mcps or not isinstance(entry, dict):
            continue
        cmd_str = str(entry.get("command") or "")
        args_joined = " ".join(str(a) for a in (entry.get("args") or []))
        if "iphone_mcp" in cmd_str or "iphone_mcp" in args_joined:
            continue

        rewritten: Dict[str, Any] = _rewrite_value(entry, mac_home, linux_home)
        env = dict(rewritten.get("env") or {})
        env.pop("DEVELOPER_DIR", None)
        env.pop("DYLD_FALLBACK_LIBRARY_PATH", None)

        if name == "lifelog":
            env.setdefault("LIFELOG_APP_SUPPORT_DIR", f"{cloud_state_dir}/lifelog")
            env.setdefault("LIFELOG_API_URL", "http://127.0.0.1:17420")
        elif name == "day_copilot":
            env.setdefault("DAY_COPILOT_DATA_DIR", f"{cloud_state_dir}/day-copilot")
            env.setdefault("LIFELOG_DB_PATH", f"{cloud_state_dir}/lifelog/lifelog.sqlite")
            env.setdefault("LIFELOG_AUTH_TOKEN_PATH", f"{cloud_state_dir}/lifelog/auth_token.txt")
            env.setdefault("ANTIGRAVITY_BRIDGE_URL", "http://127.0.0.1:17389")
            env.setdefault("LIFELOG_API_URL", "http://127.0.0.1:17420")
            # Entity dossiers read the Cognee replica through a view that holds prepared docs only.
            # COGNEE_MEMORY_DIR is the writable knob (ledger sync, hygiene), so it never reaches
            # the cloud node, where the index is a read-only copy pushed from the Mac.
            env["DAY_COPILOT_COGNEE_REPLICA_DIR"] = CLOUD_COGNEE_REPLICA_VIEW_DIR
            env.pop("COGNEE_MEMORY_DIR", None)
        elif name == "google_flow":
            env.setdefault("FLOW_CDP_PORT", "9222")
            env.setdefault("DISPLAY", ":99")
            env["FLOW_CHROME_EXECUTABLE"] = failclosed_chrome
        elif name == "telegram":
            env.setdefault("TDLIB_RPC_ENABLED", "1")
        elif name in (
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
            "travel_booking",
        ):
            env.setdefault("FLOW_CDP_PORT", "9222")
            env.setdefault("DISPLAY", ":99")
            env["FLOW_CHROME_EXECUTABLE"] = failclosed_chrome

        if env:
            rewritten["env"] = env
        servers_out[name] = rewritten

    if has_wrapper:
        cfg["mcpServers"] = servers_out
        return cfg
    return servers_out


def transform_hooks_config(
    raw_hooks: Dict[str, Any],
    mac_home: str,
    linux_home: str,
) -> Dict[str, Any]:
    """Rewrite `hooks.json` for Linux and enforce global `platform-ban-guard` `PreToolUse` hook."""
    rewritten: Dict[str, Any] = _rewrite_value(copy.deepcopy(raw_hooks), mac_home, linux_home)

    # Normalize bare `node /...` commands inside hook strings to `/usr/bin/node /...`
    def _fix_hook_cmds(node: Any) -> Any:
        if isinstance(node, dict):
            out = {}
            for k, v in node.items():
                if k == "command" and isinstance(v, str):
                    s = re.sub(r"^node\s+", "/usr/bin/node ", v.strip())
                    out[k] = s
                else:
                    out[k] = _fix_hook_cmds(v)
            return out
        if isinstance(node, list):
            return [_fix_hook_cmds(x) for x in node]
        return node

    rewritten = _fix_hook_cmds(rewritten)

    # Law #10: Ensure global `platform-ban-guard` PreToolUse hook is registered & enabled on Linux
    rewritten["platform-ban-guard"] = {
        "enabled": True,
        "PreToolUse": [
            {
                "matcher": "edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file",
                "hooks": [
                    {
                        "type": "command",
                        "command": f"/usr/bin/node {linux_home}/Projects/social-media/scripts/platform_ban_guard_hook.mjs",
                        "timeout": 5,
                    }
                ],
            }
        ],
    }
    return rewritten


def patch_cognee_shell_script(script_text: str, mac_home: str, linux_home: str) -> str:
    """Rewrite macOS `DYLD_FALLBACK_LIBRARY_PATH` and BSD `stat -f%z` in Cognee shell scripts."""
    txt = _rewrite_str(script_text, mac_home, linux_home)
    txt = re.sub(
        r"^export\s+DYLD_FALLBACK_LIBRARY_PATH=.*$",
        "# DYLD_FALLBACK_LIBRARY_PATH omitted on Linux (uses standard ELF rpath / libpq)",
        txt,
        flags=re.MULTILINE,
    )
    txt = txt.replace(
        'stat -f%z "$LOG_FILE" 2>/dev/null',
        'stat -c%s "$LOG_FILE" 2>/dev/null || stat -f%z "$LOG_FILE" 2>/dev/null',
    )
    return txt


def migrate_gemini_config_tree(
    src_config_dir: Path,
    dst_config_dir: Path,
    mac_home: str,
    linux_home: str,
    dst_cli_dir: Path | None = None,
    cloud_state_dir: str = "/var/lib/antigravity-cloud",
) -> Dict[str, Any]:
    """Migrate a full `~/.gemini/config` tree (MCPs, hooks, projects, sidecars) into `dst_config_dir`."""
    dst_config_dir.mkdir(parents=True, exist_ok=True)
    summary: Dict[str, Any] = {
        "migrated_mcps": [],
        "excluded_mcps": [],
        "migrated_sidecars": [],
        "excluded_sidecars": [],
        "migrated_projects": 0,
        "hooks_migrated": False,
    }

    # Copy non-rewritten directories/files first (GEMINI.md, skills, hooks/*.mjs, config.json)
    for item in src_config_dir.iterdir():
        if item.name in ("mcp_config.json", "hooks.json", "projects", "sidecars", "browser_recordings"):
            continue
        if item.name.endswith(".lock"):
            continue
        target = dst_config_dir / item.name
        if item.is_dir():
            shutil.copytree(item, target, dirs_exist_ok=True)
        elif item.is_file():
            txt_exts = {".md", ".json", ".mjs", ".js", ".py", ".sh", ".toml", ".yaml", ".yml"}
            if item.suffix.lower() in txt_exts:
                raw_txt = item.read_text(encoding="utf-8", errors="replace")
                target.write_text(_rewrite_str(raw_txt, mac_home, linux_home), encoding="utf-8")
            else:
                shutil.copy2(item, target)

    # 1. MCP Config (`mcp_config.json` + mirror to `~/.gemini/antigravity-cli/mcp_config.json`)
    mcp_src = src_config_dir / "mcp_config.json"
    if mcp_src.is_file():
        raw_mcp = json.loads(mcp_src.read_text(encoding="utf-8"))
        orig_servers = raw_mcp.get("mcpServers", raw_mcp)
        migrated_mcp = transform_mcp_config(
            raw_mcp,
            mac_home=mac_home,
            linux_home=linux_home,
            cloud_state_dir=cloud_state_dir,
        )
        new_servers = migrated_mcp.get("mcpServers", migrated_mcp)
        summary["migrated_mcps"] = sorted(new_servers.keys())
        summary["excluded_mcps"] = sorted(set(orig_servers.keys()) - set(new_servers.keys()))

        mcp_json_text = json.dumps(migrated_mcp, indent=2, ensure_ascii=False) + "\n"
        out_mcp = dst_config_dir / "mcp_config.json"
        out_mcp.write_text(mcp_json_text, encoding="utf-8")
        os.chmod(out_mcp, 0o600)

        if dst_cli_dir is not None:
            dst_cli_dir.mkdir(parents=True, exist_ok=True)
            cli_mcp = dst_cli_dir / "mcp_config.json"
            cli_mcp.write_text(mcp_json_text, encoding="utf-8")
            os.chmod(cli_mcp, 0o600)

    # 2. Global Hooks (`hooks.json` + mandatory `platform-ban-guard` PreToolUse hook)
    hooks_src = src_config_dir / "hooks.json"
    raw_hooks = json.loads(hooks_src.read_text(encoding="utf-8")) if hooks_src.is_file() else {}
    migrated_hooks = transform_hooks_config(raw_hooks, mac_home=mac_home, linux_home=linux_home)
    (dst_config_dir / "hooks.json").write_text(
        json.dumps(migrated_hooks, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    summary["hooks_migrated"] = True

    # 3. Projects (`projects/*.json`)
    proj_src = src_config_dir / "projects"
    if proj_src.is_dir():
        proj_dst = dst_config_dir / "projects"
        proj_dst.mkdir(parents=True, exist_ok=True)
        for jf in sorted(proj_src.glob("*.json")):
            obj = json.loads(jf.read_text(encoding="utf-8"))
            rewritten_proj = _rewrite_value(obj, mac_home, linux_home)
            (proj_dst / jf.name).write_text(
                json.dumps(rewritten_proj, indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            summary["migrated_projects"] += 1

    # 4. Scheduled Sidecars (`sidecars/*/sidecar.json`) with organic non-round minute jitter (Global Rule 1)
    sc_src = src_config_dir / "sidecars"
    if sc_src.is_dir():
        sc_dst = dst_config_dir / "sidecars"
        sc_dst.mkdir(parents=True, exist_ok=True)
        used_slots: Set[tuple[str, int]] = set()
        for sc_dir in sorted(sc_src.iterdir()):
            if not sc_dir.is_dir():
                continue
            if sc_dir.name in MACOS_ONLY_SIDECARS:
                summary["excluded_sidecars"].append(sc_dir.name)
                continue
            sj = sc_dir / "sidecar.json"
            if not sj.is_file():
                continue
            obj = json.loads(sj.read_text(encoding="utf-8"))
            rewritten_sc = _rewrite_value(obj, mac_home, linux_home)
            sc_args = rewritten_sc.get("args")
            if isinstance(sc_args, list) and len(sc_args) >= 2 and isinstance(sc_args[0], str):
                sc_args[0] = _jitter_round_sidecar_cron(sc_dir.name, sc_args[0], used_slots)
            target_dir = sc_dst / sc_dir.name
            target_dir.mkdir(parents=True, exist_ok=True)
            (target_dir / "sidecar.json").write_text(
                json.dumps(rewritten_sc, indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            summary["migrated_sidecars"].append(sc_dir.name)

    return summary


def patch_cognee_directory(cognee_dir: Path, mac_home: str, linux_home: str) -> List[str]:
    patched: List[str] = []
    if not cognee_dir.is_dir():
        return patched
    for fname in ("run_mcp.sh", "nightly_sync.sh"):
        fpath = cognee_dir / fname
        if fpath.is_file():
            orig = fpath.read_text(encoding="utf-8", errors="replace")
            updated = patch_cognee_shell_script(orig, mac_home=mac_home, linux_home=linux_home)
            if updated != orig:
                fpath.write_text(updated, encoding="utf-8")
                os.chmod(fpath, 0o755)
                patched.append(fname)
    # Cognee reads its storage roots from `.env`. Left with the macOS home prefix, the
    # Linux copy cannot open its own databases and every recall fails.
    env_path = cognee_dir / ".env"
    if env_path.is_file():
        orig = env_path.read_text(encoding="utf-8", errors="replace")
        updated = _rewrite_str(orig, mac_home, linux_home)
        if updated != orig:
            env_path.write_text(updated, encoding="utf-8")
            patched.append(".env")
    return patched


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Migrate macOS Antigravity MCPs, Hooks & Sidecars for Linux 24/7 Cloud")
    p.add_argument("--src-config", required=True, help="Source ~/.gemini/config directory")
    p.add_argument("--dst-config", required=True, help="Destination ~/.gemini/config directory")
    p.add_argument("--dst-cli-dir", default="", help="Optional ~/.gemini/antigravity-cli directory to mirror mcp_config.json")
    p.add_argument("--cognee-dir", default="", help="Optional cognee-memory directory to patch shell wrappers")
    p.add_argument("--mac-home", required=True, help="Source macOS $HOME prefix to rewrite")
    p.add_argument("--linux-home", required=True, help="Target Linux $HOME prefix")
    p.add_argument("--cloud-state-dir", default="/var/lib/antigravity-cloud")
    return p.parse_args()


def main() -> int:
    args = parse_args()
    summary = migrate_gemini_config_tree(
        src_config_dir=Path(args.src_config),
        dst_config_dir=Path(args.dst_config),
        mac_home=args.mac_home.rstrip("/"),
        linux_home=args.linux_home.rstrip("/"),
        dst_cli_dir=Path(args.dst_cli_dir) if args.dst_cli_dir else None,
        cloud_state_dir=args.cloud_state_dir.rstrip("/"),
    )
    if args.cognee_dir:
        summary["patched_cognee_scripts"] = patch_cognee_directory(
            Path(args.cognee_dir),
            mac_home=args.mac_home.rstrip("/"),
            linux_home=args.linux_home.rstrip("/"),
        )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
