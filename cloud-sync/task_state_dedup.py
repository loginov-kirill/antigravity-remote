#!/usr/bin/env python3
"""
Bidirectional WAL-Safe Task State Reconciler, Cross-Host Semantic Deduplicator & Single-Owner Lease Store
(`cloud-sync/task_state_dedup.py`).

Solves multi-host split-brain between MacBook (`Lifelog` Mac audio tap + local coding agents)
and the 24/7 Cloud Server (`lifelog-cloud-daemon` + `agy_sidecar_scheduler`):
1. Read-Only Online WAL Snapshots (`?mode=ro`, `busy_timeout = 2500ms`, SQLite `.backup`) so live
   writers never contend or corrupt WAL frames (`Project Rule 3` & `Edge Case #8`).
2. Row-Level LWW + Monotonic Status Reconciliation for `agent_tasks` and `advisor_messages`:
   - Prevents wholesale SQLite file overwrites from wiping tasks created or completed on the peer host.
   - Protects terminal states (`completed`, `dismissed`, `trashed`, `misheard`, `failed`) from being
     regressed by stale `pending_approval` or `approved` snapshots unless explicitly reopened with a
     strictly newer `decided_at` and `updated_at`.
3. Cross-Host Semantic & Fingerprint Deduplication:
   - Collapses duplicate tasks extracted concurrently on Mac and Cloud (matching `dedupe_fingerprint`
     or normalized `(target_project, source_day_key, canonical_title)` similarity >= `0.88`),
     suppressing duplicate mobile push notifications (`push_required = 0`).
4. Single-Owner Execution Claim Leases & Monotonic `cron_leader_fence.json`:
   - Enforces contour affinity (`mac_local` workloads cannot be claimed by `cloud_24x7`) and guarantees
     at-most-once execution per `(task_id, idempotency_key)` across hosts.
"""

from __future__ import annotations

import contextlib
import difflib
import fcntl
import hashlib
import json
import os
import re
import secrets
import sqlite3
import tempfile
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, Iterator, List, Mapping, Optional, Sequence, Set, Tuple

from runtime_contour_policy import (
    CONTOUR_CLOUD_24X7,
    CONTOUR_MAC_LOCAL,
    PolicyViolationError,
    atomic_write_json,
    classify_workload,
)


STATUS_RANK: Dict[str, int] = {
    "pending_approval": 10,
    "planned": 20,
    "approved": 25,
    "running": 35,
    "failed": 45,
    "completed": 50,
    "dismissed": 55,
    "misheard": 55,
    "trashed": 60,
}

TERMINAL_TASK_STATUSES: Set[str] = {"completed", "dismissed", "misheard", "trashed", "failed"}

ADVISOR_STATUS_RANK: Dict[str, int] = {
    "unread": 10,
    "acknowledged": 20,
    "converted_to_task": 30,
    "archived": 40,
    "dismissed": 45,
}

BASE_AGENT_TASKS_DDL = """
CREATE TABLE IF NOT EXISTS agent_tasks (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    details TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'pending_approval',
    priority TEXT NOT NULL DEFAULT 'normal',
    category TEXT NOT NULL DEFAULT 'general',
    target_agent TEXT NOT NULL DEFAULT 'orchestrator',
    target_project TEXT NOT NULL DEFAULT '',
    source_quote TEXT NOT NULL DEFAULT '',
    source_day_key TEXT NOT NULL DEFAULT '',
    source_start_time TEXT NOT NULL DEFAULT '',
    execution_result TEXT NOT NULL DEFAULT '',
    push_required INTEGER NOT NULL DEFAULT 1,
    dedupe_fingerprint TEXT NOT NULL DEFAULT '',
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    decided_at REAL,
    completed_at REAL,
    task_origin TEXT NOT NULL DEFAULT 'voice',
    scheduled_for REAL,
    agent_prompt TEXT NOT NULL DEFAULT '',
    origin_summary TEXT NOT NULL DEFAULT '',
    auto_execute INTEGER NOT NULL DEFAULT 0,
    schedule_approved INTEGER NOT NULL DEFAULT 0,
    due_reminded_at REAL
);
CREATE INDEX IF NOT EXISTS idx_mac_tasks_updated ON agent_tasks(updated_at);
CREATE INDEX IF NOT EXISTS idx_mac_tasks_status ON agent_tasks(status, created_at DESC);
"""

