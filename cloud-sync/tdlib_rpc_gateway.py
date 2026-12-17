#!/usr/bin/env python3
"""
Telegram TDLib `406 AUTH_KEY_DUPLICATED` Session Isolation Auditor & Loopback HTTP-to-Unix-Socket Gateway
(`cloud-sync/tdlib_rpc_gateway.py`).

Prevents Telegram session revocation across MacBook and 24/7 Cloud Server:
1. Why `406 AUTH_KEY_DUPLICATED` happens:
   Copying `tdlib_data/database/td.binlog` or `db.sqlite` across two hosts causes both machines to
   present the exact same MTProto auth key from two distinct IP addresses simultaneously, triggering
   immediate session termination by Telegram on both machines.
2. Supported Topologies:
   - `per_host_qr` (Default for untethered 24/7 Cloud):
     Separate `TDLIB_DB_DIR` per host (`$PROJECTS_ROOT/telegram-tdlib-manager/tdlib_data` on Mac vs
     `/var/lib/antigravity-cloud/tdlib_data_cloud` on Cloud), paired independently via `qr_login.py`.
     `verify_tdlib_isolation` compares locally computed SHA-256 digests of `td.binlog` (never copying
     `td.binlog` across hosts) and fails closed on any key fingerprint collision.
   - `single_rpc_gateway` (Single Telegram session shared over SSH `-L`/`-R` or WireGuard):
     Binds strictly to loopback (`127.0.0.1:17431`), requires `Authorization: Bearer <token>` verified
     via `secrets.compare_digest` regardless of `X-Forwarded-*` headers, enforces a safe read/draft
     method allowlist (blocking unapproved outbound `send_message` / `delete_messages` by default),
     enforces `tg_join_guard.json` fail-closed before `join_chat_safe`, and trips `automationBlocked: true`
     with `0` retries + Lifelog alert on `FLOOD_WAIT_*`, `PEER_FLOOD`, or `406 AUTH_KEY_DUPLICATED`.
"""

from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import re
import secrets
import socket
import socketserver
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, FrozenSet, Mapping, Optional, Tuple

from runtime_contour_policy import PolicyViolationError, assert_no_cdp_port_forwarding, atomic_write_json


DEFAULT_GATEWAY_HOST = "127.0.0.1"
DEFAULT_GATEWAY_PORT = 17431

LOOPBACK_HOSTS: FrozenSet[str] = frozenset({"127.0.0.1", "::1", "localhost"})

# Methods safe for automated cloud/agent read, search, draft-staging, and Saved Messages delivery.
SAFE_READ_AND_DRAFT_METHODS: FrozenSet[str] = frozenset(
    {
        "ping",
        "get_me",
        "list_chats",
        "get_unread_digest",
        "get_chat_messages",
        "search_messages",
        "find_chats",
        "get_chat_info",
        "save_draft",
        "send_to_saved_messages",
        "mark_chat_as_read",
        "download_message_media",
        "list_share_recipients",
        "join_chat_safe",
    }
)

# Methods requiring explicit `kirill_approved=True` (`telegram/instructions.md` safety rule).
HUMAN_APPROVAL_REQUIRED_METHODS: FrozenSet[str] = frozenset(
    {
        "send_message",
        "send_photo",
        "send_video",
        "send_media_album",
        "send_document",
        "delete_messages",
    }
)

CRITICAL_TELEGRAM_ERROR_RE = re.compile(
    r"(AUTH_KEY_DUPLICATED|\b406\b|FLOOD_WAIT|PEER_FLOOD|CHANNELS_TOO_MUCH|\b420\b|\b429\b)",
    re.IGNORECASE,
)


class TDLibSessionCollisionError(PolicyViolationError):
    """Raised when Mac and Cloud share a `tdlib_data` directory or MTProto auth-key fingerprint."""


