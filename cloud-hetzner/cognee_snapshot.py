#!/usr/bin/env python3
"""One-way nightly replica of the Cognee memory index: Mac -> cloud node.

The Mac owns the index because only the Mac has the full source material. The cloud
node never builds the index itself. It receives signed snapshots over Taildrop, swaps
them in, checks that recall still answers, and rolls back when it does not.

Subcommands:
  init-key             create the shared signing key file if it is missing (never printed)
  push                 (Mac) clone the index, pack it, sign a manifest, send both files
  receive              (cloud, root) drain the Taildrop inbox, verify, hand over to `apply`
  apply                (cloud, index owner) unpack, swap, probe recall, roll back on failure
  install-launchagent  (Mac) copy this file to a stable path and schedule the push

Taildrop needs no interactive approval, unlike Tailscale SSH in check mode, so the push
works unattended. Any device on the tailnet can drop files though, so the cloud node
only applies a snapshot whose manifest carries a valid HMAC from the shared key.

Standard library only. Runs on the macOS system Python (3.9) and on Ubuntu (3.12).
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import hmac
import json
import logging
import mmap
import os
import plistlib
import pwd
import re
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import time
import urllib.request
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple
from urllib.parse import quote

FORMAT_VERSION = 1
KIND = "cognee-index-snapshot"
SNAPSHOT_PREFIX = "cognee-snapshot-"
ARCHIVE_SUFFIX = ".tar.gz"
MANIFEST_SUFFIX = ".manifest.json"
SNAPSHOT_ID_RE = re.compile(r"^\d{8}T\d{6}Z$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

TOP_LEVEL_DIRS = ("data", "prepared_docs")
DATABASES_REL = Path("data") / "system" / "databases"
# Raw download caches and runtime locks are Mac-local state, not part of the index.
SKIP_DIR_NAMES = frozenset({"gdrive_raw_cache", "pipeline_run_locks", "__pycache__"})
# Cognee's query cache changes on every read. Shipping it would defeat the
# "nothing changed, skip the upload" check and it is rebuilt on demand anyway.
VOLATILE_FILE_PREFIXES = ("cache.db",)
# The graph engine (Ladybug) keeps its write-ahead journal next to the graph file.
GRAPH_JOURNAL_SUFFIX = ".wal"
# Cognee loads the engine's JSON extension by absolute path and the engine logs that statement in
# the journal, so a journal can only be replayed on the host that wrote it.
GRAPH_EXTENSION_PATH_RE = re.compile(rb"/[^\x00-\x1f\x7f]{1,1024}?\.lbug_extension")

MAX_MANIFEST_BYTES = 64 * 1024
MAX_ARCHIVE_MEMBERS = 500_000
MAX_UNPACKED_BYTES = 40 * 1024 ** 3
ORPHAN_MAX_AGE_SEC = 2 * 24 * 3600
MIN_FREE_BYTES = 2 * 1024 ** 3

STALE_AFTER_HOURS = 72.0
RETIRED_CLOUD_SYNC_UNITS = ("cognee-nightly-sync.timer", "cognee-nightly-sync.service")
# Same loopback alert endpoint the Restic backup uses. Alerts go to the Lifelog app.
LIFELOG_NOTIFY_URL = os.environ.get("LIFELOG_NOTIFY_URL", "http://127.0.0.1:17420/api/v1/notify")
# The daemon answers 401 without its bearer token, even on loopback.
LIFELOG_TOKEN_FILE = os.environ.get("LIFELOG_AUTH_TOKEN_PATH", "/var/lib/antigravity-cloud/lifelog/auth_token.txt")

DEFAULT_TARGET = "agy-cloud"
DEFAULT_ROOT_STATE_DIR = Path("/var/lib/agy-cognee-snapshots")
LAUNCHAGENT_LABEL = "com.solotounicorn.cognee-cloud-snapshot"
MAC_TAILSCALE_CLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

log = logging.getLogger("cognee_snapshot")


class SnapshotError(Exception):
    """A snapshot could not be built, verified or applied."""


# --------------------------------------------------------------------------- paths


def default_index_dir() -> Path:
    env = os.environ.get("COGNEE_MEMORY_DIR")
    if env:
        return Path(env).expanduser()
    return Path.home() / ".gemini" / "antigravity" / "scratch" / "cognee-memory"


def default_key_file() -> Path:
    env = os.environ.get("COGNEE_SNAPSHOT_KEY_FILE")
    if env:
        return Path(env).expanduser()
    if os.geteuid() == 0:
        return Path("/etc/antigravity-cloud/cognee_snapshot.key")
    return Path.home() / ".config" / "antigravity-cloud" / "cognee_snapshot.key"


def default_runtime_dir() -> Path:
    return Path.home() / ".local" / "share" / "antigravity-cloud"


def default_work_dir() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Caches" / "antigravity-cloud" / "cognee-snapshot"
    return Path.home() / ".cache" / "antigravity-cloud" / "cognee-snapshot"


def archive_name(snapshot_id: str) -> str:
    return f"{SNAPSHOT_PREFIX}{snapshot_id}{ARCHIVE_SUFFIX}"


def manifest_name(snapshot_id: str) -> str:
    return f"{SNAPSHOT_PREFIX}{snapshot_id}{MANIFEST_SUFFIX}"


def new_snapshot_id(now: Optional[dt.datetime] = None) -> str:
    now = now or dt.datetime.now(dt.timezone.utc)
    return now.astimezone(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


# --------------------------------------------------------------------------- small helpers


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_json(path: Path) -> Dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def write_json_atomic(path: Path, payload: Dict[str, Any], mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, path)


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def find_tailscale() -> str:
    candidates: List[str] = []
    if os.environ.get("TAILSCALE_BIN"):
        candidates.append(os.environ["TAILSCALE_BIN"])
    if sys.platform == "darwin":
        # The app bundle CLI talks to the running GUI client. Shell wrappers on PATH may not.
        candidates.append(MAC_TAILSCALE_CLI)
    found = shutil.which("tailscale")
    if found:
        candidates.append(found)
    for candidate in candidates:
        if os.access(candidate, os.X_OK):
            return candidate
    raise SnapshotError("tailscale CLI not found")


def tailscale_env() -> Dict[str, str]:
    """Environment for every tailscale call.

    Started without a terminal (launchd), the macOS app binary assumes it should open its
    window: it prints "The Tailscale GUI failed to start", sends nothing and exits 0.
    TAILSCALE_BE_CLI forces command-line mode. Harmless on Linux.
    """
    env = dict(os.environ)
    env["TAILSCALE_BE_CLI"] = "1"
    return env


def assert_taildrop_target(target: str, tailscale_bin: str, run: Callable[..., Any] = subprocess.run) -> None:
    """Prove the CLI really is a CLI and that the target can take files right now."""
    res = run([tailscale_bin, "file", "cp", "--targets"], capture_output=True, text=True, timeout=60, env=tailscale_env())
    for line in (res.stdout or "").splitlines():
        parts = line.split()
        if len(parts) >= 2 and target in parts[:2]:
            if "offline" in " ".join(parts[2:]):
                raise SnapshotError(f"{target} is offline")
            return
    raise SnapshotError(f"{target} is not a Taildrop target: {(res.stdout or res.stderr or '').strip()[:200]}")


# --------------------------------------------------------------------------- signing


def init_key(path: Path) -> bool:
    """Create the shared key if missing. Returns True when a new key was written."""
    if path.exists():
        return False
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as fh:
        fh.write(secrets.token_hex(32) + "\n")
    return True


def load_key(path: Path) -> bytes:
    try:
        st = path.stat()
    except OSError as exc:
        raise SnapshotError(f"signing key file is missing: {path}") from exc
    if st.st_mode & 0o077:
        raise SnapshotError(f"signing key file {path} must not be accessible by group or others")
    key = path.read_text(encoding="ascii").strip()
    if len(key) < 32:
        raise SnapshotError("signing key is too short")
    return key.encode("ascii")


def _canonical_manifest(manifest: Dict[str, Any]) -> bytes:
    body = {k: v for k, v in manifest.items() if k != "signature"}
    return json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def sign_manifest(manifest: Dict[str, Any], key: bytes) -> str:
    return hmac.new(key, _canonical_manifest(manifest), hashlib.sha256).hexdigest()


def verify_manifest(manifest: Dict[str, Any], key: bytes) -> None:
    """Raise SnapshotError unless the manifest is authentic and well formed."""
    signature = manifest.get("signature")
    if not isinstance(signature, str) or not hmac.compare_digest(signature, sign_manifest(manifest, key)):
        raise SnapshotError("manifest signature does not match")
    if manifest.get("format") != FORMAT_VERSION or manifest.get("kind") != KIND:
        raise SnapshotError("unsupported manifest format")
    snapshot_id = manifest.get("snapshot_id")
    if not isinstance(snapshot_id, str) or not SNAPSHOT_ID_RE.match(snapshot_id):
        raise SnapshotError("manifest has no valid snapshot id")
    if manifest.get("archive") != archive_name(snapshot_id):
        raise SnapshotError("manifest names an unexpected archive")
    if not isinstance(manifest.get("archive_bytes"), int) or manifest["archive_bytes"] <= 0:
        raise SnapshotError("manifest has no archive size")
    if not isinstance(manifest.get("archive_sha256"), str) or not SHA256_RE.match(manifest["archive_sha256"]):
        raise SnapshotError("manifest has no archive checksum")


# --------------------------------------------------------------------------- building (Mac)


def _is_volatile(name: str) -> bool:
    return name.startswith(VOLATILE_FILE_PREFIXES)


def db_fingerprint(index_dir: Path) -> Dict[str, List[int]]:
    """Size and mtime of every durable database file. Changes whenever the index changes."""
    root = index_dir / DATABASES_REL
    out: Dict[str, List[int]] = {}
    if not root.is_dir():
        return out
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            if _is_volatile(name):
                continue
            full = Path(dirpath) / name
            try:
                st = full.lstat()
            except OSError:
                continue
            out[full.relative_to(index_dir).as_posix()] = [st.st_size, st.st_mtime_ns]
    return out


def fingerprint_digest(fingerprint: Dict[str, List[int]]) -> str:
    return hashlib.sha256(json.dumps(fingerprint, sort_keys=True).encode("ascii", "replace")).hexdigest()


def _clone_tree(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == "darwin":
        # APFS clones are instant and copy-on-write: each file is captured at one moment.
        res = subprocess.run(["/bin/cp", "-c", "-R", str(src), str(dst)], capture_output=True, text=True)
        if res.returncode == 0:
            return
        shutil.rmtree(dst, ignore_errors=True)
    shutil.copytree(src, dst, symlinks=True)


def stage_index(
    index_dir: Path,
    stage_dir: Path,
    attempts: int = 5,
    pause_sec: float = 20.0,
    sleep: Callable[[float], None] = time.sleep,
) -> None:
    """Copy the index into stage_dir, retrying until no database file changed meanwhile."""
    if not (index_dir / DATABASES_REL).is_dir():
        raise SnapshotError(f"no Cognee databases under {index_dir}")
    for attempt in range(1, attempts + 1):
        shutil.rmtree(stage_dir, ignore_errors=True)
        before = db_fingerprint(index_dir)
        try:
            for top in TOP_LEVEL_DIRS:
                if (index_dir / top).is_dir():
                    _clone_tree(index_dir / top, stage_dir / top)
        except (OSError, shutil.Error) as exc:
            log.warning("copy attempt %d failed (%s), index is probably being written", attempt, exc)
        else:
            if db_fingerprint(index_dir) == before:
                return
            log.warning("index changed during copy attempt %d", attempt)
        if attempt < attempts:
            sleep(pause_sec)
    shutil.rmtree(stage_dir, ignore_errors=True)
    raise SnapshotError("index kept changing while it was being copied")


def _is_sqlite(path: Path) -> bool:
    try:
        with open(path, "rb") as fh:
            return fh.read(16) == b"SQLite format 3\x00"
    except OSError:
        return False


def backup_sqlite_files(index_dir: Path, stage_dir: Path) -> List[str]:
    """Replace staged SQLite files with a transactionally consistent online backup."""
    done: List[str] = []
    staged_root = stage_dir / DATABASES_REL
    for staged in sorted(staged_root.glob("*")):
        if not staged.is_file() or staged.is_symlink() or _is_volatile(staged.name):
            continue
        if staged.name.endswith(("-wal", "-shm")) or not _is_sqlite(staged):
            continue
        live = index_dir / DATABASES_REL / staged.name
        tmp = staged.with_name(staged.name + ".backup")
        try:
            src = sqlite3.connect(f"file:{quote(str(live))}?mode=ro", uri=True, timeout=30)
            dst = sqlite3.connect(str(tmp))
            with contextlib.closing(src), contextlib.closing(dst):
                src.backup(dst)
            os.replace(tmp, staged)
            for suffix in ("-wal", "-shm"):
                staged.with_name(staged.name + suffix).unlink(missing_ok=True)
            done.append(staged.name)
        except sqlite3.Error as exc:
            tmp.unlink(missing_ok=True)
            # A read-only open of an idle WAL database fails when no `-shm` file exists. With no
            # `-wal` either, everything is checkpointed and the plain copy is already complete.
            level = logging.WARNING if live.with_name(live.name + "-wal").exists() else logging.DEBUG
            log.log(level, "online backup of %s failed (%s), keeping the plain copy", staged.name, exc)
    return done


CHECKPOINT_SNIPPET = r'''
import sys

try:
    import ladybug as engine
except ImportError:
    import kuzu as engine

db = engine.Database(sys.argv[1])
conn = engine.Connection(db)
conn.execute("CHECKPOINT;")
conn.close()
db.close()
print("CHECKPOINT_OK")
'''


def graph_runtime_env(index_dir: Path, platform: str = sys.platform) -> Dict[str, str]:
    """Environment in which the index's own interpreter can load the graph engine."""
    env = dict(os.environ)
    if platform == "darwin":
        # The engine links OpenSSL 3 by its Homebrew path. The Mac memory scripts point the loader
        # at the copy bundled inside the virtualenv instead, and so does this.
        site_libs = (index_dir / ".venv" / "lib").glob("python*/site-packages/*/.dylibs/libssl.3.dylib")
        bundled = sorted({str(lib.parent) for lib in site_libs})
        if bundled:
            previous = env.get("DYLD_FALLBACK_LIBRARY_PATH", "")
            env["DYLD_FALLBACK_LIBRARY_PATH"] = os.pathsep.join(bundled + ([previous] if previous else []))
    return env