BASE_ADVISOR_MESSAGES_DDL = """
CREATE TABLE IF NOT EXISTS advisor_messages (
    id TEXT PRIMARY KEY,
    advisor_key TEXT NOT NULL,
    advisor_name TEXT NOT NULL,
    severity TEXT NOT NULL DEFAULT 'advice',
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    suggested_task_title TEXT NOT NULL DEFAULT '',
    suggested_target_project TEXT NOT NULL DEFAULT '',
    context_quote TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'unread',
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
"""


def normalize_title_for_dedup(title: str) -> str:
    lower = (title or "").strip().lower()
    cleaned = re.sub(r"[^\w\s]", " ", lower, flags=re.UNICODE)
    return re.sub(r"\s+", " ", cleaned).strip()


def compute_task_dedup_key(row: Mapping[str, Any]) -> str:
    explicit = str(row.get("dedupe_fingerprint") or "").strip()
    if explicit:
        return explicit
    proj = str(row.get("target_project") or "").strip().lower()
    day = str(row.get("source_day_key") or "").strip()
    norm_title = normalize_title_for_dedup(str(row.get("title") or ""))
    raw = f"{proj}|{day}|{norm_title}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:24]


def snapshot_sqlite_readonly(src_db: Path, dst_snapshot: Path, busy_timeout_ms: int = 2500) -> bool:
    """
    Create an online WAL-safe snapshot of `src_db` opened strictly in read-only mode (`?mode=ro`).
    Returns `False` if `src_db` does not exist yet.
    """
    if not src_db.is_file():
        return False
    if os.path.islink(str(src_db)):
        raise PolicyViolationError(f"Refusing symlink SQLite database: '{src_db}'")
    dst_snapshot.parent.mkdir(parents=True, exist_ok=True)
    if dst_snapshot.exists():
        dst_snapshot.unlink()

    encoded_path = urllib.parse.quote(str(src_db.resolve()), safe="/:")
    ro_uri = f"file:{encoded_path}?mode=ro"
    src_conn = sqlite3.connect(ro_uri, uri=True, timeout=max(2.0, busy_timeout_ms / 1000.0))
    try:
        src_conn.execute(f"PRAGMA busy_timeout = {int(busy_timeout_ms)}")
        dst_conn = sqlite3.connect(str(dst_snapshot))
        try:
            src_conn.backup(dst_conn)
        finally:
            dst_conn.close()
    finally:
        src_conn.close()
    os.chmod(dst_snapshot, 0o600)
    return True


def _ensure_lifelog_sync_schema(conn: sqlite3.Connection) -> List[str]:
    conn.executescript(BASE_AGENT_TASKS_DDL)
    existing_cols = {
        str(r[1]) for r in conn.execute("PRAGMA table_info(agent_tasks)").fetchall()
    }
    optional_cols = (
        ("dedupe_fingerprint", "TEXT NOT NULL DEFAULT ''"),
        ("task_origin", "TEXT NOT NULL DEFAULT 'voice'"),
        ("scheduled_for", "REAL"),
        ("agent_prompt", "TEXT NOT NULL DEFAULT ''"),
        ("origin_summary", "TEXT NOT NULL DEFAULT ''"),
        ("auto_execute", "INTEGER NOT NULL DEFAULT 0"),
        ("schedule_approved", "INTEGER NOT NULL DEFAULT 0"),
        ("due_reminded_at", "REAL"),
    )
    for col_name, col_ddl in optional_cols:
        if col_name not in existing_cols:
            conn.execute(f"ALTER TABLE agent_tasks ADD COLUMN {col_name} {col_ddl}")
            existing_cols.add(col_name)
    return [str(r[1]) for r in conn.execute("PRAGMA table_info(agent_tasks)").fetchall()]