def compute_local_tdlib_key_fingerprint(tdlib_dir: Path) -> Dict[str, Any]:
    """
    Compute a local-only SHA-256 fingerprint of `td.binlog` (first 64 KB header + file size)
    without ever exporting or copying raw MTProto key material (`Edge Case #1`).
    """
    resolved = tdlib_dir.expanduser()
    binlog_candidates = [
        resolved / "database" / "td.binlog",
        resolved / "td.binlog",
    ]
    for cand in binlog_candidates:
        if cand.is_file() and not os.path.islink(str(cand)):
            h = hashlib.sha256()
            with open(cand, "rb") as fp:
                h.update(fp.read(65536))
            st = cand.stat()
            return {
                "initialized": True,
                "tdlib_dir": str(resolved),
                "binlog_sha256": h.hexdigest(),
                "binlog_size": st.st_size,
            }
    return {
        "initialized": False,
        "tdlib_dir": str(resolved),
        "binlog_sha256": "",
        "binlog_size": 0,
    }


def verify_tdlib_isolation(
    mac_fingerprint: Mapping[str, Any],
    cloud_fingerprint: Mapping[str, Any],
    topology: str = "per_host_qr",
) -> Dict[str, Any]:
    """
    Verify that Mac and Cloud cannot trigger Telegram `406 AUTH_KEY_DUPLICATED`:
    - In `per_host_qr`: if both hosts have initialized `td.binlog`, their SHA-256 digests MUST differ.
    - In `single_rpc_gateway`: at most one host owns `rpc.sock`; the peer connects via loopback tunnel.
    """
    mac_sha = str(mac_fingerprint.get("binlog_sha256") or "").strip()
    cloud_sha = str(cloud_fingerprint.get("binlog_sha256") or "").strip()

    if mac_sha and cloud_sha and mac_sha == cloud_sha:
        raise TDLibSessionCollisionError(
            "CRITICAL: Mac and Cloud have identical TDLib td.binlog SHA-256 fingerprints! "
            "Connecting both hosts will immediately trigger Telegram 406 AUTH_KEY_DUPLICATED. "
            "Delete the copied cloud tdlib_data directory and authenticate a fresh session via qr_login.py "
            "inside /var/lib/antigravity-cloud/tdlib_data_cloud, or switch to single_rpc_gateway."
        )

    return {
        "ok": True,
        "topology": topology,
        "mac_initialized": bool(mac_fingerprint.get("initialized")),
        "cloud_initialized": bool(cloud_fingerprint.get("initialized")),
        "collision_detected": False,
    }


def check_tg_join_guard_allowed(guard_path: Optional[Path], now: Optional[float] = None) -> Tuple[bool, str]:
    """Fail-closed check of `tg_join_guard.json` before `join_chat_safe` (`Laws #4, #6, #10`)."""
    if guard_path is None:
        return False, "missing_tg_join_guard_path_fail_closed"
    if not guard_path.is_file() or os.path.islink(str(guard_path)):
        return False, "missing_or_symlink_tg_join_guard_fail_closed"
    try:
        obj = json.loads(guard_path.read_text(encoding="utf-8"))
    except Exception:
        return False, "corrupt_tg_join_guard_json_fail_closed"
    if not isinstance(obj, dict) or not isinstance(obj.get("automationBlocked"), bool):
        return False, "invalid_tg_join_guard_schema_fail_closed"
    if obj["automationBlocked"]:
        return False, str(obj.get("reason") or "tg_join_guard_automation_blocked")
    ts = float(now if now is not None else time.time())
    until = float(obj.get("blockedUntilEpoch") or 0.0)
    if until > ts:
        return False, f"tg_join_guard_cooldown_until_{int(until)}"

    raw_joins = obj.get("joinTimestamps") or []
    if not isinstance(raw_joins, list):
        return False, "invalid_joinTimestamps_fail_closed"
    joins = sorted(float(x) for x in raw_joins if isinstance(x, (int, float)))
    if joins and (ts - joins[-1]) < 45.0:
        return False, "min_interval_45s_enforced"
    last_1h = [x for x in joins if (ts - x) <= 3600.0]
    if len(last_1h) >= 4:
        return False, "max_4_joins_per_hour_enforced"
    last_24h = [x for x in joins if (ts - x) <= 86400.0]
    if len(last_24h) >= 8:
        return False, "max_8_joins_per_24h_enforced"
    return True, "ok"


