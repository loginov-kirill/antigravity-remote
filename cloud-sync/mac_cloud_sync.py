#!/usr/bin/env python3
"""
Unified MacBook <-> 24/7 Cloud Runtime Partitioner & Ecosystem Sync Orchestrator
(`cloud-sync/mac_cloud_sync.py`).

Commands:
- `audit`: Inspects local MCPs, scheduled sidecars, `GEMINI.md` / `AGENTS.md` byte sizes (`< 20,000`),
  8 circuit-breaker guard files, TDLib key fingerprint, and `cron_leader_fence.json`.
- `sync`: Synchronizes rules (`GEMINI.md`), `skills`, `hooks.json`, contour-filtered `mcp_config.json`
  and `sidecars`, 8 circuit-breaker guard JSONs + out-of-band `tg_join_guard.json`, bidirectional
  WAL-safe `lifelog.sqlite` task state + semantic deduplication, and code repositories (`openrsync`
  with `--no-links` and hard `tdlib_data` / cookie exclusions).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Mapping, Optional, Sequence, Set, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from runtime_contour_policy import (  # noqa: E402
    CONTOUR_CLOUD_24X7,
    CONTOUR_MAC_LOCAL,
    EIGHT_CIRCUIT_BREAKER_SPECS,
    MAX_RULE_FILE_BYTES,
    RULE_FILENAMES,
    PolicyViolationError,
    assert_no_cdp_port_forwarding,
    assert_safe_sync_path,
    atomic_write_bytes,
    atomic_write_json,
    build_rsync_exclude_args,
    classify_mcp_server,
    classify_workload,
    compute_canonical_sha256,
    is_forbidden_sync_path,
    merge_circuit_breaker_guards,
    merge_tg_join_guard_files,
    read_guard_state_fail_closed,
    rewrite_text_for_contour,
    sync_gemini_config_tree,
    validate_rule_file_size,
)
from task_state_dedup import (  # noqa: E402
    reconcile_lifelog_databases,
    snapshot_sqlite_readonly,
    update_leader_fence,
    verify_leader_fence_state,
)
from tdlib_rpc_gateway import (  # noqa: E402
    compute_local_tdlib_key_fingerprint,
    verify_tdlib_isolation,
)


DEFAULT_CLOUD_SAFE_REPOS: Tuple[str, ...] = (
    "antigravity-remote",
    "lifelog",
    "day-copilot",
    "social-media",
    "telegram-tdlib-manager",
    "travel-booking-mcp",
    "hcmc-gear-sale",
    "stores-monetization-mcp",
    "eng-live-mcp",
)


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def format_lifelog_alert_text(text: str, max_chars: int = 380) -> str:
    """Enforce Global Rules 4 & 10: plain ASCII punctuation, zero HTML, zero long dashes, <= 380c."""
    no_html = re.sub(r"<[^>]+>", "", text or "")
    for dash in ("\u2014", "\u2013", "\u2015", "\u2012", "\u2212", "--"):
        no_html = no_html.replace(dash, ", ")
    no_html = no_html.replace(" - ", ", ")
    lines = [re.sub(r"\s+,", ",", re.sub(r"\s+", " ", ln)).strip() for ln in no_html.splitlines() if ln.strip()]
    out = "\n".join(lines)
    if len(out) > max_chars:
        out = out[: max_chars - 3].rstrip() + "..."
    return out


def send_lifelog_push_alert(
    title: str,
    body: str,
    *,
    severity: str = "warning",
    api_url: str = "",
    auth_token: str = "",
) -> Dict[str, Any]:
    """
    Deliver actionable alerts strictly to the `Lifelog` app (`http://127.0.0.1:17420/api/v1/notify`).
    Zero Telegram bot calls anywhere (Global Rule 10).
    """
    resolved_url = (api_url or os.environ.get("LIFELOG_API_URL") or "http://127.0.0.1:17420").rstrip("/")
    token = (auth_token or os.environ.get("LIFELOG_AUTH_TOKEN") or "").strip()
    if not token:
        for cand in (
            Path.home() / "Library" / "Application Support" / "Lifelog" / "auth_token.txt",
            Path("/var/lib/antigravity-cloud/lifelog/auth_token.txt"),
        ):
            if cand.is_file():
                try:
                    token = cand.read_text(encoding="utf-8").strip()
                    if token:
                        break
                except OSError:
                    continue

    clean_title = format_lifelog_alert_text(title, max_chars=90)
    clean_body = format_lifelog_alert_text(body, max_chars=360)
    payload = json.dumps(
        {
            "title": clean_title,
            "body": clean_body,
            "severity": severity,
            "advisor_key": "operations",
        },
        ensure_ascii=False,
    ).encode("utf-8")
    headers = {"Content-Type": "application/json; charset=utf-8"}
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(f"{resolved_url}/api/v1/notify", data=payload, method="POST", headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=4.0) as resp:
            return {"delivered": 200 <= resp.status < 300, "status": resp.status}
    except Exception as exc:
        return {"delivered": False, "error": str(exc)}


def audit_local_environment(
    mac_home: Path,
    projects_root: Optional[Path] = None,
) -> Dict[str, Any]:
    """Inspect local MacBook contour classification, rule byte sizes, TDLib state, and guards."""
    proj_dir = projects_root or (mac_home / "Projects")
    cfg_dir = mac_home / ".gemini" / "config"

    mcps_by_contour: Dict[str, List[str]] = {CONTOUR_MAC_LOCAL: [], CONTOUR_CLOUD_24X7: []}
    mcp_file = cfg_dir / "mcp_config.json"
    if mcp_file.is_file():
        raw_mcp = json.loads(mcp_file.read_text(encoding="utf-8"))
        servers = raw_mcp.get("mcpServers", raw_mcp) if isinstance(raw_mcp, dict) else {}
        for name, entry in sorted(servers.items()):
            if isinstance(entry, dict):
                c = classify_mcp_server(name, entry)
                mcps_by_contour[c].append(name)

    sidecars_by_contour: Dict[str, List[Dict[str, str]]] = {CONTOUR_MAC_LOCAL: [], CONTOUR_CLOUD_24X7: []}
    sc_root = cfg_dir / "sidecars"
    if sc_root.is_dir():
        for sc_dir in sorted(sc_root.iterdir()):
            sj = sc_dir / "sidecar.json"
            if sc_dir.is_dir() and sj.is_file():
                blob = sj.read_text(encoding="utf-8", errors="replace")
                c, reason = classify_workload(sc_dir.name, blob)
                sidecars_by_contour[c].append({"id": sc_dir.name, "reason": reason})

    rule_checks: List[Dict[str, Any]] = []
    rule_violations: List[str] = []
    candidate_rules: List[Path] = []
    if (cfg_dir / "GEMINI.md").is_file():
        candidate_rules.append(cfg_dir / "GEMINI.md")
    if proj_dir.is_dir():
        for repo in sorted(proj_dir.iterdir()):
            if not repo.is_dir():
                continue
            # Skip ephemeral sibling git worktree checkouts (.git is a file pointing to main repo)
            if (repo / ".git").is_file() or repo.name.endswith("-wt"):
                continue
            for rname in RULE_FILENAMES:
                rp = repo / rname
                if rp.is_file() and not os.path.islink(str(rp)):
                    candidate_rules.append(rp)

    for rp in candidate_rules:
        b = rp.read_bytes()
        rel_label = str(rp).replace(str(mac_home), "~")
        try:
            sz = validate_rule_file_size(rp, b)
            rule_checks.append({"path": rel_label, "bytes": sz, "ok": True})
        except PolicyViolationError as exc:
            rule_checks.append({"path": rel_label, "bytes": len(b), "ok": False})
            rule_violations.append(str(exc))

    guard_status: Dict[str, Any] = {}
    for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
        gp = mac_home / spec.relative_path
        if spec.optional_shared_anchor and not gp.exists() and not os.path.islink(str(gp)):
            anchor = guard_status.get(spec.optional_shared_anchor) or {}
            guard_status[spec.platform_key] = {
                "present": False,
                "inheritedFrom": spec.optional_shared_anchor,
                "automationBlocked": bool(anchor.get("automationBlocked", True)),
            }
            continue
        if gp.exists() or os.path.islink(str(gp)):
            _gobj, g_blocked, g_reason, g_err = read_guard_state_fail_closed(
                gp,
                is_platform_map_schema=spec.is_platform_map_schema,
            )
            entry_info: Dict[str, Any] = {"present": True, "automationBlocked": g_blocked}
            if g_reason:
                entry_info["reason"] = g_reason
            if g_err:
                entry_info["corrupt"] = True
            guard_status[spec.platform_key] = entry_info
        else:
            guard_status[spec.platform_key] = {"present": False, "automationBlocked": True, "missing": True}

    tdlib_dir = proj_dir / "telegram-tdlib-manager" / "tdlib_data"
    tdlib_fp = compute_local_tdlib_key_fingerprint(tdlib_dir)

    fence_path = cfg_dir / "cron_leader_fence.json"
    fence_ok_mac, fence_note = verify_leader_fence_state(fence_path, "mac")

    return {
        "timestamp": utc_now_iso(),
        "max_rule_file_bytes": MAX_RULE_FILE_BYTES,
        "mcps_by_contour": mcps_by_contour,
        "sidecars_by_contour": sidecars_by_contour,
        "rule_files_checked": len(rule_checks),
        "rule_size_violations": rule_violations,
        "circuit_breakers": guard_status,
        "tdlib_mac_session": {
            "initialized": tdlib_fp["initialized"],
            "binlog_sha256_prefix": tdlib_fp["binlog_sha256"][:16] if tdlib_fp["binlog_sha256"] else "",
        },
        "leader_fence": {"exists": fence_path.is_file(), "mac_active": fence_ok_mac, "detail": fence_note},
    }


def sync_project_docs_manifest(
    mac_projects_dir: Path,
    cloud_projects_dir: Path,
    *,
    repos: Sequence[str],
    mac_home: str,
    cloud_home: str,
    manifest_path: Optional[Path] = None,
    dry_run: bool = False,
) -> Dict[str, Any]:
    """
    Bidirectionally synchronize project-level `GEMINI.md`, `AGENTS.md`, and `LESSONS_LEARNED.md`
    using canonical `SHA-256` content hashing + LWW `mtime`, while enforcing `< 20,000` bytes on
    every `GEMINI.md` / `AGENTS.md`.
    """
    doc_names = ("GEMINI.md", "AGENTS.md", "LESSONS_LEARNED.md")
    synced_files: List[Dict[str, str]] = []
    manifest_entries: Dict[str, str] = {}

    for repo in repos:
        m_repo = mac_projects_dir / repo
        c_repo = cloud_projects_dir / repo
        if not m_repo.is_dir() and not c_repo.is_dir():
            continue
        for dname in doc_names:
            mp = m_repo / dname
            cp = c_repo / dname
            if not mp.is_file() and not cp.is_file():
                continue
            for p in (mp, cp):
                if p.exists():
                    assert_safe_sync_path(p)

            if mp.is_file() and not cp.is_file():
                src_p, dst_p, target_contour, direction = mp, cp, CONTOUR_CLOUD_24X7, "mac->cloud"
            elif cp.is_file() and not mp.is_file():
                src_p, dst_p, target_contour, direction = cp, mp, CONTOUR_MAC_LOCAL, "cloud->mac"
            else:
                m_txt = mp.read_text(encoding="utf-8", errors="replace")
                c_txt = cp.read_text(encoding="utf-8", errors="replace")
                validate_rule_file_size(mp, m_txt.encode("utf-8"))
                validate_rule_file_size(cp, c_txt.encode("utf-8"))
                m_sha = compute_canonical_sha256(m_txt, mac_home=mac_home, cloud_home=cloud_home)
                c_sha = compute_canonical_sha256(c_txt, mac_home=mac_home, cloud_home=cloud_home)
                if m_sha == c_sha:
                    manifest_entries[f"{repo}/{dname}"] = m_sha
                    continue
                if mp.stat().st_mtime >= cp.stat().st_mtime:
                    src_p, dst_p, target_contour, direction = mp, cp, CONTOUR_CLOUD_24X7, "mac->cloud"
                else:
                    src_p, dst_p, target_contour, direction = cp, mp, CONTOUR_MAC_LOCAL, "cloud->mac"

            raw_bytes = src_p.read_bytes()
            validate_rule_file_size(src_p, raw_bytes)
            rewritten = rewrite_text_for_contour(
                raw_bytes.decode("utf-8", errors="replace"),
                mac_home=mac_home,
                cloud_home=cloud_home,
                target_contour=target_contour,
            )
            out_bytes = rewritten.encode("utf-8")
            validate_rule_file_size(dst_p, out_bytes)
            canon_sha = compute_canonical_sha256(rewritten, mac_home=mac_home, cloud_home=cloud_home)
            manifest_entries[f"{repo}/{dname}"] = canon_sha
            if not dry_run:
                atomic_write_bytes(dst_p, out_bytes, mode=0o644)
            synced_files.append({"file": f"{repo}/{dname}", "direction": direction, "sha256": canon_sha[:16]})

    if manifest_path is not None and not dry_run:
        atomic_write_json(
            manifest_path,
            {"updated_at": utc_now_iso(), "canonical_sha256": manifest_entries},
            mode=0o600,
        )

    return {"docs_synced": synced_files, "tracked_count": len(manifest_entries)}


def execute_staged_or_local_sync(
    *,
    mac_home: Path,
    cloud_root: Path,
    cloud_home_str: str = "/home/agy",
    cloud_state_dir: Optional[Path] = None,
    repos: Sequence[str] = DEFAULT_CLOUD_SAFE_REPOS,
    tdlib_topology: str = "per_host_qr",
    kirill_confirmed_unlock: bool = False,
    unlock_platforms: Optional[Set[str]] = None,
    unlock_reason: str = "",
    promote_leader: str = "",
    dry_run: bool = False,
) -> Dict[str, Any]:
    """
    Execute the complete 5-plane Mac <-> Cloud sync between `mac_home` and `cloud_root`
    (used both directly for staged/local testing and as the local staging engine for SSH sync).
    """
    mac_home_str = str(mac_home).rstrip("/")
    clean_cloud_home = cloud_home_str.rstrip("/")
    resolved_cloud_state = cloud_state_dir or (cloud_root / "var_lib_antigravity_cloud")

    # 1. TDLib 406 Isolation Pre-Flight
    mac_tdlib_dir = mac_home / "Projects" / "telegram-tdlib-manager" / "tdlib_data"
    cloud_tdlib_dir = resolved_cloud_state / "tdlib_data_cloud"
    # Also check accidental copied `Projects/telegram-tdlib-manager/tdlib_data` under cloud_root!
    accidental_cloud_tdlib = cloud_root / "Projects" / "telegram-tdlib-manager" / "tdlib_data"
    mac_fp = compute_local_tdlib_key_fingerprint(mac_tdlib_dir)
    for c_dir in (cloud_tdlib_dir, accidental_cloud_tdlib):
        c_fp = compute_local_tdlib_key_fingerprint(c_dir)
        verify_tdlib_isolation(mac_fp, c_fp, topology=tdlib_topology)

    # 2. `~/.gemini/config` Rules (`GEMINI.md` < 20KB), `skills`, `hooks.json`, `mcp_config.json`, `sidecars`
    src_cfg = mac_home / ".gemini" / "config"
    dst_cfg = cloud_root / ".gemini" / "config"
    dst_cli = cloud_root / ".gemini" / "antigravity-cli"
    config_summary: Dict[str, Any] = {}
    if src_cfg.is_dir():
        if dry_run:
            with tempfile.TemporaryDirectory(prefix="agy_cfg_dry_") as tmp:
                config_summary = sync_gemini_config_tree(
                    src_cfg,
                    Path(tmp) / "config",
                    mac_home=mac_home_str,
                    cloud_home=clean_cloud_home,
                    target_contour=CONTOUR_CLOUD_24X7,
                    dst_cli_dir=Path(tmp) / "cli",
                    cloud_state_dir="/var/lib/antigravity-cloud",
                    tdlib_topology=tdlib_topology,
                )
        else:
            config_summary = sync_gemini_config_tree(
                src_cfg,
                dst_cfg,
                mac_home=mac_home_str,
                cloud_home=clean_cloud_home,
                target_contour=CONTOUR_CLOUD_24X7,
                dst_cli_dir=dst_cli,
                cloud_state_dir="/var/lib/antigravity-cloud",
                tdlib_topology=tdlib_topology,
            )
            # Also ensure Mac's own hooks.json has platform-ban-guard active on PreToolUse (`Edge Case #3`)
            from runtime_contour_policy import build_contour_hooks_config

            mac_hooks_path = src_cfg / "hooks.json"
            raw_mac_hooks = json.loads(mac_hooks_path.read_text(encoding="utf-8")) if mac_hooks_path.is_file() else {}
            updated_mac_hooks = build_contour_hooks_config(
                raw_mac_hooks,
                mac_home=mac_home_str,
                cloud_home=clean_cloud_home,
                target_contour=CONTOUR_MAC_LOCAL,
            )
            atomic_write_json(mac_hooks_path, updated_mac_hooks, mode=0o600)

    # 3. Project `GEMINI.md` / `AGENTS.md` / `LESSONS_LEARNED.md` manifest sync
    docs_summary = sync_project_docs_manifest(
        mac_home / "Projects",
        cloud_root / "Projects",
        repos=repos,
        mac_home=mac_home_str,
        cloud_home=clean_cloud_home,
        manifest_path=(resolved_cloud_state / "sync" / "rules_manifest.json"),
        dry_run=dry_run,
    )

    # 4. 8-File Circuit-Breaker OR-Merge + Out-of-Band `tg_join_guard.json`
    guards_summary: Dict[str, Any] = {}
    tg_guard_summary: Dict[str, Any] = {}
    has_any_guard = any((mac_home / s.relative_path).exists() or (cloud_root / s.relative_path).exists() for s in EIGHT_CIRCUIT_BREAKER_SPECS)
    if has_any_guard and not dry_run:
        guards_summary = merge_circuit_breaker_guards(
            mac_home,
            cloud_root,
            kirill_confirmed_unlock=kirill_confirmed_unlock,
            unlock_platforms=unlock_platforms,
            unlock_reason=unlock_reason,
            now_iso=utc_now_iso(),
        )

    mac_tg_guard = mac_tdlib_dir / "tg_join_guard.json"
    cloud_tg_guard = cloud_tdlib_dir / "tg_join_guard.json"
    if (mac_tg_guard.exists() or cloud_tg_guard.exists()) and not dry_run:
        tg_guard_summary = merge_tg_join_guard_files(
            mac_tg_guard,
            cloud_tg_guard,
            kirill_confirmed_unlock=(kirill_confirmed_unlock and bool(unlock_platforms and ("telegram" in unlock_platforms or "all" in unlock_platforms))),
            unlock_reason=unlock_reason,
        )

    # 5. Bidirectional WAL-safe `lifelog.sqlite` Task State & Deduplication Sync
    mac_lifelog_db = mac_home / "Library" / "Application Support" / "Lifelog" / "lifelog.sqlite"
    cloud_lifelog_db = resolved_cloud_state / "lifelog" / "lifelog.sqlite"
    tasks_summary = reconcile_lifelog_databases(
        mac_lifelog_db,
        cloud_lifelog_db,
        dedup_ledger_path=(resolved_cloud_state / "sync" / "task_dedup_ledger.json"),
        dry_run=dry_run,
    )

    # 6. Single-Leader Cron Fence (`cron_leader_fence.json`)
    leader_summary: Dict[str, Any] = {}
    if promote_leader in ("mac", "cloud") and not dry_run:
        mac_fence = src_cfg / "cron_leader_fence.json"
        cloud_fence = dst_cfg / "cron_leader_fence.json"
        fence_payload = update_leader_fence(mac_fence, active_runner=promote_leader)
        atomic_write_json(cloud_fence, fence_payload, mode=0o600)
        leader_summary = {"active_runner": promote_leader, "epoch": fence_payload["epoch"]}

    return {
        "ok": True,
        "dry_run": dry_run,
        "tdlib_topology": tdlib_topology,
        "config_sync": config_summary,
        "project_docs_sync": docs_summary,
        "circuit_breakers": guards_summary,
        "tg_join_guard": tg_guard_summary,
        "lifelog_tasks_sync": tasks_summary,
        "leader_fence": leader_summary,
    }


def execute_remote_ssh_sync(
    *,
    cloud_host: str,
    ssh_key: str,
    mac_home: Path,
    remote_home: str,
    remote_state_dir: str,
    repos: Sequence[str],
    tdlib_topology: str,
    kirill_confirmed_unlock: bool,
    unlock_platforms: Optional[Set[str]],
    unlock_reason: str,
    promote_leader: str,
    dry_run: bool,
) -> Dict[str, Any]:
    """
    Synchronize MacBook with a live Ubuntu 24.04 Cloud Server over SSH + `openrsync`:
    1. Enforces zero `:9222` port forwarding and remote TDLib `td.binlog` SHA-256 non-collision.
    2. Pulls remote guard JSONs + remote read-only WAL `lifelog.sqlite` snapshot into an isolated
       `0700` local staging directory, executes `execute_staged_or_local_sync`, and pushes reconciled
       configs, guards, tasks, and safe repository trees (`--no-links`, excluding `tdlib_data` & cookies).
    """
    assert_no_cdp_port_forwarding(cloud_host)
    ssh_opts = ["-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=10"]
    if ssh_key:
        ssh_opts.extend(["-i", ssh_key])
    assert_no_cdp_port_forwarding(ssh_opts)

    rsync_excludes = build_rsync_exclude_args()
    rsync_rsh = " ".join(["ssh", *ssh_opts])

    if dry_run:
        with tempfile.TemporaryDirectory(prefix="agy_ssh_dry_") as tmp:
            preview = execute_staged_or_local_sync(
                mac_home=mac_home,
                cloud_root=Path(tmp) / "cloud_stage",
                cloud_home_str=remote_home,
                repos=repos,
                tdlib_topology=tdlib_topology,
                kirill_confirmed_unlock=kirill_confirmed_unlock,
                unlock_platforms=unlock_platforms,
                unlock_reason=unlock_reason,
                promote_leader=promote_leader,
                dry_run=True,
            )
            preview["remote_target"] = cloud_host
            preview["rsync_excludes_enforced"] = [
                "tdlib_data",
                "td.binlog*",
                "*session_state*.json",
                "google-flow-chrome",
                "agent-chrome",
                "--no-links",
            ]
            return preview

    with tempfile.TemporaryDirectory(prefix="agy_ssh_sync_") as tmp_str:
        os.chmod(tmp_str, 0o700)
        stage_root = Path(tmp_str) / "cloud_root"
        stage_state = Path(tmp_str) / "cloud_state"
        stage_root.mkdir(parents=True, exist_ok=True)
        stage_state.mkdir(parents=True, exist_ok=True)

        # Verify remote health + remote TDLib td.binlog SHA-256 locally on remote without copying td.binlog
        remote_probe_py = (
            "import hashlib, json, os, sqlite3, sys; "
            f"cands = ['{remote_state_dir}/tdlib_data_cloud/database/td.binlog', "
            f"'{remote_home}/Projects/telegram-tdlib-manager/tdlib_data/database/td.binlog']; "
            "fps = []; "
            "[fps.append({'path': p, 'sha': hashlib.sha256(open(p,'rb').read(65536)).hexdigest()}) "
            "for p in cands if os.path.isfile(p) and not os.path.islink(p)]; "
            f"db = '{remote_state_dir}/lifelog/lifelog.sqlite'; "
            f"snap = '/tmp/agy_lifelog_ro_' + str(os.getpid()) + '.sqlite'; "
            "conn = sqlite3.connect('file:' + db + '?mode=ro', uri=True) if os.path.isfile(db) else None; "
            "dconn = sqlite3.connect(snap) if conn else None; "
            "conn.backup(dconn) if conn else None; "
            "dconn.close() if dconn else None; conn.close() if conn else None; "
            "print(json.dumps({'tdlib': fps, 'snap': snap if conn else ''}))"
        )
        probe_proc = subprocess.run(
            ["ssh", *ssh_opts, cloud_host, f"python3 -c {shlex.quote(remote_probe_py)}"],
            capture_output=True,
            text=True,
            check=True,
        )
        probe_data = json.loads(probe_proc.stdout.strip().splitlines()[-1])
        mac_fp = compute_local_tdlib_key_fingerprint(
            mac_home / "Projects" / "telegram-tdlib-manager" / "tdlib_data"
        )
        for rfp in probe_data.get("tdlib") or []:
            verify_tdlib_isolation(
                mac_fp,
                {"initialized": True, "binlog_sha256": rfp.get("sha", "")},
                topology=tdlib_topology,
            )

        remote_snap = str(probe_data.get("snap") or "")
        if remote_snap:
            (stage_state / "lifelog").mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["rsync", "-az", "--no-links", "-e", rsync_rsh, f"{cloud_host}:{remote_snap}", str(stage_state / "lifelog" / "lifelog.sqlite")],
                check=True,
            )
            subprocess.run(["ssh", *ssh_opts, cloud_host, f"rm -f {remote_snap}"], check=False)

        # Pull existing remote 8 guard JSONs + out-of-band tg_join_guard.json if present
        for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
            local_stage_g = stage_root / spec.relative_path
            local_stage_g.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["rsync", "-az", "--no-links", "-e", rsync_rsh, f"{cloud_host}:{remote_home}/{spec.relative_path}", str(local_stage_g)],
                capture_output=True,
                check=False,
            )

        stage_tg_guard = stage_state / "tdlib_data_cloud" / "tg_join_guard.json"
        stage_tg_guard.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["rsync", "-az", "--no-links", "-e", rsync_rsh, f"{cloud_host}:{remote_state_dir}/tdlib_data_cloud/tg_join_guard.json", str(stage_tg_guard)],
            capture_output=True,
            check=False,
        )

        # Run deterministic local reconciliation against staged snapshot
        result = execute_staged_or_local_sync(
            mac_home=mac_home,
            cloud_root=stage_root,
            cloud_home_str=remote_home,
            cloud_state_dir=stage_state,
            repos=repos,
            tdlib_topology=tdlib_topology,
            kirill_confirmed_unlock=kirill_confirmed_unlock,
            unlock_platforms=unlock_platforms,
            unlock_reason=unlock_reason,
            promote_leader=promote_leader,
            dry_run=False,
        )

        # Push repositories safely (`--no-links` + full `FORBIDDEN_SYNC_PATTERNS`, ZERO `tdlib_data` or cookies)
        subprocess.run(
            [
                "ssh",
                *ssh_opts,
                cloud_host,
                f"mkdir -p '{remote_home}/Projects' '{remote_home}/.gemini/config' "
                f"'{remote_home}/.gemini/antigravity-cli' '{remote_state_dir}/lifelog' "
                f"'{remote_state_dir}/tdlib_data_cloud' '{remote_state_dir}/sync'",
            ],
            check=True,
        )

        for repo in repos:
            src_repo = mac_home / "Projects" / repo
            if not src_repo.is_dir():
                continue
            assert_safe_sync_path(src_repo)
            subprocess.run(
                [
                    "rsync",
                    "-az",
                    "--delete",
                    *rsync_excludes,
                    "-e",
                    rsync_rsh,
                    f"{src_repo}/",
                    f"{cloud_host}:{remote_home}/Projects/{repo}/",
                ],
                check=True,
            )

        # Push rewritten `~/.gemini/config`, CLI `mcp_config.json`, merged guards, and reconciled `lifelog.sqlite`
        subprocess.run(
            ["rsync", "-az", "--no-links", "-e", rsync_rsh, f"{stage_root}/.gemini/config/", f"{cloud_host}:{remote_home}/.gemini/config/"],
            check=True,
        )
        if (stage_root / ".gemini" / "antigravity-cli" / "mcp_config.json").is_file():
            subprocess.run(
                [
                    "rsync",
                    "-az",
                    "--no-links",
                    "-e",
                    rsync_rsh,
                    str(stage_root / ".gemini" / "antigravity-cli" / "mcp_config.json"),
                    f"{cloud_host}:{remote_home}/.gemini/antigravity-cli/mcp_config.json",
                ],
                check=True,
            )

        for spec in EIGHT_CIRCUIT_BREAKER_SPECS:
            gp = stage_root / spec.relative_path
            if gp.is_file():
                rdir = str(Path(f"{remote_home}/{spec.relative_path}").parent)
                subprocess.run(["ssh", *ssh_opts, cloud_host, f"mkdir -p '{rdir}'"], check=True)
                subprocess.run(["rsync", "-az", "--no-links", "-e", rsync_rsh, str(gp), f"{cloud_host}:{remote_home}/{spec.relative_path}"], check=True)

        if stage_tg_guard.is_file():
            subprocess.run(
                ["rsync", "-az", "--no-links", "-e", rsync_rsh, str(stage_tg_guard), f"{cloud_host}:{remote_state_dir}/tdlib_data_cloud/tg_join_guard.json"],
                check=True,
            )

        if (stage_state / "lifelog" / "lifelog.sqlite").is_file():
            subprocess.run(
                [
                    "rsync",
                    "-az",
                    "--no-links",
                    "-e",
                    rsync_rsh,
                    str(stage_state / "lifelog" / "lifelog.sqlite"),
                    f"{cloud_host}:{remote_state_dir}/lifelog/lifelog.sqlite",
                ],
                check=True,
            )

        # Fix file permissions remotely using chmod (macOS openrsync rejects --chmod=F600)
        subprocess.run(
            [
                "ssh",
                *ssh_opts,
                cloud_host,
                f"chmod 700 '{remote_state_dir}/tdlib_data_cloud' 2>/dev/null || true; "
                f"chmod 600 '{remote_home}/.gemini/config/mcp_config.json' "
                f"'{remote_home}/.gemini/antigravity-cli/mcp_config.json' 2>/dev/null || true",
            ],
            check=True,
        )

        # Notify Lifelog ONLY if any circuit breaker is tripped (zero noise on routine green runs, Global Rule 10)
        tripped = [k for k, v in (result.get("circuit_breakers") or {}).items() if v.get("automationBlocked")]
        if tripped:
            send_lifelog_push_alert(
                "Platform circuit breaker active",
                f"Sync preserved active freeze on: {', '.join(tripped)}. Automated waves remain paused.",
                severity="warning",
            )

        result["remote_target"] = cloud_host
        return result


def _build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="MacBook <-> 24/7 Cloud Runtime Partitioning & Ecosystem Sync Orchestrator"
    )
    sub = p.add_subparsers(dest="cmd", required=True)

    p_audit = sub.add_parser("audit", help="Audit 2-contour routing, GEMINI.md <20KB caps, TDLib 406 safety, and guards")
    p_audit.add_argument("--mac-home", default=str(Path.home()))
    p_audit.add_argument("--projects-root", default="")
    p_audit.add_argument("--json", action="store_true")

    p_sync = sub.add_parser("sync", help="Synchronize rules, skills, guards, task dedup state, and safe repos")
    p_sync.add_argument("--mac-home", default=str(Path.home()))
    p_sync.add_argument("--cloud-host", default="", help="Remote SSH target, e.g. agy@<server-host>")
    p_sync.add_argument("--cloud-root", default="", help="Local/staged cloud root directory (offline/test mode)")
    p_sync.add_argument("--cloud-home", default="/home/agy", help="Remote Linux home path for config rewriting")
    p_sync.add_argument("--cloud-state-dir", default="/var/lib/antigravity-cloud")
    p_sync.add_argument("--ssh-key", default="")
    p_sync.add_argument("--repos", default=",".join(DEFAULT_CLOUD_SAFE_REPOS))
    p_sync.add_argument("--tdlib-topology", choices=("per_host_qr", "single_rpc_gateway"), default="per_host_qr")
    p_sync.add_argument("--promote-leader", choices=("", "mac", "cloud"), default="")
    p_sync.add_argument("--kirill-confirmed-unlock", action="store_true")
    p_sync.add_argument("--unlock-platform", default="", help="Comma-separated platforms to unlock (or 'all')")
    p_sync.add_argument("--unlock-reason", default="", help="Mandatory human reason when unlocking a guard")
    p_sync.add_argument("--dry-run", action="store_true")
    p_sync.add_argument("--json", action="store_true")

    return p


def _print_human_audit(report: Mapping[str, Any]) -> None:
    mcps = report["mcps_by_contour"]
    scs = report["sidecars_by_contour"]
    print("=== MacBook <-> 24/7 Cloud Runtime Partition Audit ===")
    print(f"1. mac_local MCPs ({len(mcps[CONTOUR_MAC_LOCAL])}): {', '.join(mcps[CONTOUR_MAC_LOCAL]) or 'none'}")
    print(f"2. cloud_24x7 MCPs ({len(mcps[CONTOUR_CLOUD_24X7])}): {', '.join(mcps[CONTOUR_CLOUD_24X7]) or 'none'}")
    print(
        f"3. mac_local sidecars ({len(scs[CONTOUR_MAC_LOCAL])}): "
        f"{', '.join(x['id'] for x in scs[CONTOUR_MAC_LOCAL]) or 'none'}"
    )
    print(
        f"4. cloud_24x7 sidecars ({len(scs[CONTOUR_CLOUD_24X7])}): "
        f"{', '.join(x['id'] for x in scs[CONTOUR_CLOUD_24X7]) or 'none'}"
    )
    print(
        f"5. Rule files checked (< {report['max_rule_file_bytes']} bytes): {report['rule_files_checked']} "
        f"(violations: {len(report['rule_size_violations'])})"
    )
    td = report["tdlib_mac_session"]
    print(
        f"6. Mac TDLib session: initialized={td['initialized']} "
        f"(fingerprint_prefix={td['binlog_sha256_prefix'] or 'n/a'}, raw tdlib_data sync=BLOCKED)"
    )
    tripped = [k for k, v in report["circuit_breakers"].items() if v.get("present") and v.get("automationBlocked")]
    print(f"7. Tripped circuit breakers: {', '.join(tripped) if tripped else 'none (all clear)'}")


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    try:
        if args.cmd == "audit":
            mac_home = Path(args.mac_home).expanduser().resolve()
            proj_root = Path(args.projects_root).expanduser().resolve() if args.projects_root else None
            report = audit_local_environment(mac_home=mac_home, projects_root=proj_root)
            if args.json:
                print(json.dumps(report, indent=2, ensure_ascii=False))
            else:
                _print_human_audit(report)
            return 1 if report["rule_size_violations"] else 0

        if args.cmd == "sync":
            if not args.cloud_host and not args.cloud_root:
                parser.error("Provide either --cloud-host <user@server> or --cloud-root <staged_dir>.")
            mac_home = Path(args.mac_home).expanduser().resolve()
            repos = [r.strip() for r in args.repos.split(",") if r.strip()]
            unlock_set = {p.strip().lower() for p in args.unlock_platform.split(",") if p.strip()} or None

            if args.cloud_root:
                cloud_root = Path(args.cloud_root).expanduser().resolve()
                c_state = (
                    Path(args.cloud_state_dir).expanduser().resolve()
                    if args.cloud_state_dir != "/var/lib/antigravity-cloud"
                    else (cloud_root / "var_lib_antigravity_cloud")
                )
                res = execute_staged_or_local_sync(
                    mac_home=mac_home,
                    cloud_root=cloud_root,
                    cloud_home_str=args.cloud_home,
                    cloud_state_dir=c_state,
                    repos=repos,
                    tdlib_topology=args.tdlib_topology,
                    kirill_confirmed_unlock=args.kirill_confirmed_unlock,
                    unlock_platforms=unlock_set,
                    unlock_reason=args.unlock_reason,
                    promote_leader=args.promote_leader,
                    dry_run=args.dry_run,
                )
            else:
                res = execute_remote_ssh_sync(
                    cloud_host=args.cloud_host,
                    ssh_key=args.ssh_key,
                    mac_home=mac_home,
                    remote_home=args.cloud_home,
                    remote_state_dir=args.cloud_state_dir,
                    repos=repos,
                    tdlib_topology=args.tdlib_topology,
                    kirill_confirmed_unlock=args.kirill_confirmed_unlock,
                    unlock_platforms=unlock_set,
                    unlock_reason=args.unlock_reason,
                    promote_leader=args.promote_leader,
                    dry_run=args.dry_run,
                )

            print(json.dumps(res, indent=2, ensure_ascii=False))
            return 0
    except PolicyViolationError as exc:
        print(f"[POLICY_VIOLATION] {exc}", file=sys.stderr)
        return 2
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
