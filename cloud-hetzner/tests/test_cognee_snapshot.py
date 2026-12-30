#!/usr/bin/env python3
"""
Tests for `cognee_snapshot.py` (signed Mac -> cloud replica of the Cognee memory index):
- build -> verify -> apply round trip, one rollback generation kept
- forged, tampered, replayed and half-arrived snapshots never reach the index
- hostile tar members are refused before anything is swapped
- a new index that answers worse than the old one is rolled back
"""

from __future__ import annotations

import datetime as dt
import io
import json
import os
import shutil
import sqlite3
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

CLOUD_DIR = Path(__file__).resolve().parents[1]
if str(CLOUD_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_DIR))

import cognee_snapshot as cs  # noqa: E402

KEY = b"unit-test-signing-key-0123456789abcdef"
T1 = dt.datetime(2026, 12, 22, 5, 17, 0, tzinfo=dt.timezone.utc)
T2 = dt.datetime(2026, 12, 23, 5, 17, 0, tzinfo=dt.timezone.utc)


def make_index(root: Path, docs: int, marker: str) -> None:
    db_dir = root / "data" / "system" / "databases"
    db_dir.mkdir(parents=True)
    con = sqlite3.connect(str(db_dir / "cognee_db"))
    con.execute("CREATE TABLE datasets (id TEXT PRIMARY KEY, name TEXT)")
    con.execute("CREATE TABLE data (id TEXT PRIMARY KEY, dataset_id TEXT)")
    con.execute("INSERT INTO datasets VALUES ('d1', 'notes'), ('d2', 'empty_set')")
    con.executemany("INSERT INTO data VALUES (?, 'd1')", [(f"doc{i}",) for i in range(docs)])
    con.commit()
    con.close()
    (db_dir / "cognee_graph_kuzu").write_bytes(marker.encode() * 500)
    lance = db_dir / "cognee.lancedb" / "notes.lance"
    lance.mkdir(parents=True)
    (lance / "fragment.bin").write_bytes(os.urandom(2048))
    (db_dir / "cache.db").write_bytes(b"volatile query cache")
    (root / "data" / "storage").mkdir(parents=True)
    (root / "data" / "storage" / "a.txt").write_text(marker, encoding="utf-8")
    (root / "data" / "gdrive_raw_cache").mkdir()
    (root / "data" / "gdrive_raw_cache" / "raw.pdf").write_bytes(b"raw download")
    (root / "prepared_docs" / "notes").mkdir(parents=True)
    (root / "prepared_docs" / "notes" / "n1.md").write_text(f"# note {marker}\n", encoding="utf-8")


def healthy_probe(_index_dir: Path, names: Sequence[str]) -> Optional[Dict[str, Any]]:
    return {"datasets": {n: (3 if n == "notes" else 0) for n in names}, "graph_nodes": 12, "errors": {}}


def no_sleep(_seconds: float) -> None:
    return None


class CogneeSnapshotTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.mac = self.tmp / "mac-index"
        self.cloud = self.tmp / "cloud-index"
        self.out = self.tmp / "out"
        make_index(self.mac, docs=5, marker="new")
        make_index(self.cloud, docs=3, marker="old")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _build(self, now: dt.datetime = T1):
        return cs.build_snapshot(self.mac, self.out, KEY, now=now, sleep=no_sleep)

    def test_round_trip_swaps_index_and_keeps_one_rollback_copy(self) -> None:
        archive, manifest_path, manifest = self._build()
        self.assertEqual(manifest["snapshot_id"], "20261222T051700Z")
        self.assertEqual(manifest["datasets"], {"notes": 5, "empty_set": 0})
        cs.verify_manifest(json.loads(manifest_path.read_text(encoding="utf-8")), KEY)
        self.assertFalse(list(self.out.glob("stage-*")))

        with tarfile.open(archive, "r:gz") as tar:
            names = tar.getnames()
        self.assertIn("data/system/databases/cognee_graph_kuzu", names)
        self.assertIn("prepared_docs/notes/n1.md", names)
        # Query cache and raw download cache stay on the Mac.
        self.assertFalse([n for n in names if "cache.db" in n or "gdrive_raw_cache" in n])
        self.assertEqual(len(names), manifest["file_count"])

        result = cs.apply_snapshot(archive, manifest, self.cloud, probe=healthy_probe)
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["probe"]["datasets_with_hits"], 1)
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "new")
        self.assertEqual(cs.read_dataset_counts(self.cloud), {"notes": 5, "empty_set": 0})
        prev = self.cloud / "data.prev-20261222T051700Z"
        self.assertEqual((prev / "storage" / "a.txt").read_text(encoding="utf-8"), "old")
        self.assertFalse(list(self.cloud.glob(".snapshot-incoming-*")))

        # A second night replaces the rollback copy instead of piling generations up.
        (self.mac / "data" / "storage" / "a.txt").write_text("newer", encoding="utf-8")
        archive2, _, manifest2 = self._build(now=T2)
        self.assertTrue(cs.apply_snapshot(archive2, manifest2, self.cloud, probe=healthy_probe)["ok"])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "newer")
        self.assertEqual([p.name for p in self.cloud.glob("data.prev-*")], ["data.prev-20261223T051700Z"])
        self.assertEqual(len(list(self.cloud.glob("prepared_docs.prev-*"))), 1)

    def _inbox_with(self, archive: Path, manifest_path: Path) -> Path:
        inbox = self.tmp / "inbox"
        inbox.mkdir(exist_ok=True)
        shutil.copy2(archive, inbox / archive.name)
        shutil.copy2(manifest_path, inbox / manifest_path.name)
        return inbox

    def test_receive_applies_only_authentic_untampered_new_snapshots(self) -> None:
        archive, manifest_path, manifest = self._build()
        state_file = self.tmp / "state" / "state.json"
        applied: List[str] = []

        def apply_fn(arc: Path, _mpath: Path, man: Dict[str, Any]) -> Dict[str, Any]:
            applied.append(man["snapshot_id"])
            return cs.apply_snapshot(arc, man, self.cloud, probe=healthy_probe)

        # 1. Signed with a different key (any other tailnet device can drop files).
        inbox = self._inbox_with(archive, manifest_path)
        outcome = cs.receive(inbox, state_file, b"some-other-key-that-is-long-enough-000", apply_fn)
        self.assertEqual(outcome["status"], "rejected")
        self.assertIn("signature", outcome["rejected"][0]["reason"])
        self.assertEqual(list(inbox.iterdir()), [])

        # 2. Authentic manifest, archive changed in transit.
        inbox = self._inbox_with(archive, manifest_path)
        data = bytearray((inbox / archive.name).read_bytes())
        data[len(data) // 2] ^= 0xFF
        (inbox / archive.name).write_bytes(bytes(data))
        outcome = cs.receive(inbox, state_file, KEY, apply_fn)
        self.assertEqual(outcome["status"], "rejected")
        self.assertIn("checksum", outcome["rejected"][0]["reason"])

        # 3. Manifest edited after signing.
        inbox = self._inbox_with(archive, manifest_path)
        forged = dict(manifest, datasets={"notes": 999})
        (inbox / manifest_path.name).write_text(json.dumps(forged), encoding="utf-8")
        self.assertEqual(cs.receive(inbox, state_file, KEY, apply_fn)["status"], "rejected")

        self.assertEqual(applied, [])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")

        # 4. The real thing goes through and the inbox is emptied.
        inbox = self._inbox_with(archive, manifest_path)
        outcome = cs.receive(inbox, state_file, KEY, apply_fn)
        self.assertEqual(outcome["status"], "applied")
        self.assertEqual(json.loads(state_file.read_text(encoding="utf-8"))["last_applied_id"], manifest["snapshot_id"])
        self.assertEqual(list(inbox.iterdir()), [])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "new")

        # 5. Replaying the same signed snapshot later does nothing.
        inbox = self._inbox_with(archive, manifest_path)
        outcome = cs.receive(inbox, state_file, KEY, apply_fn)
        self.assertEqual(outcome["status"], "rejected")
        self.assertIn("not newer", outcome["rejected"][0]["reason"])
        self.assertEqual(applied, [manifest["snapshot_id"]])

    def test_receive_waits_for_the_archive_and_drops_orphans(self) -> None:
        archive, manifest_path, manifest = self._build()
        inbox = self.tmp / "inbox"
        inbox.mkdir()
        shutil.copy2(manifest_path, inbox / manifest_path.name)
        unrelated = inbox / "holiday-photo.jpg"
        unrelated.write_bytes(b"not ours")
        state_file = self.tmp / "state.json"

        def must_not_apply(*_args: Any) -> Dict[str, Any]:
            raise AssertionError("nothing should be applied")

        outcome = cs.receive(inbox, state_file, KEY, must_not_apply)
        self.assertEqual(outcome["status"], "waiting")
        self.assertTrue((inbox / manifest_path.name).exists())

        later = (inbox / manifest_path.name).stat().st_mtime + cs.ORPHAN_MAX_AGE_SEC + 60
        outcome = cs.receive(inbox, state_file, KEY, must_not_apply, now=later)
        self.assertEqual(outcome["status"], "rejected")
        self.assertFalse((inbox / manifest_path.name).exists())

        shutil.copy2(archive, inbox / archive.name)
        later = (inbox / archive.name).stat().st_mtime + cs.ORPHAN_MAX_AGE_SEC + 60
        cs.receive(inbox, state_file, KEY, must_not_apply, now=later)
        # Only our own stale files are cleaned up. Other Taildrop files are left alone.
        self.assertEqual([p.name for p in inbox.iterdir()], ["holiday-photo.jpg"])

    def _hostile_archive(self, build) -> Path:
        path = self.tmp / "hostile.tar.gz"
        with tarfile.open(path, "w:gz") as tar:
            ok = tarfile.TarInfo("data/system/databases/cognee_db")
            ok.size = 4
            tar.addfile(ok, io.BytesIO(b"fake"))
            build(tar)
        return path

    def test_hostile_archive_members_never_touch_the_index(self) -> None:
        def traversal(tar: tarfile.TarFile) -> None:
            info = tarfile.TarInfo("data/../../escape.txt")
            info.size = 3
            tar.addfile(info, io.BytesIO(b"bad"))

        def absolute(tar: tarfile.TarFile) -> None:
            info = tarfile.TarInfo("/etc/cron.d/evil")
            info.size = 3
            tar.addfile(info, io.BytesIO(b"bad"))

        def foreign_top(tar: tarfile.TarFile) -> None:
            info = tarfile.TarInfo(".venv/bin/python")
            info.size = 3
            tar.addfile(info, io.BytesIO(b"bad"))

        def symlink(tar: tarfile.TarFile) -> None:
            info = tarfile.TarInfo("data/storage/link")
            info.type = tarfile.SYMTYPE
            info.linkname = "/etc/passwd"
            tar.addfile(info)

        def hardlink(tar: tarfile.TarFile) -> None:
            info = tarfile.TarInfo("data/storage/hard")
            info.type = tarfile.LNKTYPE
            info.linkname = "data/system/databases/cognee_db"
            tar.addfile(info)

        manifest = {"snapshot_id": "20261222T051700Z"}
        for build in (traversal, absolute, foreign_top, symlink, hardlink):
            with self.subTest(case=build.__name__):
                with self.assertRaises(cs.SnapshotError):
                    cs.apply_snapshot(self._hostile_archive(build), manifest, self.cloud, probe=healthy_probe)
                self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")
                self.assertFalse(list(self.cloud.glob(".snapshot-incoming-*")))
                self.assertFalse(list(self.cloud.glob("data.prev-*")))
        self.assertFalse((self.tmp / "escape.txt").exists())

    def test_worse_recall_after_the_swap_rolls_back(self) -> None:
        archive, _, manifest = self._build()
        calls: List[int] = []

        def degrading_probe(_index_dir: Path, names: Sequence[str]) -> Optional[Dict[str, Any]]:
            calls.append(1)
            hits = 3 if len(calls) == 1 else 0
            return {"datasets": {n: (hits if n == "notes" else 0) for n in names}, "graph_nodes": 12, "errors": {}}

        result = cs.apply_snapshot(archive, manifest, self.cloud, probe=degrading_probe)
        self.assertFalse(result["ok"])
        self.assertIn("notes", result["reason"])
        self.assertEqual(len(calls), 2)
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")
        self.assertEqual((self.cloud / "prepared_docs" / "notes" / "n1.md").read_text(encoding="utf-8"), "# note old\n")
        self.assertEqual(cs.read_dataset_counts(self.cloud), {"notes": 3, "empty_set": 0})
        leftovers = [p.name for p in self.cloud.iterdir() if ".prev-" in p.name or ".rejected-" in p.name]
        self.assertEqual(leftovers, [])

        # A probe that dies counts as a failure too, the old index stays.
        result = cs.apply_snapshot(archive, manifest, self.cloud, probe=lambda _d, _n: None)
        self.assertFalse(result["ok"])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")

    def test_probe_comparison_rules(self) -> None:
        good = {"datasets": {"a": 3, "b": 2}, "graph_nodes": 9}
        self.assertEqual(cs.compare_probes(good, good, {"a": 4, "b": 1}), [])
        # A dataset that was deleted or emptied on the Mac is not a regression.
        self.assertEqual(cs.compare_probes(good, {"datasets": {"a": 3}, "graph_nodes": 9}, {"a": 4}), [])
        self.assertEqual(cs.compare_probes(good, {"datasets": {"a": 3, "b": 0}, "graph_nodes": 9}, {"a": 4, "b": 0}), [])
        self.assertTrue(cs.compare_probes(good, {"datasets": {"a": 3, "b": 0}, "graph_nodes": 9}, {"a": 4, "b": 1}))
        self.assertTrue(cs.compare_probes(good, {"datasets": {"a": 3, "b": 2}, "graph_nodes": 0}, {"a": 4, "b": 1}))
        self.assertTrue(cs.compare_probes(None, {"datasets": {"a": 0}, "graph_nodes": 0}, {"a": 4}))
        # First install on an empty node: any answer is acceptable.
        self.assertEqual(cs.compare_probes(None, {"datasets": {"a": 1}, "graph_nodes": None}, {"a": 4}), [])

    def test_staging_retries_while_the_index_is_being_written(self) -> None:
        real_clone = cs._clone_tree
        sleeps: List[float] = []
        state = {"calls": 0}

        def busy_clone(src: Path, dst: Path) -> None:
            state["calls"] += 1
            real_clone(src, dst)
            if state["calls"] == 1:
                (self.mac / "data" / "system" / "databases" / "cognee_graph_kuzu").write_bytes(b"written mid copy")

        cs._clone_tree = busy_clone
        try:
            stage = self.tmp / "stage"
            cs.stage_index(self.mac, stage, sleep=sleeps.append)
        finally:
            cs._clone_tree = real_clone
        self.assertEqual(len(sleeps), 1)
        self.assertEqual((stage / "data" / "system" / "databases" / "cognee_graph_kuzu").read_bytes(), b"written mid copy")

        def always_busy(src: Path, dst: Path) -> None:
            real_clone(src, dst)
            with open(self.mac / "data" / "system" / "databases" / "cognee_graph_kuzu", "ab") as fh:
                fh.write(b"x")

        cs._clone_tree = always_busy
        try:
            with self.assertRaises(cs.SnapshotError):
                cs.stage_index(self.mac, stage, attempts=3, sleep=no_sleep)
        finally:
            cs._clone_tree = real_clone
        self.assertFalse(stage.exists())

    def test_signing_key_must_be_private_and_long(self) -> None:
        key_file = self.tmp / "conf" / "snapshot.key"
        self.assertTrue(cs.init_key(key_file))
        self.assertFalse(cs.init_key(key_file))
        self.assertEqual(key_file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(len(cs.load_key(key_file)), 64)
        os.chmod(key_file, 0o644)
        with self.assertRaises(cs.SnapshotError):
            cs.load_key(key_file)
        short = self.tmp / "short.key"
        short.write_text("abc\n", encoding="ascii")
        os.chmod(short, 0o600)
        with self.assertRaises(cs.SnapshotError):
            cs.load_key(short)
        with self.assertRaises(cs.SnapshotError):
            cs.load_key(self.tmp / "missing.key")

    def test_send_checks_the_target_retries_and_never_trusts_a_silent_exit_zero(self) -> None:
        class Result:
            def __init__(self, code: int, stdout: str = "", stderr: str = "") -> None:
                self.returncode = code
                self.stdout = stdout
                self.stderr = stderr

        targets = "100.64.0.7\tagy-cloud\n100.64.0.9\told-phone\toffline; last seen 90h ago\n"
        copies: List[List[str]] = []
        envs: List[Dict[str, str]] = []

        def make_run(cp_results: List[Result], target_listing: str = targets):
            def run(cmd: List[str], **kwargs: Any) -> Result:
                envs.append(kwargs.get("env") or {})
                if "--targets" in cmd:
                    return Result(0, stdout=target_listing)
                copies.append(cmd)
                return cp_results[min(len(copies), len(cp_results)) - 1]
            return run

        files = [Path("a.tar.gz"), Path("a.manifest.json")]
        cs.send_files(files, "agy-cloud", "/bin/tailscale",
                      run=make_run([Result(1, stderr="peer offline"), Result(1, stderr="peer offline"), Result(0)]),
                      sleep=no_sleep)
        self.assertEqual(len(copies), 3)
        self.assertEqual(copies[0][1:3], ["file", "cp"])
        # Archive first: the manifest is the "complete" marker on the other side.
        self.assertEqual(copies[0][-3:], ["a.tar.gz", "a.manifest.json", "agy-cloud:"])
        # launchd gives no terminal, so every call must force command-line mode.
        self.assertTrue(envs and all(env.get("TAILSCALE_BE_CLI") == "1" for env in envs))

        # The macOS app binary exits 0 without sending anything when it thinks it is a GUI launch.
        gui = Result(0, stdout="The Tailscale GUI failed to start: Cannot run Tailscale GUI. Another instance is already running.\n")
        copies.clear()
        with self.assertRaises(cs.SnapshotError):
            cs.send_files(files, "agy-cloud", "/bin/tailscale", attempts=2, run=make_run([gui]), sleep=no_sleep)
        self.assertEqual(len(copies), 2)

        # Same failure seen one step earlier: the target listing is the GUI message, nothing is sent.
        copies.clear()
        with self.assertRaises(cs.SnapshotError) as ctx:
            cs.send_files(files, "agy-cloud", "/bin/tailscale", attempts=2,
                          run=make_run([Result(0)], target_listing=gui.stdout), sleep=no_sleep)
        self.assertIn("not a Taildrop target", str(ctx.exception))
        self.assertEqual(copies, [])

        # An offline peer is reported as such and nothing is sent.
        with self.assertRaises(cs.SnapshotError) as ctx:
            cs.send_files(files, "old-phone", "/bin/tailscale", attempts=1, run=make_run([Result(0)]), sleep=no_sleep)
        self.assertIn("offline", str(ctx.exception))
        self.assertEqual(copies, [])

    def test_stale_replica_alert_fires_once_a_day_after_three_days(self) -> None:
        applied = dt.datetime(2026, 12, 22, 4, 42, 59, tzinfo=dt.timezone.utc)
        state = {"last_applied_at": "2026-12-22T04:42:59Z"}
        hour = 3600.0
        self.assertIsNone(cs.staleness_alert(state, applied.timestamp() + 71 * hour, 72))
        message = cs.staleness_alert(state, applied.timestamp() + 96 * hour, 72)
        self.assertIn("4 days", message or "")
        # Already alerted 2 hours ago: stay quiet until a day has passed.
        alerted = dict(state, last_stale_alert_epoch=applied.timestamp() + 94 * hour)
        self.assertIsNone(cs.staleness_alert(alerted, applied.timestamp() + 96 * hour, 72))
        self.assertIsNotNone(cs.staleness_alert(alerted, applied.timestamp() + 120 * hour, 72))
        # Nothing applied yet, or alerts switched off.
        self.assertIsNone(cs.staleness_alert({}, applied.timestamp(), 72))
        self.assertIsNone(cs.staleness_alert(state, applied.timestamp() + 999 * hour, 0))

        # A dead alert endpoint must never break the receiver.
        original = cs.LIFELOG_NOTIFY_URL
        cs.LIFELOG_NOTIFY_URL = "http://127.0.0.1:9/api/v1/notify"
        try:
            self.assertFalse(cs.notify_ops("title", "body"))
        finally:
            cs.LIFELOG_NOTIFY_URL = original

    def test_alert_carries_the_bearer_token_because_the_daemon_rejects_anonymous_posts(self) -> None:
        import http.server
        import threading

        seen: List[Dict[str, Any]] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self) -> None:  # noqa: N802 - http.server API
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                ok = self.headers.get("Authorization") == "Bearer test-token-value"
                seen.append({"auth_ok": ok, "payload": json.loads(body or b"{}")})
                self.send_response(200 if ok else 401)
                self.end_headers()

            def log_message(self, *args: Any) -> None:
                return

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        saved = (cs.LIFELOG_NOTIFY_URL, cs.LIFELOG_TOKEN_FILE)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                token_file = Path(tmp) / "auth_token.txt"
                token_file.write_text("test-token-value\n", encoding="utf-8")
                cs.LIFELOG_NOTIFY_URL = f"http://127.0.0.1:{server.server_address[1]}/api/v1/notify"
                cs.LIFELOG_TOKEN_FILE = str(token_file)
                self.assertTrue(cs.notify_ops("Memory replica is stale", "No new snapshot"))
                self.assertTrue(seen[-1]["auth_ok"])
                self.assertEqual(seen[-1]["payload"]["title"], "Memory replica is stale")
                self.assertEqual(seen[-1]["payload"]["advisor_key"], "ops")
                # No token file: the daemon answers 401 and the alert is reported as not delivered.
                cs.LIFELOG_TOKEN_FILE = str(Path(tmp) / "missing.txt")
                self.assertFalse(cs.notify_ops("title", "body"))
        finally:
            cs.LIFELOG_NOTIFY_URL, cs.LIFELOG_TOKEN_FILE = saved
            server.shutdown()
            server.server_close()

    def test_assistant_reads_the_replica_through_a_read_only_view_and_never_gets_the_writable_knob(self) -> None:
        unit = (CLOUD_DIR / "systemd" / "day-copilot-cloud.service").read_text(encoding="utf-8")
        settings = [ln.strip() for ln in unit.splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
        self.assertIn("Environment=DAY_COPILOT_COGNEE_REPLICA_DIR=/opt/agy-cloud-ops/cognee-replica-view", settings)
        # The leading "-" keeps the daemon bootable on a node that has no index yet.
        self.assertIn("ReadOnlyPaths=-/home/agy/.gemini/antigravity/scratch/cognee-memory", settings)
        # COGNEE_MEMORY_DIR is the writable knob: ledger sync and the daily hygiene follow it.
        self.assertFalse([ln for ln in settings if "COGNEE_MEMORY_DIR" in ln])

        addons = (CLOUD_DIR / "deploy_cloud_ops_addons.sh").read_text(encoding="utf-8")
        view_lines = [ln for ln in addons.splitlines() if "cognee-replica-view" in ln and not ln.lstrip().startswith("#")]
        index = "/home/agy/.gemini/antigravity/scratch/cognee-memory"
        targets = sorted(ln.split()[2] for ln in view_lines if ln.lstrip().startswith("ln "))
        # Prepared docs for the keyword scan, the vector store and its interpreter for the semantic pass.
        self.assertEqual(
            targets,
            [f"{index}/.venv", f"{index}/data/system/databases/cognee.lancedb", f"{index}/prepared_docs"],
        )
        # No .env, no graph and no relational database in the view, and never the whole data folder.
        for forbidden in ("/.env", "cognee_graph", "cognee_db", 'cognee-memory/data "'):
            self.assertFalse([ln for ln in view_lines if forbidden in ln], forbidden)

    def test_receiver_switches_the_retired_cloud_side_sync_off_when_a_deploy_brings_it_back(self) -> None:
        class Result:
            def __init__(self, stdout: str) -> None:
                self.stdout = stdout
                self.returncode = 0

        def make_run(states: Dict[Tuple[str, str], str], calls: List[List[str]]):
            def run(cmd: List[str], **_kwargs: Any) -> Result:
                calls.append(cmd)
                return Result(states.get((cmd[2], cmd[1]), "inactive") + "\n")
            return run

        timer, service = cs.RETIRED_CLOUD_SYNC_UNITS
        original_which = cs.shutil.which
        cs.shutil.which = lambda name: "/usr/bin/" + name
        try:
            # Normal state: the timer is gone, nothing gets touched.
            calls: List[List[str]] = []
            quiet = {(timer, "is-enabled"): "not-found", (timer, "is-active"): "inactive", (service, "is-active"): "inactive"}
            self.assertFalse(cs.retire_cloud_side_sync(run=make_run(quiet, calls)))
            self.assertFalse([c for c in calls if c[1] in ("disable", "stop")])

            # A deploy from an older checkout enabled it again, or a rebuild is already running.
            for states in (
                {**quiet, (timer, "is-enabled"): "enabled"},
                {**quiet, (timer, "is-active"): "active"},
                {**quiet, (service, "is-active"): "activating"},
            ):
                calls = []
                self.assertTrue(cs.retire_cloud_side_sync(run=make_run(states, calls)))
                self.assertIn(["systemctl", "disable", "--now", timer], calls)
                self.assertIn(["systemctl", "stop", service], calls)

            # No systemd (the Mac): never an error, never a call.
            cs.shutil.which = lambda name: None
            calls = []
            self.assertFalse(cs.retire_cloud_side_sync(run=make_run(quiet, calls)))
            self.assertEqual(calls, [])
        finally:
            cs.shutil.which = original_which

    def test_cloud_agents_get_the_read_only_replica_and_never_the_writable_memory_dir(self) -> None:
        import mcp_sidecar_migrator as migrator

        mac_home, linux_home = "/Users/someone", "/home/agy"
        out = migrator.transform_mcp_config(
            {
                "mcpServers": {
                    "day_copilot": {
                        "command": "/usr/bin/python3",
                        "args": [f"{mac_home}/Projects/day-copilot/day_copilot/mcp_server.py"],
                        "env": {"COGNEE_MEMORY_DIR": f"{mac_home}/Projects/agent-mcp-hub/cognee-memory"},
                    }
                }
            },
            mac_home,
            linux_home,
        )
        env = out["mcpServers"]["day_copilot"]["env"]
        self.assertEqual(env["DAY_COPILOT_COGNEE_REPLICA_DIR"], "/opt/agy-cloud-ops/cognee-replica-view")
        self.assertNotIn("COGNEE_MEMORY_DIR", env)
        # One location shared by the service unit, the agent config and the deploy script.
        unit = (CLOUD_DIR / "systemd" / "day-copilot-cloud.service").read_text(encoding="utf-8")
        self.assertIn(f"DAY_COPILOT_COGNEE_REPLICA_DIR={migrator.CLOUD_COGNEE_REPLICA_VIEW_DIR}\n", unit)

    def test_backup_failure_alert_sends_the_bearer_token(self) -> None:
        addons = (CLOUD_DIR / "deploy_cloud_ops_addons.sh").read_text(encoding="utf-8")
        alert = addons[addons.index("Cloud Backup Failed") - 400:addons.index("Cloud Backup Failed")]
        self.assertIn("auth_token.txt", alert)
        self.assertIn('-H "Authorization: Bearer ${TOKEN}"', alert)

    def test_deploy_scripts_install_the_receiver_and_retire_the_cloud_side_sync(self) -> None:
        addons = (CLOUD_DIR / "deploy_cloud_ops_addons.sh").read_text(encoding="utf-8")
        bootstrap = (CLOUD_DIR / "bootstrap_hetzner_ubuntu.sh").read_text(encoding="utf-8")
        sync = (CLOUD_DIR / "sync_mac_to_hetzner.sh").read_text(encoding="utf-8")

        self.assertIn('install -m 0755 "$SCRIPT_DIR/cognee_snapshot.py" "$OPS_ROOT/cognee_snapshot.py"', addons)
        unit = addons[addons.index("agy-cognee-snapshot-receive.service <<'UNIT'"):]
        unit = unit[: unit.index("\nUNIT\n")]
        self.assertIn("cognee_snapshot.py receive --owner agy", unit)
        # Root fetches and verifies, the unprivileged owner unpacks: no User= line here.
        self.assertNotIn("User=", unit)
        self.assertIn("systemctl enable --now agy-cognee-snapshot-receive.timer", addons)

        # The cloud node lacks the source material, so it must never rebuild the index itself.
        for script in (addons, bootstrap, sync):
            self.assertNotIn("enable --now cognee-nightly-sync.timer", script)
            self.assertNotIn("systemctl enable cognee-nightly-sync.timer", script)
            self.assertIn("disable --now cognee-nightly-sync.timer", script)
        self.assertFalse((CLOUD_DIR / "systemd" / "cognee-nightly-sync.timer").exists())
        self.assertFalse((CLOUD_DIR / "systemd" / "cognee-nightly-sync.service").exists())

    def _graph_paths(self, root: Path) -> Tuple[Path, Path]:
        db_dir = root / "data" / "system" / "databases"
        return db_dir / "cognee_graph_kuzu", db_dir / "cognee_graph_kuzu.wal"

    def _fake_engine_python(self) -> None:
        python = self.mac / ".venv" / "bin" / "python"
        python.parent.mkdir(parents=True)
        python.write_text("#!/bin/sh\n", encoding="utf-8")

    def test_graph_journal_is_folded_into_the_staged_graph_before_packing(self) -> None:
        live_graph, live_journal = self._graph_paths(self.mac)
        # What any Cognee process leaves behind after opening the graph on the Mac.
        record = b"\x9a\x00" + b"/Users/example/idx/.venv/lib/ladybug_extensions/v1/osx_arm64/libjson.lbug_extension" + b"\x00"
        live_journal.write_bytes(record)
        self._fake_engine_python()
        dylibs = self.mac / ".venv" / "lib" / "python3.11" / "site-packages" / "psycopg2" / ".dylibs"
        dylibs.mkdir(parents=True)
        (dylibs / "libssl.3.dylib").write_bytes(b"")
        live_before = live_graph.read_bytes()
        calls: List[Dict[str, Any]] = []

        class Proc:
            def __init__(self, code: int, out: str = "", err: str = "") -> None:
                self.returncode, self.stdout, self.stderr = code, out, err

        def checkpoint(cmd: Sequence[str], **kwargs: Any) -> Proc:
            calls.append({"cmd": list(cmd), **kwargs})
            graph = Path(cmd[-1])
            with open(graph, "ab") as fh:
                fh.write(b"+journal")
            graph.with_name(graph.name + ".wal").unlink()
            return Proc(0, "CHECKPOINT_OK\n")

        archive, _, manifest = cs.build_snapshot(self.mac, self.out, KEY, now=T1, sleep=no_sleep, run=checkpoint)
        self.assertEqual(len(calls), 1)
        cmd = calls[0]["cmd"]
        self.assertEqual(cmd[0], str(self.mac / ".venv" / "bin" / "python"))
        self.assertIn("-I", cmd)
        # The checkpoint runs on the staged copy. The live index is never opened or changed.
        self.assertTrue(cmd[-1].startswith(str(self.out)), cmd[-1])
        self.assertEqual(live_graph.read_bytes(), live_before)
        self.assertEqual(live_journal.read_bytes(), record)
        with tarfile.open(archive, "r:gz") as tar:
            names = tar.getnames()
            packed_graph = tar.extractfile("data/system/databases/cognee_graph_kuzu").read()
        self.assertFalse([n for n in names if n.endswith(".wal")], names)
        self.assertEqual(packed_graph, live_before + b"+journal")
        self.assertEqual(len(names), manifest["file_count"])
        self.assertTrue(cs.apply_snapshot(archive, manifest, self.cloud, probe=healthy_probe)["ok"])

        # The engine needs the OpenSSL copy bundled in the virtualenv, the way the Mac scripts load it.
        mac_env = cs.graph_runtime_env(self.mac, platform="darwin")
        self.assertEqual(mac_env["DYLD_FALLBACK_LIBRARY_PATH"].split(os.pathsep)[0], str(dylibs))
        linux_env = cs.graph_runtime_env(self.mac, platform="linux")
        self.assertEqual(linux_env.get("DYLD_FALLBACK_LIBRARY_PATH"), os.environ.get("DYLD_FALLBACK_LIBRARY_PATH"))

        # An empty journal has nothing to replay: it is dropped without starting the engine.
        calls.clear()
        live_journal.write_bytes(b"")
        archive, _, _ = cs.build_snapshot(self.mac, self.out, KEY, now=T2, sleep=no_sleep, run=checkpoint)
        self.assertEqual(calls, [])
        with tarfile.open(archive, "r:gz") as tar:
            self.assertFalse([n for n in tar.getnames() if n.endswith(".wal")])

    def test_a_journal_that_cannot_be_folded_is_never_shipped(self) -> None:
        _, live_journal = self._graph_paths(self.mac)
        live_journal.write_bytes(b"\x01records")

        class Proc:
            def __init__(self, code: int, out: str = "", err: str = "") -> None:
                self.returncode, self.stdout, self.stderr = code, out, err

        def nothing_left_behind() -> None:
            self.assertFalse(list(self.out.glob("stage-*")))
            self.assertFalse(list(self.out.glob("cognee-snapshot-*")))

        # No virtualenv next to the index: there is nothing that could replay the journal.
        with self.assertRaises(cs.SnapshotError):
            cs.build_snapshot(self.mac, self.out, KEY, now=T1, sleep=no_sleep, run=lambda *_a, **_k: Proc(0, "CHECKPOINT_OK"))
        nothing_left_behind()

        self._fake_engine_python()
        with self.assertRaises(cs.SnapshotError) as failed:
            cs.build_snapshot(self.mac, self.out, KEY, now=T1, sleep=no_sleep, run=lambda *_a, **_k: Proc(1, "", "Traceback\nRuntimeError: no engine"))
        self.assertIn("no engine", str(failed.exception))
        nothing_left_behind()

        # The engine said yes but the records are still there: do not trust it.
        with self.assertRaises(cs.SnapshotError):
            cs.build_snapshot(self.mac, self.out, KEY, now=T1, sleep=no_sleep, run=lambda *_a, **_k: Proc(0, "CHECKPOINT_OK"))
        nothing_left_behind()

    def test_receiver_refuses_a_journal_from_another_host_before_any_swap(self) -> None:
        _, live_journal = self._graph_paths(self.mac)
        foreign = b"\x9a\x00" + b"/Users/example/idx/.venv/lib/ladybug_extensions/v1/osx_arm64/libjson.lbug_extension" + b"\x00\x02"
        live_journal.write_bytes(foreign)
        real_fold = cs.fold_graph_journals
        # An older sender that ships the journal as it is.
        cs.fold_graph_journals = lambda *_a, **_k: []
        try:
            archive, _, manifest = self._build()
        finally:
            cs.fold_graph_journals = real_fold
        with tarfile.open(archive, "r:gz") as tar:
            self.assertIn("data/system/databases/cognee_graph_kuzu.wal", tar.getnames())
        probes: List[int] = []

        def counting_probe(index_dir: Path, names: Sequence[str]) -> Optional[Dict[str, Any]]:
            probes.append(1)
            return healthy_probe(index_dir, names)

        result = cs.apply_snapshot(archive, manifest, self.cloud, probe=counting_probe)
        self.assertFalse(result["ok"])
        self.assertIn("journal", result["reason"])
        self.assertIn("osx_arm64/libjson.lbug_extension", result["reason"])
        self.assertNotIn("/Users/example", result["reason"])
        self.assertEqual(probes, [])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")
        leftovers = [p.name for p in self.cloud.iterdir() if ".prev-" in p.name or ".rejected-" in p.name or "incoming" in p.name]
        self.assertEqual(leftovers, [])

        # A journal written on this very host replays fine and is left to the recall probe.
        local_extension = self.tmp / "ext" / "libjson.lbug_extension"
        local_extension.parent.mkdir()
        local_extension.write_bytes(b"")
        live_journal.write_bytes(b"\x9a\x00" + os.fsencode(str(local_extension)) + b"\x00\x02")
        cs.fold_graph_journals = lambda *_a, **_k: []
        try:
            archive, _, manifest = self._build(now=T2)
        finally:
            cs.fold_graph_journals = real_fold
        self.assertTrue(cs.apply_snapshot(archive, manifest, self.cloud, probe=counting_probe)["ok"])
        self.assertEqual(len(probes), 2)

    def test_rejection_reason_leads_with_the_engine_error(self) -> None:
        archive, _, manifest = self._build()
        calls: List[int] = []

        def broken_graph_probe(_index_dir: Path, names: Sequence[str]) -> Optional[Dict[str, Any]]:
            calls.append(1)
            if len(calls) == 1:
                return healthy_probe(_index_dir, names)
            failure = "IO exception: Failed to load library:\n   /somewhere/else/libjson.lbug_extension"
            return {"datasets": {n: 0 for n in names}, "graph_nodes": None, "errors": {n: failure for n in names}}

        result = cs.apply_snapshot(archive, manifest, self.cloud, probe=broken_graph_probe)
        self.assertFalse(result["ok"])
        # The ops alert shows only the first 160 characters, so the cause has to sit in them.
        self.assertIn("first error: IO exception: Failed to load library: /somewhere", result["reason"][:160])
        self.assertEqual((self.cloud / "data" / "storage" / "a.txt").read_text(encoding="utf-8"), "old")

    def test_a_second_push_never_starts_while_one_is_still_sending(self) -> None:
        import fcntl

        key_file = self.tmp / "snapshot.key"
        key_file.write_bytes(KEY)
        os.chmod(key_file, 0o600)
        state_file = self.tmp / "runtime" / "push_state.json"
        work_dir = self.tmp / "work"
        args = cs.build_parser().parse_args([
            "push", "--index-dir", str(self.mac), "--key-file", str(key_file), "--work-dir", str(work_dir),
            "--state-file", str(state_file), "--no-send", "--force",
        ])
        real_sync_running = cs.sync_running
        cs.sync_running = lambda: False
        try:
            # A slow send from the previous slot still holds the lock: this run must not touch
            # the work folder, where that send's archive lives.
            work_dir.mkdir()
            (work_dir / "cognee-snapshot-20261222T051700Z.tar.gz").write_bytes(b"still being sent")
            state_file.parent.mkdir(parents=True)
            with open(state_file.with_suffix(".lock"), "w") as held:
                fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.assertEqual(cs.push(args), 0)
                self.assertEqual([p.name for p in work_dir.iterdir()], ["cognee-snapshot-20261222T051700Z.tar.gz"])
            # Lock released: the next run cleans up and builds as usual.
            self.assertEqual(cs.push(args), 0)
        finally:
            cs.sync_running = real_sync_running
        built = sorted(p.name for p in work_dir.iterdir())
        self.assertEqual(len(built), 2, built)
        self.assertNotIn("cognee-snapshot-20261222T051700Z.tar.gz", built)

    def test_migrator_rewrites_the_home_prefix_in_the_cognee_env_file(self) -> None:
        from mcp_sidecar_migrator import patch_cognee_directory

        cognee_dir = self.tmp / "cognee-memory"
        cognee_dir.mkdir()
        mac_home, linux_home = "/Users/example", "/home/agy"
        (cognee_dir / ".env").write_text(
            f'SYSTEM_ROOT_DIRECTORY="{mac_home}/.gemini/antigravity/scratch/cognee-memory/data/system"\n'
            f'DATA_ROOT_DIRECTORY="{mac_home}/.gemini/antigravity/scratch/cognee-memory/data/storage"\n'
            'EMBEDDING_PROVIDER="fastembed"\n',
            encoding="utf-8",
        )
        os.chmod(cognee_dir / ".env", 0o600)
        self.assertEqual(patch_cognee_directory(cognee_dir, mac_home=mac_home, linux_home=linux_home), [".env"])
        text = (cognee_dir / ".env").read_text(encoding="utf-8")
        self.assertNotIn(mac_home, text)
        self.assertIn(f'SYSTEM_ROOT_DIRECTORY="{linux_home}/.gemini/antigravity/scratch/cognee-memory/data/system"', text)
        self.assertIn('EMBEDDING_PROVIDER="fastembed"', text)
        self.assertEqual((cognee_dir / ".env").stat().st_mode & 0o777, 0o600)
        # Second run is a no-op.
        self.assertEqual(patch_cognee_directory(cognee_dir, mac_home=mac_home, linux_home=linux_home), [])


if __name__ == "__main__":
    unittest.main()