def _graph_journals(root: Path) -> List[Path]:
    """Non-empty graph journals under root that sit next to their graph file."""
    found: List[Path] = []
    databases = root / DATABASES_REL
    if not databases.is_dir():
        return found
    for journal in sorted(databases.rglob("*" + GRAPH_JOURNAL_SUFFIX)):
        graph = journal.with_name(journal.name[: -len(GRAPH_JOURNAL_SUFFIX)])
        if journal.is_symlink() or not journal.is_file() or graph.is_symlink() or not graph.is_file():
            continue
        found.append(journal)
    return found


def fold_graph_journals(
    index_dir: Path,
    stage_dir: Path,
    timeout_sec: int = 1800,
    run: Callable[..., Any] = subprocess.run,
) -> List[str]:
    """Checkpoint every staged graph that still has a journal, so the snapshot opens on any host.

    Any Cognee process that opens the graph leaves a journal holding `LOAD EXTENSION '<path into
    this machine's virtualenv>'`. Replayed elsewhere that path points nowhere and the whole graph
    fails to open. A checkpoint of the staged copy replays the journal here, where the path is
    valid, and leaves one self-contained graph file. The live index is never opened.
    """
    folded: List[str] = []
    for journal in _graph_journals(stage_dir):
        graph = journal.with_name(journal.name[: -len(GRAPH_JOURNAL_SUFFIX)])
        if journal.stat().st_size == 0:
            journal.unlink()
            continue
        python = index_dir / ".venv" / "bin" / "python"
        if not python.exists():
            raise SnapshotError(f"{journal.name} needs a checkpoint, but there is no virtualenv at {python}")
        try:
            res = run(
                [str(python), "-I", "-c", CHECKPOINT_SNIPPET, str(graph)],
                capture_output=True, text=True, timeout=timeout_sec,
                env=graph_runtime_env(index_dir), cwd=str(stage_dir),
            )
        except subprocess.TimeoutExpired as exc:
            raise SnapshotError(f"checkpoint of {graph.name} timed out") from exc
        if res.returncode != 0 or "CHECKPOINT_OK" not in (res.stdout or ""):
            detail = " ".join((res.stderr or res.stdout or "").split())[-300:]
            raise SnapshotError(f"checkpoint of {graph.name} failed: {detail}")
        if journal.exists():
            if journal.stat().st_size > 0:
                raise SnapshotError(f"{journal.name} still holds records after the checkpoint")
            journal.unlink()
        folded.append(graph.name)
    return folded