def _load_rows_from_snapshot(db_path: Path) -> Tuple[Dict[str, Dict[str, Any]], Dict[str, Dict[str, Any]]]:
    tasks: Dict[str, Dict[str, Any]] = {}
    advisors: Dict[str, Dict[str, Any]] = {}
    if not db_path.is_file():
        return tasks, advisors

    with tempfile.TemporaryDirectory(prefix="agy_ro_snap_") as tmp:
        snap = Path(tmp) / "snap.sqlite"
        if not snapshot_sqlite_readonly(db_path, snap):
            return tasks, advisors
        conn = sqlite3.connect(str(snap))
        conn.row_factory = sqlite3.Row
        try:
            tables = {
                str(r["name"])
                for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
            }
            if "agent_tasks" in tables:
                for row in conn.execute("SELECT * FROM agent_tasks"):
                    d = dict(row)
                    tid = str(d.get("id") or "").strip()
                    if tid:
                        tasks[tid] = d
            if "advisor_messages" in tables:
                for row in conn.execute("SELECT * FROM advisor_messages"):
                    d = dict(row)
                    aid = str(d.get("id") or "").strip()
                    if aid:
                        advisors[aid] = d
        finally:
            conn.close()
    return tasks, advisors


def choose_winning_task_row(row_a: Mapping[str, Any], row_b: Mapping[str, Any]) -> Dict[str, Any]:
    """
    Reconcile two versions of the same task ID deterministically:
    - Terminal statuses (`completed`, `dismissed`, `trashed`, `misheard`, `failed`) win over
      non-terminal stale snapshots unless the non-terminal row has an explicit newer `decided_at`
      after `completed_at` (explicit human `reopen`).
    - Otherwise highest `(updated_at, STATUS_RANK)` wins, merging non-empty `execution_result`
      and `completed_at`.
    """
    st_a = str(row_a.get("status") or "pending_approval")
    st_b = str(row_b.get("status") or "pending_approval")
    up_a = float(row_a.get("updated_at") or 0.0)
    up_b = float(row_b.get("updated_at") or 0.0)
    rk_a = STATUS_RANK.get(st_a, 0)
    rk_b = STATUS_RANK.get(st_b, 0)

    def _is_explicit_reopen(newer: Mapping[str, Any], older_terminal: Mapping[str, Any]) -> bool:
        n_dec = float(newer.get("decided_at") or 0.0)
        o_comp = float(older_terminal.get("completed_at") or older_terminal.get("updated_at") or 0.0)
        n_up = float(newer.get("updated_at") or 0.0)
        o_up = float(older_terminal.get("updated_at") or 0.0)
        return n_up > o_up and n_dec > o_comp and str(newer.get("status")) in ("pending_approval", "approved")

    if st_a in TERMINAL_TASK_STATUSES and st_b not in TERMINAL_TASK_STATUSES:
        winner, loser = (dict(row_b), dict(row_a)) if _is_explicit_reopen(row_b, row_a) else (dict(row_a), dict(row_b))
    elif st_b in TERMINAL_TASK_STATUSES and st_a not in TERMINAL_TASK_STATUSES:
        winner, loser = (dict(row_a), dict(row_b)) if _is_explicit_reopen(row_a, row_b) else (dict(row_b), dict(row_a))
    elif (up_a, rk_a) >= (up_b, rk_b):
        winner, loser = dict(row_a), dict(row_b)
    else:
        winner, loser = dict(row_b), dict(row_a)

    if not winner.get("execution_result") and loser.get("execution_result"):
        winner["execution_result"] = loser["execution_result"]
    if not winner.get("dedupe_fingerprint"):
        winner["dedupe_fingerprint"] = loser.get("dedupe_fingerprint") or compute_task_dedup_key(winner)
    if winner.get("status") in TERMINAL_TASK_STATUSES:
        winner["push_required"] = 0
    return winner