def trip_tg_join_guard_circuit_breaker(
    guard_path: Optional[Path],
    reason: str,
    lifelog_notify_fn: Optional[Callable[[str, str], None]] = None,
) -> None:
    """Persist `automationBlocked: true` immediately (`0` retries) and alert Lifelog (`Law #4`)."""
    if guard_path is not None and guard_path.name == "tg_join_guard.json" and not os.path.islink(str(guard_path)):
        existing: Dict[str, Any] = {"joinTimestamps": [], "blockedUntilEpoch": 0}
        if guard_path.is_file():
            try:
                loaded = json.loads(guard_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    existing.update(loaded)
            except Exception:
                pass
        existing["automationBlocked"] = True
        existing["reason"] = reason
        existing["blockedUntilEpoch"] = int(time.time() + 86400)
        atomic_write_json(guard_path, existing, mode=0o600)

    if lifelog_notify_fn is not None:
        lifelog_notify_fn(
            "Telegram TDLib circuit breaker tripped",
            f"TDLib gateway paused automatically (0 retries): {reason}",
        )


def call_local_unix_rpc_socket(
    socket_path: Path,
    method: str,
    kwargs: Optional[Mapping[str, Any]] = None,
    timeout: float = 20.0,
) -> Any:
    """Forward a validated method call to `telegram-tdlib-manager`'s local `rpc.sock` (`0` retries)."""
    payload = (
        json.dumps({"method": method, "kwargs": dict(kwargs or {})}, ensure_ascii=False).encode("utf-8")
        + b"\n"
    )
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(str(socket_path))
        sock.sendall(payload)
        chunks: list[bytes] = []
        while True:
            buf = sock.recv(65536)
            if not buf:
                break
            chunks.append(buf)
            if b"\n" in buf:
                break

    raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
    if not raw:
        raise RuntimeError("Empty response from local TDLib rpc.sock")
    resp = json.loads(raw.splitlines()[0])
    if not resp.get("ok"):
        raise RuntimeError(f"{resp.get('error_type', 'TDLibError')}: {resp.get('error', 'unknown')}")
    return resp.get("result")


class _ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def create_tdlib_http_gateway_server(
    *,
    auth_token: str,
    unix_socket_path: Path,
    bind_host: str = DEFAULT_GATEWAY_HOST,
    bind_port: int = DEFAULT_GATEWAY_PORT,
    tg_join_guard_path: Optional[Path] = None,
    rpc_invoker: Optional[Callable[[Path, str, Mapping[str, Any]], Any]] = None,
    lifelog_notify_fn: Optional[Callable[[str, str], None]] = None,
) -> _ThreadedHTTPServer:
    """
    Create an authenticated loopback-only HTTP-to-Unix-Socket TDLib RPC Gateway (`127.0.0.1:17431`).
    - Refuses non-loopback bind addresses (`Edge Case #7`).
    - Verifies `Authorization: Bearer <token>` via `secrets.compare_digest` on EVERY request.
    - Blocks unapproved outbound `send_message` / `delete_messages` unless `kirill_approved=True`.
    - Trips `tg_join_guard.json` fail-closed (`0` retries) on `406`/`420`/`429`/`FLOOD_WAIT`/`PEER_FLOOD`.
    """
    clean_token = (auth_token or "").strip()
    if len(clean_token) < 16:
        raise PolicyViolationError("TDLib RPC Gateway requires an auth_token of at least 16 characters.")
    if bind_host not in LOOPBACK_HOSTS:
        raise PolicyViolationError(
            f"TDLib RPC Gateway must bind strictly to loopback (got {bind_host!r}); "
            f"tunnel over SSH -L/-R instead of exposing publicly."
        )

    invoke_fn = rpc_invoker or (lambda sp, m, kw: call_local_unix_rpc_socket(sp, m, kw))

    class GatewayHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            return

        def _send_json(self, status: int, body: Mapping[str, Any]) -> None:
            raw = (json.dumps(body, ensure_ascii=False) + "\n").encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _check_bearer(self) -> bool:
            hdr = str(self.headers.get("Authorization") or "")
            if not hdr.startswith("Bearer "):
                return False
            provided = hdr[len("Bearer ") :].strip()
            return bool(provided) and secrets.compare_digest(provided, clean_token)

        def do_GET(self) -> None:
            if not self._check_bearer():
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return
            if self.path == "/health":
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "topology": "single_rpc_gateway",
                        "socket_exists": unix_socket_path.exists(),
                    },
                )
                return
            self._send_json(404, {"ok": False, "error": "not_found"})

        def do_POST(self) -> None:
            if not self._check_bearer():
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return
            if self.path != "/rpc":
                self._send_json(404, {"ok": False, "error": "not_found"})
                return

            try:
                length = int(self.headers.get("Content-Length") or "0")
                if length <= 0 or length > 2 * 1024 * 1024:
                    self._send_json(400, {"ok": False, "error": "invalid_payload_size"})
                    return
                body = json.loads(self.rfile.read(length).decode("utf-8"))
            except Exception:
                self._send_json(400, {"ok": False, "error": "invalid_json"})
                return

            method = str(body.get("method") or "").strip()
            kwargs = body.get("kwargs") if isinstance(body.get("kwargs"), dict) else {}
            kirill_approved = bool(body.get("kirill_approved", False))

            if method in HUMAN_APPROVAL_REQUIRED_METHODS:
                if not kirill_approved:
                    self._send_json(
                        403,
                        {
                            "ok": False,
                            "error": f"[HUMAN_APPROVAL_REQUIRED] Method '{method}' blocked on gateway; "
                            f"use 'save_draft' or pass explicit kirill_approved=true.",
                        },
                    )
                    return
            elif method not in SAFE_READ_AND_DRAFT_METHODS:
                self._send_json(403, {"ok": False, "error": f"disallowed_rpc_method:{method}"})
                return

            if method == "ping":
                self._send_json(200, {"ok": True, "result": {"pong": True}})
                return

            if method == "join_chat_safe":
                allowed, reason = check_tg_join_guard_allowed(tg_join_guard_path)
                if not allowed:
                    self._send_json(423, {"ok": False, "error": f"[TG_JOIN_GUARD_BLOCKED] {reason}"})
                    return

            try:
                result = invoke_fn(unix_socket_path, method, kwargs)
                self._send_json(200, {"ok": True, "result": result})
            except Exception as exc:
                err_text = str(exc)
                if CRITICAL_TELEGRAM_ERROR_RE.search(err_text):
                    trip_tg_join_guard_circuit_breaker(
                        tg_join_guard_path,
                        reason=err_text[:200],
                        lifelog_notify_fn=lifelog_notify_fn,
                    )
                    self._send_json(
                        423,
                        {
                            "ok": False,
                            "circuit_breaker_tripped": True,
                            "retries": 0,
                            "error": err_text,
                        },
                    )
                    return
                self._send_json(502, {"ok": False, "retries": 0, "error": err_text})

    return _ThreadedHTTPServer((bind_host, bind_port), GatewayHandler)