def foreign_journal_problem(root: Path) -> Optional[str]:
    """Why a graph journal under root cannot be replayed on this host, or None when all can."""
    for journal in _graph_journals(root):
        if journal.stat().st_size == 0:
            continue
        try:
            with open(journal, "rb") as fh, contextlib.closing(mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)) as view:
                paths = sorted({os.fsdecode(match.group(0)) for match in GRAPH_EXTENSION_PATH_RE.finditer(view)})
        except (OSError, ValueError):
            continue
        for path in paths:
            if not os.path.exists(path):
                tail = "/".join(PurePosixPath(path).parts[-2:])
                return (
                    f"graph journal {journal.name} loads an extension that does not exist on this host "
                    f"(.../{tail}), the sender has to checkpoint the graph before packing"
                )
    return None


def read_dataset_counts(index_root: Path, immutable: bool = False) -> Dict[str, Optional[int]]:
    """Dataset name -> number of ingested documents, read straight from Cognee's SQLite."""
    db = index_root / DATABASES_REL / "cognee_db"
    if not db.is_file():
        return {}
    uri = f"file:{quote(str(db))}?mode=ro" + ("&immutable=1" if immutable else "")
    try:
        con = sqlite3.connect(uri, uri=True, timeout=30)
    except sqlite3.Error:
        return {}
    with contextlib.closing(con):
        try:
            rows = con.execute(
                "SELECT ds.name, COUNT(d.id) FROM datasets ds "
                "LEFT JOIN data d ON d.dataset_id = ds.id GROUP BY ds.name"
            ).fetchall()
            return {str(name): int(count) for name, count in rows}
        except sqlite3.Error:
            pass
        try:
            return {str(row[0]): None for row in con.execute("SELECT name FROM datasets")}
        except sqlite3.Error:
            return {}


def pack_stage(stage_dir: Path, archive_path: Path) -> Tuple[int, int]:
    """Write stage_dir into a gzip tar of plain files. Returns (file count, unpacked bytes)."""
    file_count = 0
    total_bytes = 0
    with tarfile.open(archive_path, "w:gz", compresslevel=1) as tar:
        for top in TOP_LEVEL_DIRS:
            root = stage_dir / top
            if not root.is_dir():
                continue
            for dirpath, dirnames, filenames in os.walk(root):
                dirnames[:] = sorted(
                    d for d in dirnames
                    if d not in SKIP_DIR_NAMES and not os.path.islink(os.path.join(dirpath, d))
                )
                for name in sorted(filenames):
                    full = Path(dirpath) / name
                    if full.is_symlink() or not full.is_file() or _is_volatile(name):
                        continue
                    info = tar.gettarinfo(str(full), arcname=full.relative_to(stage_dir).as_posix())
                    info.uid = info.gid = 0
                    info.uname = info.gname = ""
                    info.mode = 0o644
                    with open(full, "rb") as fh:
                        tar.addfile(info, fh)
                    file_count += 1
                    total_bytes += info.size
    return file_count, total_bytes