def collapse_cross_host_semantic_duplicates(
    merged_by_id: Dict[str, Dict[str, Any]],
    similarity_threshold: float = 0.88,
) -> Tuple[Dict[str, Dict[str, Any]], Dict[str, str]]:
    """
    Detect tasks created with distinct UUIDs on Mac vs Cloud that represent the exact same work item
    (via matching non-empty `dedupe_fingerprint` or same `(target_project, source_day_key)` with
    normalized title similarity `>= similarity_threshold`).
    Returns `(updated_tasks_by_id, duplicate_to_canonical_map)`.
    """
    ordered_ids = sorted(
        merged_by_id.keys(),
        key=lambda tid: (
            -STATUS_RANK.get(str(merged_by_id[tid].get("status") or ""), 0),
            float(merged_by_id[tid].get("created_at") or 0.0),
            tid,
        ),
    )

    canonical_ids: List[str] = []
    alias_map: Dict[str, str] = {}

    for tid in ordered_ids:
        row = merged_by_id[tid]
        if str(row.get("status")) in ("trashed", "misheard"):
            continue
        fp = str(row.get("dedupe_fingerprint") or "").strip()
        proj = str(row.get("target_project") or "").strip().lower()
        day = str(row.get("source_day_key") or "").strip()
        norm_title = normalize_title_for_dedup(str(row.get("title") or ""))
        created_ts = float(row.get("created_at") or 0.0)

        matched_canon: Optional[str] = None
        for cid in canonical_ids:
            crow = merged_by_id[cid]
            cfp = str(crow.get("dedupe_fingerprint") or "").strip()
            if fp and cfp and fp == cfp:
                matched_canon = cid
                break

            cproj = str(crow.get("target_project") or "").strip().lower()
            cday = str(crow.get("source_day_key") or "").strip()
            ctitle = normalize_title_for_dedup(str(crow.get("title") or ""))
            cts = float(crow.get("created_at") or 0.0)
            same_day_or_window = (day and cday and day == cday) or (abs(created_ts - cts) <= 7200.0)
            if proj == cproj and same_day_or_window and norm_title and ctitle:
                ratio = difflib.SequenceMatcher(None, norm_title, ctitle).ratio()
                if ratio >= similarity_threshold:
                    matched_canon = cid
                    break

        if matched_canon is None:
            if not fp:
                row["dedupe_fingerprint"] = compute_task_dedup_key(row)
            canonical_ids.append(tid)
        else:
            alias_map[tid] = matched_canon
            canon_row = merged_by_id[matched_canon]
            best = choose_winning_task_row(canon_row, row)
            best["id"] = matched_canon
            merged_by_id[matched_canon] = best

            shadow = dict(row)
            shadow["status"] = "dismissed"
            shadow["push_required"] = 0
            shadow["execution_result"] = f"Merged duplicate into {matched_canon}"
            shadow["updated_at"] = max(float(shadow.get("updated_at") or 0.0), float(best.get("updated_at") or 0.0))
            merged_by_id[tid] = shadow

    return merged_by_id, alias_map


def _write_reconciled_rows(
    db_path: Path,
    tasks_by_id: Mapping[str, Mapping[str, Any]],
    advisors_by_id: Mapping[str, Mapping[str, Any]],
) -> None:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    try:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.execute("PRAGMA busy_timeout = 3000")
        task_cols = _ensure_lifelog_sync_schema(conn)
        has_advisors = bool(advisors_by_id) or bool(
            conn.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='advisor_messages'"
            ).fetchone()
        )
        if has_advisors:
            conn.executescript(BASE_ADVISOR_MESSAGES_DDL)
            adv_cols = [str(r[1]) for r in conn.execute("PRAGMA table_info(advisor_messages)").fetchall()]
        else:
            adv_cols = []

        with conn:
            if tasks_by_id:
                placeholders = ", ".join("?" for _ in task_cols)
                col_list = ", ".join(task_cols)
                sql = f"INSERT OR REPLACE INTO agent_tasks ({col_list}) VALUES ({placeholders})"
                for tid in sorted(tasks_by_id.keys()):
                    row = tasks_by_id[tid]
                    vals = [row.get(c) for c in task_cols]
                    conn.execute(sql, vals)

            if has_advisors and advisors_by_id and adv_cols:
                placeholders = ", ".join("?" for _ in adv_cols)
                col_list = ", ".join(adv_cols)
                sql = f"INSERT OR REPLACE INTO advisor_messages ({col_list}) VALUES ({placeholders})"
                for aid in sorted(advisors_by_id.keys()):
                    row = advisors_by_id[aid]
                    vals = [row.get(c) for c in adv_cols]
                    conn.execute(sql, vals)
    finally:
        conn.close()