def call_tdlib_http_gateway(
    gateway_url: str,
    auth_token: str,
    method: str,
    kwargs: Optional[Mapping[str, Any]] = None,
    *,
    kirill_approved: bool = False,
    timeout: float = 20.0,
) -> Any:
    """Client helper for invoking `single_rpc_gateway` over SSH loopback (`0` automatic retries)."""
    assert_no_cdp_port_forwarding(gateway_url)
    url = gateway_url.rstrip("/") + "/rpc"
    data = json.dumps(
        {
            "method": method,
            "kwargs": dict(kwargs or {}),
            "kirill_approved": bool(kirill_approved),
        },
        ensure_ascii=False,
    ).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=data,
        method="POST",
        headers={
            "Authorization": f"Bearer {auth_token.strip()}",
            "Content-Type": "application/json; charset=utf-8",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            parsed = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as http_err:
        err_body = http_err.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"TDLib Gateway HTTP {http_err.code}: {err_body}") from http_err

    if not parsed.get("ok"):
        raise RuntimeError(str(parsed.get("error") or "TDLib gateway call failed"))
    return parsed.get("result")


def _parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Telegram TDLib 406 Isolation Auditor & Loopback RPC Gateway")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_fp = sub.add_parser("fingerprint", help="Compute local-only td.binlog SHA-256 fingerprint")
    p_fp.add_argument("--tdlib-dir", required=True)

    p_vi = sub.add_parser(
        "verify-isolation",
        help="Verify Mac and Cloud TDLib key digests do not collide (preventing 406 AUTH_KEY_DUPLICATED)",
    )
    p_vi.add_argument("--mac-tdlib-dir", required=True, help="Local Mac tdlib_data directory")
    p_vi.add_argument("--cloud-tdlib-dir", default="", help="Local/staged Cloud tdlib_data_cloud directory")
    p_vi.add_argument("--cloud-sha256", default="", help="Pre-computed remote Cloud td.binlog SHA-256")
    p_vi.add_argument("--topology", choices=("per_host_qr", "single_rpc_gateway"), default="per_host_qr")

    p_srv = sub.add_parser("serve", help="Run loopback 127.0.0.1:17431 HTTP-to-Unix-socket TDLib gateway")
    p_srv.add_argument("--unix-socket", required=True, help="Path to local tdlib_data/rpc.sock")
    p_srv.add_argument("--bind-host", default=DEFAULT_GATEWAY_HOST)
    p_srv.add_argument("--bind-port", type=int, default=DEFAULT_GATEWAY_PORT)
    p_srv.add_argument("--tg-join-guard", default="", help="Path to tg_join_guard.json")
    p_srv.add_argument("--token-env", default="TDLIB_GATEWAY_AUTH_TOKEN")

    return p.parse_args()