def build_snapshot(
    index_dir: Path,
    out_dir: Path,
    key: bytes,
    now: Optional[dt.datetime] = None,
    sleep: Callable[[float], None] = time.sleep,
    run: Callable[..., Any] = subprocess.run,
) -> Tuple[Path, Path, Dict[str, Any]]:
    """Stage, pack and sign one snapshot. Returns (archive path, manifest path, manifest)."""
    snapshot_id = new_snapshot_id(now)
    out_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    stage_dir = out_dir / f"stage-{snapshot_id}"
    archive_path = out_dir / archive_name(snapshot_id)
    manifest_path = out_dir / manifest_name(snapshot_id)
    try:
        stage_index(index_dir, stage_dir, sleep=sleep)
        backup_sqlite_files(index_dir, stage_dir)
        folded = fold_graph_journals(index_dir, stage_dir, run=run)
        if folded:
            log.info("folded the journal into %s before packing", ", ".join(folded))
        datasets = read_dataset_counts(stage_dir, immutable=True)
        file_count, unpacked_bytes = pack_stage(stage_dir, archive_path)
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)
    if file_count == 0:
        archive_path.unlink(missing_ok=True)
        raise SnapshotError("the index has no files to ship")
    manifest: Dict[str, Any] = {
        "format": FORMAT_VERSION,
        "kind": KIND,
        "snapshot_id": snapshot_id,
        "created_at": utc_now_iso(),
        "archive": archive_path.name,
        "archive_bytes": archive_path.stat().st_size,
        "archive_sha256": sha256_file(archive_path),
        "file_count": file_count,
        "unpacked_bytes": unpacked_bytes,
        "datasets": datasets,
    }
    manifest["signature"] = sign_manifest(manifest, key)
    write_json_atomic(manifest_path, manifest)
    return archive_path, manifest_path, manifest


def send_files(
    files: Sequence[Path],
    target: str,
    tailscale_bin: str,
    attempts: int = 3,
    timeout_sec: int = 3 * 3600,
    pause_sec: float = 60.0,
    run: Callable[..., Any] = subprocess.run,
    sleep: Callable[[float], None] = time.sleep,
) -> None:
    cmd = [tailscale_bin, "file", "cp", "--update-interval=0"] + [str(f) for f in files] + [f"{target}:"]
    last = ""
    for attempt in range(1, attempts + 1):
        try:
            assert_taildrop_target(target, tailscale_bin, run=run)
            res = run(cmd, capture_output=True, text=True, timeout=timeout_sec, env=tailscale_env())
            # Exit code 0 alone proves nothing: the app binary also exits 0 in window mode.
            if res.returncode == 0 and "Tailscale GUI" not in (res.stdout or ""):
                return
            last = (res.stderr or res.stdout or "").strip()[-300:]
        except SnapshotError as exc:
            last = str(exc)
        except subprocess.TimeoutExpired:
            last = "timed out"
        log.warning("Taildrop attempt %d of %d failed: %s", attempt, attempts, last)
        if attempt < attempts:
            sleep(pause_sec)
    raise SnapshotError(f"could not send the snapshot to {target}: {last}")


def sync_running() -> bool:
    """True while the Mac's own index rebuild is in flight."""
    res = subprocess.run(["pgrep", "-f", "sync_all_memory.py"], capture_output=True)
    return res.returncode == 0