def reconcile_lifelog_databases(
    mac_db_path: Path,
    cloud_db_path: Path,
    *,
    dedup_ledger_path: Optional[Path] = None,
    dry_run: bool = False,
) -> Dict[str, Any]:
    """
    Perform a full bidirectional WAL-safe row-level LWW + semantic deduplication sync between
    `mac_db_path` and `cloud_db_path`.
    """
    mac_tasks, mac_advisors = _load_rows_from_snapshot(mac_db_path)
    cloud_tasks, cloud_advisors = _load_rows_from_snapshot(cloud_db_path)

    all_task_ids = sorted(set(mac_tasks.keys()) | set(cloud_tasks.keys()))
    merged_tasks: Dict[str, Dict[str, Any]] = {}
    new_to_mac = 0
    new_to_cloud = 0
    lww_updates = 0

    for tid in all_task_ids:
        in_mac = tid in mac_tasks
        in_cloud = tid in cloud_tasks
        if in_mac and not in_cloud:
            row = dict(mac_tasks[tid])
            row.setdefault("dedupe_fingerprint", compute_task_dedup_key(row))
            merged_tasks[tid] = row
            new_to_cloud += 1
        elif in_cloud and not in_mac:
            row = dict(cloud_tasks[tid])
            row.setdefault("dedupe_fingerprint", compute_task_dedup_key(row))
            merged_tasks[tid] = row
            new_to_mac += 1
        else:
            winner = choose_winning_task_row(mac_tasks[tid], cloud_tasks[tid])
            if winner != mac_tasks[tid] or winner != cloud_tasks[tid]:
                lww_updates += 1
            merged_tasks[tid] = winner

    merged_tasks, duplicate_aliases = collapse_cross_host_semantic_duplicates(merged_tasks)

    all_adv_ids = sorted(set(mac_advisors.keys()) | set(cloud_advisors.keys()))
    merged_advisors: Dict[str, Dict[str, Any]] = {}
    for aid in all_adv_ids:
        if aid in mac_advisors and aid not in cloud_advisors:
            merged_advisors[aid] = dict(mac_advisors[aid])
        elif aid in cloud_advisors and aid not in mac_advisors:
            merged_advisors[aid] = dict(cloud_advisors[aid])
        else:
            ma = mac_advisors[aid]
            ca = cloud_advisors[aid]
            key_m = (ADVISOR_STATUS_RANK.get(str(ma.get("status") or ""), 0), float(ma.get("updated_at") or 0.0))
            key_c = (ADVISOR_STATUS_RANK.get(str(ca.get("status") or ""), 0), float(ca.get("updated_at") or 0.0))
            merged_advisors[aid] = dict(ma if key_m >= key_c else ca)

    if not dry_run and (mac_db_path.exists() or cloud_db_path.exists()):
        _write_reconciled_rows(mac_db_path, merged_tasks, merged_advisors)
        _write_reconciled_rows(cloud_db_path, merged_tasks, merged_advisors)
        if dedup_ledger_path is not None and duplicate_aliases:
            existing_ledger: Dict[str, Any] = {}
            if dedup_ledger_path.is_file():
                try:
                    existing_ledger = json.loads(dedup_ledger_path.read_text(encoding="utf-8"))
                except Exception:
                    existing_ledger = {}
            aliases = dict(existing_ledger.get("duplicate_to_canonical") or {})
            aliases.update(duplicate_aliases)
            atomic_write_json(
                dedup_ledger_path,
                {"updated_at": time.time(), "duplicate_to_canonical": aliases},
                mode=0o600,
            )

    contour_counts = {CONTOUR_MAC_LOCAL: 0, CONTOUR_CLOUD_24X7: 0}
    for row in merged_tasks.values():
        if str(row.get("status")) in TERMINAL_TASK_STATUSES:
            continue
        contour, _ = classify_workload(
            str(row.get("id") or ""),
            f"{row.get('title', '')} {row.get('details', '')} {row.get('agent_prompt', '')}",
            str(row.get("target_project") or ""),
        )
        contour_counts[contour] = contour_counts.get(contour, 0) + 1

    return {
        "total_tasks": len(merged_tasks),
        "new_to_mac": new_to_mac,
        "new_to_cloud": new_to_cloud,
        "lww_updates": lww_updates,
        "duplicates_collapsed": len(duplicate_aliases),
        "duplicate_aliases": duplicate_aliases,
        "advisors_synced": len(merged_advisors),
        "active_tasks_by_contour": contour_counts,
    }