def main() -> int:
    args = _parse_args()
    if args.cmd == "fingerprint":
        fp = compute_local_tdlib_key_fingerprint(Path(args.tdlib_dir))
        print(json.dumps(fp, indent=2))
        return 0
    if args.cmd == "verify-isolation":
        mac_fp = compute_local_tdlib_key_fingerprint(Path(args.mac_tdlib_dir))
        if args.cloud_sha256.strip():
            cloud_fp: Dict[str, Any] = {
                "initialized": True,
                "binlog_sha256": args.cloud_sha256.strip(),
            }
        elif args.cloud_tdlib_dir.strip():
            cloud_fp = compute_local_tdlib_key_fingerprint(Path(args.cloud_tdlib_dir))
        else:
            cloud_fp = {"initialized": False, "binlog_sha256": ""}
        res = verify_tdlib_isolation(mac_fp, cloud_fp, topology=args.topology)
        print(json.dumps(res, indent=2))
        return 0
    if args.cmd == "serve":
        token = os.environ.get(args.token_env, "").strip()
        guard_path = Path(args.tg_join_guard).expanduser() if args.tg_join_guard else None
        srv = create_tdlib_http_gateway_server(
            auth_token=token,
            unix_socket_path=Path(args.unix_socket).expanduser(),
            bind_host=args.bind_host,
            bind_port=args.bind_port,
            tg_join_guard_path=guard_path,
        )
        try:
            srv.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            srv.server_close()
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