def push(args: argparse.Namespace) -> int:
    """Build and send one snapshot, unless an earlier push is still at it."""
    lock_path = Path(args.state_file).expanduser().with_suffix(".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with open(lock_path, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            # On a slow link one send can outlast the gap between two slots, and a second push
            # would wipe the archive that is still going out from the shared work folder.
            log.info("an earlier push is still running, leaving it alone")
            return 0
        return _push(args)


def _push(args: argparse.Namespace) -> int:
    index_dir = Path(args.index_dir).expanduser().resolve()
    work_dir = Path(args.work_dir).expanduser()
    state_file = Path(args.state_file).expanduser()
    key = load_key(Path(args.key_file).expanduser())

    if args.start_delay_sec > 0:
        time.sleep(args.start_delay_sec)
    waited = 0
    while sync_running():
        if waited >= args.wait_for_sync_min * 60:
            raise SnapshotError("the index rebuild is still running, try again later")
        time.sleep(60)
        waited += 60

    state = read_json(state_file)
    digest = fingerprint_digest(db_fingerprint(index_dir))
    if not args.force:
        if state.get("fingerprint") == digest:
            log.info("index unchanged since snapshot %s, nothing to send", state.get("snapshot_id"))
            return 0
        age = time.time() - float(state.get("pushed_at_epoch") or 0)
        if age < args.min_interval_hours * 3600:
            log.info("last snapshot went out %.1f h ago, waiting for the next slot", age / 3600)
            return 0

    work_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    for stale in work_dir.iterdir():
        # Leftovers of an interrupted run would otherwise pile up at about 0.5 GB each.
        if stale.is_dir():
            shutil.rmtree(stale, ignore_errors=True)
        else:
            stale.unlink(missing_ok=True)
    if shutil.disk_usage(work_dir).free < MIN_FREE_BYTES:
        raise SnapshotError("less than 2 GB free for building the snapshot")

    started = time.time()
    archive_path, manifest_path, manifest = build_snapshot(index_dir, work_dir, key)
    built = time.time()
    log.info(
        "built %s: %d files, %.0f MB packed from %.0f MB in %.0f s",
        manifest["snapshot_id"], manifest["file_count"], manifest["archive_bytes"] / 1e6,
        manifest["unpacked_bytes"] / 1e6, built - started,
    )
    try:
        if args.no_send:
            log.info("--no-send given, snapshot left in %s", work_dir)
            return 0
        # Archive first: the manifest is the "complete" marker the receiver waits for.
        send_files([archive_path, manifest_path], args.target, find_tailscale())
    finally:
        if not args.no_send:
            archive_path.unlink(missing_ok=True)
            manifest_path.unlink(missing_ok=True)
    write_json_atomic(state_file, {
        "snapshot_id": manifest["snapshot_id"],
        "fingerprint": digest,
        "pushed_at": utc_now_iso(),
        "pushed_at_epoch": int(time.time()),
        "archive_bytes": manifest["archive_bytes"],
        "target": args.target,
    })
    log.info("sent %s to %s in %.0f s", manifest["snapshot_id"], args.target, time.time() - built)
    return 0


# --------------------------------------------------------------------------- applying (cloud, index owner)

PROBE_SNIPPET = r'''
import asyncio, json, os, sys
from pathlib import Path

base = Path(sys.argv[1])
names = json.loads(sys.argv[2])
os.chdir(base)
os.environ.setdefault("TELEMETRY_DISABLED", "true")
hub = Path(os.environ.get("HF_HOME", str(Path.home() / ".cache" / "huggingface"))) / "hub"
if (hub / "models--sentence-transformers--paraphrase-multilingual-MiniLM-L12-v2").exists():
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
from dotenv import load_dotenv
load_dotenv(base / ".env", override=True)
import cognee
from cognee.api.v1.search import SearchType


async def main():
    out = {"datasets": {}, "graph_nodes": None, "errors": {}}
    for name in names:
        try:
            res = await cognee.search(
                query_type=SearchType.CHUNKS,
                query_text=name.replace("_", " "),
                datasets=[name],
                top_k=3,
            )
            out["datasets"][name] = len(res or [])
        except Exception as exc:
            out["datasets"][name] = 0
            out["errors"][name] = str(exc)[:200]
    try:
        from cognee.infrastructure.databases.graph import get_graph_engine
        engine = await get_graph_engine()
        rows = await engine.query("MATCH (n) RETURN count(n)")
        out["graph_nodes"] = int(rows[0][0]) if rows else 0
    except Exception as exc:
        out["errors"]["__graph__"] = str(exc)[:200]
    print("PROBE_RESULT " + json.dumps(out))


asyncio.run(main())
'''


def run_probe(index_dir: Path, names: Sequence[str], timeout_sec: int = 900) -> Optional[Dict[str, Any]]:
    """Ask the live index one recall question per dataset and count the graph nodes."""
    python = index_dir / ".venv" / "bin" / "python"
    if not python.exists():
        raise SnapshotError(f"no virtualenv at {python}, cannot verify recall")
    try:
        res = subprocess.run(
            [str(python), "-c", PROBE_SNIPPET, str(index_dir), json.dumps(list(names))],
            cwd=str(index_dir), capture_output=True, text=True, timeout=timeout_sec,
        )
    except subprocess.TimeoutExpired:
        return None
    for line in reversed(res.stdout.splitlines()):
        if line.startswith("PROBE_RESULT "):
            try:
                parsed = json.loads(line[len("PROBE_RESULT "):])
            except ValueError:
                return None
            return parsed if isinstance(parsed, dict) else None
    log.warning("recall probe printed no result: %s", (res.stderr or "").strip()[-300:])
    return None


def compare_probes(
    before: Optional[Dict[str, Any]],
    after: Optional[Dict[str, Any]],
    expected: Dict[str, Optional[int]],
) -> List[str]:
    """Problems that make the new index worse than the one it replaced."""
    if after is None:
        return ["recall probe produced no result on the new index"]
    problems: List[str] = []
    hits_after = after.get("datasets") or {}
    if not any(int(v or 0) > 0 for v in hits_after.values()):
        problems.append("no dataset returned a recall hit")
    if before:
        for name, hits in sorted((before.get("datasets") or {}).items()):
            still_expected = name in expected and expected[name] != 0
            if int(hits or 0) > 0 and int(hits_after.get(name) or 0) == 0 and still_expected:
                problems.append(f"dataset {name} answered before and is silent now")
        if int(before.get("graph_nodes") or 0) > 0 and int(after.get("graph_nodes") or 0) == 0:
            problems.append("graph database is empty or cannot be opened")
    return problems


def extract_archive(archive: Path, dest: Path) -> Tuple[int, int]:
    """Unpack a snapshot into dest, refusing anything but plain files under the known folders."""
    file_count = 0
    total_bytes = 0
    members = 0
    use_filter = hasattr(tarfile, "data_filter")
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            members += 1
            name = member.name
            parts = PurePosixPath(name).parts
            if (
                not name or name.startswith("/") or "\\" in name or "\x00" in name
                or not parts or parts[0] not in TOP_LEVEL_DIRS or ".." in parts
            ):
                raise SnapshotError(f"unsafe path in archive: {name!r}")
            if not (member.isreg() or member.isdir()):
                raise SnapshotError(f"archive entry is not a plain file: {name!r}")
            total_bytes += member.size
            if members > MAX_ARCHIVE_MEMBERS or total_bytes > MAX_UNPACKED_BYTES:
                raise SnapshotError("archive is larger than any real index")
            member.mode = 0o755 if member.isdir() else 0o644
            if use_filter:
                tar.extract(member, path=str(dest), set_attrs=False, filter="data")
            else:
                tar.extract(member, path=str(dest), set_attrs=False)
            if member.isreg():
                file_count += 1
    return file_count, total_bytes


def _swap_in(index_dir: Path, staging: Path, snapshot_id: str, swapped: List[Tuple[str, Optional[Path]]]) -> None:
    for top in TOP_LEVEL_DIRS:
        new = staging / top
        if not new.is_dir():
            continue
        live = index_dir / top
        prev = index_dir / f"{top}.prev-{snapshot_id}"
        if prev.exists():
            shutil.rmtree(prev)
        had_live = live.exists()
        if had_live:
            os.rename(live, prev)
        swapped.append((top, prev if had_live else None))
        os.rename(new, live)


def _roll_back(index_dir: Path, swapped: List[Tuple[str, Optional[Path]]], snapshot_id: str) -> None:
    for top, prev in reversed(swapped):
        live = index_dir / top
        rejected = index_dir / f"{top}.rejected-{snapshot_id}"
        if live.exists():
            os.rename(live, rejected)
        if prev is not None and prev.exists():
            os.rename(prev, live)
        shutil.rmtree(rejected, ignore_errors=True)


def _drop_old_generations(index_dir: Path, keep_id: str) -> None:
    for top in TOP_LEVEL_DIRS:
        for old in index_dir.glob(f"{top}.prev-*"):
            if old.name != f"{top}.prev-{keep_id}":
                shutil.rmtree(old, ignore_errors=True)
        for old in index_dir.glob(f"{top}.rejected-*"):
            shutil.rmtree(old, ignore_errors=True)
    for old in index_dir.glob(".snapshot-incoming-*"):
        shutil.rmtree(old, ignore_errors=True)


ProbeFn = Callable[[Path, Sequence[str]], Optional[Dict[str, Any]]]


def apply_snapshot(
    archive: Path,
    manifest: Dict[str, Any],
    index_dir: Path,
    probe: Optional[ProbeFn] = run_probe,
) -> Dict[str, Any]:
    """Swap a verified snapshot into index_dir. The previous index is kept as one rollback copy."""
    snapshot_id = str(manifest["snapshot_id"])
    if not SNAPSHOT_ID_RE.match(snapshot_id):
        raise SnapshotError("manifest has no valid snapshot id")
    if not index_dir.is_dir():
        raise SnapshotError(f"index directory is missing: {index_dir}")
    result: Dict[str, Any] = {"ok": False, "snapshot_id": snapshot_id, "applied_at": utc_now_iso()}
    staging = index_dir / f".snapshot-incoming-{snapshot_id}"
    swapped: List[Tuple[str, Optional[Path]]] = []
    with open(index_dir / ".snapshot-apply.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            raise SnapshotError("another snapshot is being applied") from exc
        try:
            shutil.rmtree(staging, ignore_errors=True)
            staging.mkdir(mode=0o700)
            file_count, unpacked = extract_archive(archive, staging)
            if isinstance(manifest.get("file_count"), int) and manifest["file_count"] != file_count:
                raise SnapshotError("archive holds a different number of files than the manifest says")
            if not (staging / DATABASES_REL).is_dir():
                raise SnapshotError("archive has no databases folder")

            expected: Dict[str, Optional[int]] = dict(manifest.get("datasets") or {})
            staged = read_dataset_counts(staging, immutable=True)
            known = {k: v for k, v in expected.items() if v is not None}
            if known and staged and known != {k: staged.get(k) for k in known}:
                raise SnapshotError("dataset row counts differ from the manifest")
            if not expected:
                expected = staged
            names = sorted(expected)

            problem = foreign_journal_problem(staging)
            if problem:
                # Known to fail before anything is swapped, so the live index is never touched.
                result["reason"] = problem
                return result

            before = None
            if probe is not None and (index_dir / "data").is_dir():
                before = probe(index_dir, names)
            _swap_in(index_dir, staging, snapshot_id, swapped)
            if probe is not None:
                after = probe(index_dir, names)
                problems = compare_probes(before, after, expected)
                errors = (after or {}).get("errors") or {}
                result["probe"] = {
                    "datasets_with_hits": sum(1 for v in ((after or {}).get("datasets") or {}).values() if v),
                    "datasets_probed": len(names),
                    "graph_nodes": (after or {}).get("graph_nodes"),
                    "errors": sorted(errors.keys()),
                }
                if problems:
                    _roll_back(index_dir, swapped, snapshot_id)
                    swapped = []
                    # The engine's own message goes second: alerts only show the start of the reason.
                    sample = next((" ".join(str(errors[k]).split())[:200] for k in sorted(errors) if errors[k]), "")
                    if sample:
                        problems.insert(1, f"first error: {sample}")
                    result["reason"] = "; ".join(problems)
                    return result
            _drop_old_generations(index_dir, keep_id=snapshot_id)
            result.update({"ok": True, "file_count": file_count, "unpacked_bytes": unpacked})
            return result
        except BaseException:
            if swapped:
                _roll_back(index_dir, swapped, snapshot_id)
            raise
        finally:
            shutil.rmtree(staging, ignore_errors=True)


def cmd_apply(args: argparse.Namespace) -> int:
    index_dir = Path(args.index_dir)
    manifest = read_json(Path(args.manifest))
    if not manifest:
        raise SnapshotError("manifest is unreadable")
    try:
        result = apply_snapshot(Path(args.archive), manifest, index_dir, probe=None if args.skip_probe else run_probe)
    except SnapshotError as exc:
        result = {"ok": False, "snapshot_id": manifest.get("snapshot_id"), "reason": str(exc), "applied_at": utc_now_iso()}
    with contextlib.suppress(OSError):
        write_json_atomic(index_dir / "logs" / "snapshot_apply_status.json", result, mode=0o644)
    print("APPLY_RESULT " + json.dumps(result, sort_keys=True))
    return 0 if result.get("ok") else 2


# --------------------------------------------------------------------------- receiving (cloud, root)


def fetch_inbox(inbox: Path, tailscale_bin: str, timeout_sec: int = 1800, run: Callable[..., Any] = subprocess.run) -> None:
    res = run(
        [tailscale_bin, "file", "get", "--conflict=overwrite", str(inbox)],
        capture_output=True, text=True, timeout=timeout_sec, env=tailscale_env(),
    )
    if res.returncode != 0:
        raise SnapshotError(f"tailscale file get failed: {(res.stderr or res.stdout or '').strip()[-300:]}")


def apply_as_owner(owner: str, index_dir: Path, archive: Path, manifest_path: Path, skip_probe: bool = False) -> Dict[str, Any]:
    """Run `apply` as the unprivileged index owner. Root never unpacks or opens the index."""
    entry = pwd.getpwnam(owner)
    for path in (archive, manifest_path):
        os.chown(path, 0, entry.pw_gid)
        os.chmod(path, 0o640)
    cmd = [
        "runuser", "-u", owner, "--", sys.executable, "-I", str(Path(__file__).resolve()), "apply",
        "--archive", str(archive), "--manifest", str(manifest_path), "--index-dir", str(index_dir),
    ]
    if skip_probe:
        cmd.append("--skip-probe")
    env = {
        "HOME": entry.pw_dir, "USER": owner, "LOGNAME": owner, "LANG": "C.UTF-8",
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    }
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=3600, env=env, cwd="/")
    except subprocess.TimeoutExpired:
        return {"ok": False, "reason": "apply timed out"}
    for line in reversed(res.stdout.splitlines()):
        if line.startswith("APPLY_RESULT "):
            with contextlib.suppress(ValueError):
                parsed = json.loads(line[len("APPLY_RESULT "):])
                if isinstance(parsed, dict):
                    return parsed
    return {"ok": False, "reason": f"apply exited {res.returncode}: {(res.stderr or '').strip()[-300:]}"}


def _snapshot_id_of(path: Path, suffix: str) -> Optional[str]:
    name = path.name
    if not (name.startswith(SNAPSHOT_PREFIX) and name.endswith(suffix)):
        return None
    snapshot_id = name[len(SNAPSHOT_PREFIX):-len(suffix)]
    return snapshot_id if SNAPSHOT_ID_RE.match(snapshot_id) else None


def _age_sec(path: Path, now: float) -> float:
    try:
        return now - path.stat().st_mtime
    except OSError:
        return 0.0


def receive(
    inbox: Path,
    state_file: Path,
    key: bytes,
    apply_fn: Callable[[Path, Path, Dict[str, Any]], Dict[str, Any]],
    now: Optional[float] = None,
) -> Dict[str, Any]:
    """Verify what sits in the inbox and apply the newest authentic snapshot."""
    now = time.time() if now is None else now
    state = read_json(state_file)
    last_id = str(state.get("last_applied_id") or "")
    outcome: Dict[str, Any] = {"status": "idle", "rejected": []}

    manifests = sorted(
        (p for p in inbox.glob(f"{SNAPSHOT_PREFIX}*{MANIFEST_SUFFIX}") if p.is_file() and not p.is_symlink()),
        reverse=True,
    )
    for manifest_path in manifests:
        snapshot_id = _snapshot_id_of(manifest_path, MANIFEST_SUFFIX)
        archive = inbox / archive_name(snapshot_id) if snapshot_id else None
        try:
            if snapshot_id is None or archive is None:
                raise SnapshotError("unexpected manifest name")
            if manifest_path.stat().st_size > MAX_MANIFEST_BYTES:
                raise SnapshotError("manifest is too large")
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            if not isinstance(manifest, dict):
                raise SnapshotError("manifest is not an object")
            verify_manifest(manifest, key)
            if manifest["snapshot_id"] != snapshot_id:
                raise SnapshotError("manifest name and content disagree")
            if snapshot_id <= last_id:
                raise SnapshotError("snapshot is not newer than the applied one")
            if not archive.is_file() or archive.is_symlink():
                if _age_sec(manifest_path, now) > ORPHAN_MAX_AGE_SEC:
                    raise SnapshotError("archive never arrived")
                if outcome["status"] == "idle":
                    outcome.update({"status": "waiting", "snapshot_id": snapshot_id})
                continue
            if archive.stat().st_size != manifest["archive_bytes"] or sha256_file(archive) != manifest["archive_sha256"]:
                raise SnapshotError("archive does not match the signed checksum")
        except (SnapshotError, ValueError, OSError) as exc:
            log.error("rejected %s: %s", manifest_path.name, exc)
            outcome["rejected"].append({"file": manifest_path.name, "reason": str(exc)})
            manifest_path.unlink(missing_ok=True)
            if archive is not None:
                archive.unlink(missing_ok=True)
            continue

        result = apply_fn(archive, manifest_path, manifest)
        if result.get("ok"):
            state.update({
                "last_applied_id": snapshot_id,
                "last_applied_at": utc_now_iso(),
                "last_result": result,
            })
            write_json_atomic(state_file, state)
            outcome.update({"status": "applied", "snapshot_id": snapshot_id, "result": result})
            last_id = snapshot_id
            break
        log.error("snapshot %s was not applied: %s", snapshot_id, result.get("reason"))
        outcome["rejected"].append({"file": manifest_path.name, "reason": str(result.get("reason"))})
        state.update({"last_failed_id": snapshot_id, "last_failed_at": utc_now_iso(), "last_failure": result})
        write_json_atomic(state_file, state)
        manifest_path.unlink(missing_ok=True)
        archive.unlink(missing_ok=True)

    # Drop everything at or below the applied id, and archives whose manifest never came.
    for path in list(inbox.iterdir()):
        if path.is_symlink() or not path.is_file():
            continue
        snapshot_id = _snapshot_id_of(path, MANIFEST_SUFFIX) or _snapshot_id_of(path, ARCHIVE_SUFFIX)
        if snapshot_id is None:
            continue
        if (last_id and snapshot_id <= last_id) or _age_sec(path, now) > ORPHAN_MAX_AGE_SEC:
            path.unlink(missing_ok=True)
    if outcome["rejected"] and outcome["status"] != "applied":
        outcome["status"] = "rejected"
    return outcome


def notify_ops(title: str, body: str) -> bool:
    """Best-effort alert through the local Lifelog daemon. Never raises."""
    payload = json.dumps({"title": title, "body": body, "advisor_key": "ops", "severity": "warning"}).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    try:
        token = Path(LIFELOG_TOKEN_FILE).read_text(encoding="utf-8").strip()
    except OSError:
        token = ""
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(LIFELOG_NOTIFY_URL, data=payload, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=6):
            return True
    except Exception as exc:  # noqa: BLE001 - an alert must never break the receiver
        log.warning("could not deliver the alert: %s", exc)
        return False


def staleness_alert(state: Dict[str, Any], now: float, stale_after_hours: float) -> Optional[str]:
    """Text of a "replica is stale" alert, at most once a day, or None.

    This is the only place that notices a push job that died quietly on the Mac.
    """
    applied = state.get("last_applied_at")
    if not applied or stale_after_hours <= 0:
        return None
    try:
        applied_epoch = dt.datetime.strptime(str(applied), "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()
    except ValueError:
        return None
    age_hours = (now - applied_epoch) / 3600
    if age_hours < stale_after_hours:
        return None
    if now - float(state.get("last_stale_alert_epoch") or 0) < 24 * 3600:
        return None
    return (
        f"No new Cognee memory snapshot from the Mac for {age_hours / 24:.0f} days. "
        "Check the cognee-cloud-snapshot job on the Mac."
    )


def retire_cloud_side_sync(run: Callable[..., Any] = subprocess.run) -> bool:
    """Switch the old cloud-side rebuild off again if something brought it back.

    That job rebuilds the index from sources this node does not have, which prunes the replica.
    A deploy from a checkout that predates the snapshot design reinstalls and enables its timer.
    Returns True when the timer or a running rebuild had to be stopped.
    """
    if not shutil.which("systemctl"):
        return False
    timer, service = RETIRED_CLOUD_SYNC_UNITS
    try:
        states = {
            (unit, verb): (run(["systemctl", verb, unit], capture_output=True, text=True, timeout=20).stdout or "").strip()
            for unit, verb in ((timer, "is-enabled"), (timer, "is-active"), (service, "is-active"))
        }
        back = (
            states[(timer, "is-enabled")] in ("enabled", "enabled-runtime")
            or states[(timer, "is-active")] in ("active", "activating")
            or states[(service, "is-active")] in ("active", "activating")
        )
        if not back:
            return False
        run(["systemctl", "disable", "--now", timer], capture_output=True, text=True, timeout=60)
        run(["systemctl", "stop", service], capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as exc:
        log.warning("could not check the retired cloud-side sync: %s", exc)
        return False
    return True


def cmd_receive(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir)
    inbox = state_dir / "inbox"
    index_dir = Path(args.index_dir)
    owner_gid = pwd.getpwnam(args.owner).pw_gid
    inbox.mkdir(parents=True, exist_ok=True)
    # The index owner may read verified files here but never write: root trusts this folder.
    os.chown(state_dir, 0, owner_gid)
    os.chmod(state_dir, 0o750)
    os.chown(inbox, 0, owner_gid)
    os.chmod(inbox, 0o750)
    key = load_key(Path(args.key_file))
    if retire_cloud_side_sync():
        log.warning("the retired cloud-side Cognee sync was enabled again, switched it off")
        if not args.no_notify:
            notify_ops(
                "Old memory sync came back",
                "The cloud-side Cognee rebuild was enabled again, likely by a deploy from an older checkout. "
                "It was switched off so it cannot prune the memory replica.",
            )

    with open(state_dir / "receive.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            log.info("another receive run is active")
            return 0
        if not args.skip_fetch:
            fetch_inbox(inbox, find_tailscale())

        def apply_fn(archive: Path, manifest_path: Path, _manifest: Dict[str, Any]) -> Dict[str, Any]:
            return apply_as_owner(args.owner, index_dir, archive, manifest_path, skip_probe=args.skip_probe)

        outcome = receive(inbox, state_dir / "state.json", key, apply_fn)
    if outcome["status"] == "applied":
        result = outcome.get("result") or {}
        log.info(
            "applied %s: %s files, recall answered in %s of %s datasets",
            outcome["snapshot_id"], result.get("file_count"),
            (result.get("probe") or {}).get("datasets_with_hits"), (result.get("probe") or {}).get("datasets_probed"),
        )
    elif outcome["status"] == "waiting":
        log.info("snapshot %s is still arriving", outcome.get("snapshot_id"))
    if not args.no_notify:
        if outcome["rejected"]:
            reason = str(outcome["rejected"][0].get("reason"))[:160]
            notify_ops("Memory snapshot rejected", f"The cloud node refused a Cognee memory snapshot: {reason}")
        state_file = state_dir / "state.json"
        state = read_json(state_file)
        message = staleness_alert(state, time.time(), args.stale_after_hours)
        if message and notify_ops("Memory replica is stale", message):
            state["last_stale_alert_epoch"] = int(time.time())
            write_json_atomic(state_file, state)
    return 1 if outcome["rejected"] else 0


# --------------------------------------------------------------------------- LaunchAgent (Mac)


def install_launchagent(args: argparse.Namespace) -> int:
    if sys.platform != "darwin":
        raise SnapshotError("LaunchAgents exist on macOS only")
    key_file = Path(args.key_file).expanduser()
    if init_key(key_file):
        log.info("created a new signing key at %s, copy it to the cloud node once", key_file)
    runtime_dir = Path(args.runtime_dir).expanduser()
    runtime_dir.mkdir(parents=True, exist_ok=True)
    script = runtime_dir / "cognee_snapshot.py"
    source = Path(__file__).resolve()
    if source != script.resolve():
        # A stable copy outside any checkout: switching branches must not break the nightly job.
        shutil.copy2(source, script)
    os.chmod(script, 0o755)
    log_dir = Path.home() / "Library" / "Logs" / "antigravity-cloud"
    log_dir.mkdir(parents=True, exist_ok=True)
    log_path = str(log_dir / "cognee_snapshot.log")
    slots = []
    for slot in args.at:
        hour, _, minute = slot.partition(":")
        slots.append({"Hour": int(hour), "Minute": int(minute)})
    plist = {
        "Label": LAUNCHAGENT_LABEL,
        "ProgramArguments": [
            "/usr/bin/python3", str(script), "push",
            "--target", args.target, "--start-delay-sec", "90",
        ],
        "StartCalendarInterval": slots,
        "ProcessType": "Background",
        "LowPriorityIO": True,
        "Nice": 10,
        "StandardOutPath": log_path,
        "StandardErrorPath": log_path,
    }
    plist_path = Path.home() / "Library" / "LaunchAgents" / f"{LAUNCHAGENT_LABEL}.plist"
    plist_path.parent.mkdir(parents=True, exist_ok=True)
    with open(plist_path, "wb") as fh:
        plistlib.dump(plist, fh)
    if not args.no_load:
        domain = f"gui/{os.getuid()}"
        subprocess.run(["launchctl", "bootout", f"{domain}/{LAUNCHAGENT_LABEL}"], capture_output=True)
        subprocess.run(["launchctl", "bootstrap", domain, str(plist_path)], check=True)
    log.info("scheduled %s at %s, log: %s", LAUNCHAGENT_LABEL, ", ".join(args.at), log_path)
    return 0


# --------------------------------------------------------------------------- CLI


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Signed Mac -> cloud replica of the Cognee memory index")
    sub = parser.add_subparsers(dest="command", required=True)

    p_key = sub.add_parser("init-key", help="create the shared signing key if it is missing")
    p_key.add_argument("--key-file", default=str(default_key_file()))

    p_push = sub.add_parser("push", help="(Mac) build a snapshot and send it over Taildrop")
    p_push.add_argument("--index-dir", default=str(default_index_dir()))
    p_push.add_argument("--key-file", default=str(default_key_file()))
    p_push.add_argument("--target", default=os.environ.get("COGNEE_SNAPSHOT_TARGET", DEFAULT_TARGET))
    p_push.add_argument("--work-dir", default=str(default_work_dir()))
    p_push.add_argument("--state-file", default=str(default_runtime_dir() / "cognee_snapshot_push_state.json"))
    p_push.add_argument("--wait-for-sync-min", type=int, default=240)
    # 12 h keeps the early slot primary: the midday slot (8 h later) only sends when the early
    # one was missed, and the next early slot (15 h after midday) is always allowed again.
    p_push.add_argument("--min-interval-hours", type=float, default=12.0)
    p_push.add_argument("--start-delay-sec", type=int, default=0)
    p_push.add_argument("--force", action="store_true", help="send even when nothing changed")
    p_push.add_argument("--no-send", action="store_true", help="build the snapshot and keep it locally")

    p_recv = sub.add_parser("receive", help="(cloud, root) fetch, verify and apply snapshots")
    p_recv.add_argument("--owner", required=True, help="unprivileged user that owns the index")
    p_recv.add_argument("--index-dir", required=True)
    p_recv.add_argument("--key-file", default=str(default_key_file()))
    p_recv.add_argument("--state-dir", default=str(DEFAULT_ROOT_STATE_DIR))
    p_recv.add_argument("--skip-fetch", action="store_true", help="only process files already in the inbox")
    p_recv.add_argument("--skip-probe", action="store_true")
    p_recv.add_argument("--stale-after-hours", type=float, default=STALE_AFTER_HOURS,
                        help="alert when no snapshot was applied for this long (0 disables)")
    p_recv.add_argument("--no-notify", action="store_true", help="never send alerts")

    p_apply = sub.add_parser("apply", help="(cloud, index owner) swap one verified snapshot in")
    p_apply.add_argument("--archive", required=True)
    p_apply.add_argument("--manifest", required=True)
    p_apply.add_argument("--index-dir", required=True)
    p_apply.add_argument("--skip-probe", action="store_true")

    p_inst = sub.add_parser("install-launchagent", help="(Mac) schedule the push")
    p_inst.add_argument("--key-file", default=str(default_key_file()))
    p_inst.add_argument("--target", default=os.environ.get("COGNEE_SNAPSHOT_TARGET", DEFAULT_TARGET))
    p_inst.add_argument("--runtime-dir", default=str(default_runtime_dir()))
    p_inst.add_argument("--at", action="append", default=None, metavar="HH:MM",
                        help="local start time, repeatable (default 05:17 and 13:43)")
    p_inst.add_argument("--no-load", action="store_true", help="write the plist without loading it")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s", datefmt="%Y-%m-%dT%H:%M:%S%z")
    try:
        if args.command == "init-key":
            created = init_key(Path(args.key_file).expanduser())
            log.info("signing key %s at %s", "created" if created else "already present", args.key_file)
            return 0
        if args.command == "push":
            return push(args)
        if args.command == "receive":
            return cmd_receive(args)
        if args.command == "apply":
            return cmd_apply(args)
        if args.command == "install-launchagent":
            if not args.at:
                # Two slots a day. The second only fires when the first was missed or failed.
                args.at = ["05:17", "13:43"]
            return install_launchagent(args)
    except SnapshotError as exc:
        log.error("%s", exc)
        return 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