# ---------------------------------------------------------------------------
# 2. Single-Owner Task Execution Leases & Monotonic `cron_leader_fence.json`
# ---------------------------------------------------------------------------

@contextlib.contextmanager
def _exclusive_lock(lock_path: Path) -> Iterator[None]:
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


@dataclass(frozen=True)
class ClaimResult:
    acquired: bool
    reason: str
    contour: str
    owner_host: str
    fencing_token: int
    lease_token: str


class TaskExecutionLeaseStore:
    """
    Atomic cross-host execution claim store (`task_execution_leases.json`).
    Prevents MacBook and Cloud from ever executing the same approved Lifelog task or cron job,
    and rejects claims that violate contour affinity (`mac_local` vs `cloud_24x7`).
    """

    def __init__(self, state_path: Path) -> None:
        self.state_path = state_path
        self.lock_path = state_path.with_suffix(".lock")

    def _load_unlocked(self) -> Dict[str, Any]:
        if not self.state_path.is_file():
            return {"fencing_counter": 0, "claims": {}, "completed_idempotency_keys": {}}
        try:
            obj = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(obj, dict):
                obj.setdefault("fencing_counter", 0)
                obj.setdefault("claims", {})
                obj.setdefault("completed_idempotency_keys", {})
                return obj
        except Exception:
            pass
        raise PolicyViolationError(f"Corrupt execution lease store (fail-closed): '{self.state_path}'")

    def claim_workload(
        self,
        workload_id: str,
        *,
        claiming_contour: str,
        owner_host: str,
        command_or_prompt: str = "",
        target_project: str = "",
        idempotency_key: str = "",
        ttl_seconds: float = 900.0,
        now: Optional[float] = None,
    ) -> ClaimResult:
        if claiming_contour not in (CONTOUR_MAC_LOCAL, CONTOUR_CLOUD_24X7):
            raise PolicyViolationError(f"Invalid claiming contour: {claiming_contour!r}")

        required_contour, reason = classify_workload(
            workload_id,
            command_or_prompt=command_or_prompt,
            target_project=target_project,
        )
        if claiming_contour == CONTOUR_CLOUD_24X7 and required_contour == CONTOUR_MAC_LOCAL:
            return ClaimResult(
                acquired=False,
                reason=f"contour_mismatch_requires_mac_local:{reason}",
                contour=required_contour,
                owner_host="",
                fencing_token=0,
                lease_token="",
            )

        ts = float(now if now is not None else time.time())
        idem = idempotency_key.strip() or hashlib.sha256(
            f"{workload_id}|{command_or_prompt}".encode("utf-8")
        ).hexdigest()[:24]

        with _exclusive_lock(self.lock_path):
            state = self._load_unlocked()
            done_map: Dict[str, Any] = state["completed_idempotency_keys"]
            if idem in done_map:
                return ClaimResult(
                    acquired=False,
                    reason="already_completed_idempotency_key",
                    contour=required_contour,
                    owner_host=str(done_map[idem].get("owner_host") or ""),
                    fencing_token=int(done_map[idem].get("fencing_token") or 0),
                    lease_token="",
                )

            claims: Dict[str, Any] = state["claims"]
            existing = claims.get(workload_id)
            if isinstance(existing, dict) and float(existing.get("expires_at") or 0.0) > ts:
                return ClaimResult(
                    acquired=False,
                    reason=f"active_lease_held_by:{existing.get('owner_host')}",
                    contour=required_contour,
                    owner_host=str(existing.get("owner_host") or ""),
                    fencing_token=int(existing.get("fencing_token") or 0),
                    lease_token="",
                )

            next_fence = int(state.get("fencing_counter") or 0) + 1
            lease_tok = secrets.token_hex(16)
            state["fencing_counter"] = next_fence
            claims[workload_id] = {
                "workload_id": workload_id,
                "contour": claiming_contour,
                "owner_host": owner_host,
                "fencing_token": next_fence,
                "lease_token": lease_tok,
                "idempotency_key": idem,
                "claimed_at": ts,
                "expires_at": round(ts + max(10.0, ttl_seconds), 3),
            }
            atomic_write_json(self.state_path, state, mode=0o600)
            return ClaimResult(
                acquired=True,
                reason="acquired",
                contour=required_contour,
                owner_host=owner_host,
                fencing_token=next_fence,
                lease_token=lease_tok,
            )

    def complete_workload(
        self,
        workload_id: str,
        *,
        lease_token: str,
        now: Optional[float] = None,
    ) -> bool:
        ts = float(now if now is not None else time.time())
        with _exclusive_lock(self.lock_path):
            state = self._load_unlocked()
            claims: Dict[str, Any] = state["claims"]
            cur = claims.get(workload_id)
            if not isinstance(cur, dict) or not secrets.compare_digest(str(cur.get("lease_token") or ""), lease_token):
                return False
            idem = str(cur.get("idempotency_key") or "")
            if idem:
                state["completed_idempotency_keys"][idem] = {
                    "workload_id": workload_id,
                    "owner_host": cur.get("owner_host"),
                    "fencing_token": cur.get("fencing_token"),
                    "completed_at": ts,
                }
            claims.pop(workload_id, None)
            atomic_write_json(self.state_path, state, mode=0o600)
            return True


def update_leader_fence(
    fence_path: Path,
    *,
    active_runner: str,
    ttl_seconds: float = 86400.0 * 7,
    now: Optional[float] = None,
) -> Dict[str, Any]:
    """
    Atomically advance `cron_leader_fence.json` (`active_runner: 'mac' | 'cloud'`) with a
    monotonically increasing `epoch` + `fencingToken` and CSPRNG `lease_token` (`Edge Case #5`).
    Compatible with `cloud-hetzner/unified_cron_cutover.py` and `agy_sidecar_scheduler.py`.
    """
    if active_runner not in ("mac", "cloud"):
        raise PolicyViolationError(f"active_runner must be 'mac' or 'cloud', got {active_runner!r}")
    ts = float(now if now is not None else time.time())
    lock_path = fence_path.with_suffix(".lock")
    with _exclusive_lock(lock_path):
        prev_epoch = 0
        if fence_path.is_file():
            try:
                prev = json.loads(fence_path.read_text(encoding="utf-8"))
                prev_epoch = max(int(prev.get("epoch") or 0), int(prev.get("fencingToken") or 0))
            except Exception as exc:
                raise PolicyViolationError(f"Corrupt cron_leader_fence.json: {exc}") from exc

        new_epoch = prev_epoch + 1
        payload = {
            "active_runner": active_runner,
            "epoch": new_epoch,
            "fencingToken": new_epoch,
            "lease_token": secrets.token_hex(24),
            "updated_at_epoch": round(ts, 3),
            "expires_at_epoch": round(ts + max(60.0, ttl_seconds), 3),
        }
        atomic_write_json(fence_path, payload, mode=0o600)
        return payload


def verify_leader_fence_state(
    fence_path: Path,
    expected_runner: str,
    now: Optional[float] = None,
) -> Tuple[bool, str]:
    """Fail-closed check confirming `fence_path` authorizes `expected_runner` (`'mac'` or `'cloud'`)."""
    if not fence_path.is_file() or os.path.islink(str(fence_path)):
        return False, "missing_or_symlink_leader_fence"
    try:
        obj = json.loads(fence_path.read_text(encoding="utf-8"))
    except Exception:
        return False, "corrupt_leader_fence_json"
    if not isinstance(obj, dict):
        return False, "invalid_leader_fence_schema"
    runner = str(obj.get("active_runner") or "")
    if runner != expected_runner:
        return False, f"active_runner_is_{runner or 'unset'}"
    ts = float(now if now is not None else time.time())
    exp = obj.get("expires_at_epoch")
    if isinstance(exp, (int, float)) and float(exp) < ts:
        return False, "leader_fence_lease_expired"
    return True, f"authorized_epoch_{obj.get('epoch', 0)}"
