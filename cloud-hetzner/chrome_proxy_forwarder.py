#!/usr/bin/env python3
"""
Always-On Fail-Closed Loopback Proxy Firewall & Residential ISP Auth Forwarder
(`chrome_proxy_forwarder.py`, default `127.0.0.1:19223`).

Designed to enforce `platform-ban-guard` Law #6 and Law #9 for Headed Agent Chrome (`:9222`):
1. Chrome `:9222` ALWAYS connects through `http://127.0.0.1:19223` (never direct).
2. Supports upstream static residential ISP proxies via `CHROME_PROXY_SERVER`:
   - `http://[user:pass@]host:port` (HTTP/HTTPS `CONNECT` with `Proxy-Authorization: Basic`)
   - `socks5://[user:pass@]host:port` or `socks5h://...` (SOCKS5 RFC 1928/1929 with `ATYP=0x03`
     remote hostname resolution so zero datacenter DNS queries leak).
3. Verifies upstream exit IP against host datacenter `PUBLIC_IP` (`upstream_exit_ip != host_public_ip`).
4. FAIL-CLOSED (`403` / `503`, zero direct datacenter fallback, `0` retries):
   - Protected authenticated social, messaging, and marketplace domains (`x.com`, `instagram.com`,
     `threads.com`, `facebook.com`, `linkedin.com`, `reddit.com`, `tiktok.com`, `youtube.com`,
     `zalo.me`, `whatsapp.com`, `chotot.com`, and their CDNs) are BLOCKED (`403`) whenever
     `CHROME_PROXY_SERVER` is unset OR `exitIpVerifiedNonDatacenter` is `False`.
   - When `CHROME_PROXY_SERVER` is configured, 100% of browser traffic routes through the
     residential proxy; if the upstream proxy drops, requests fail closed (`502/503`) with
     ZERO direct-egress fallback and ZERO retry loops.
5. Exposes `GET /__proxy_health__` on loopback for `agy_sidecar_scheduler.py` pre-flight checks.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import datetime as dt
import json
import os
import signal
import struct
import sys
import time
import urllib.parse
from dataclasses import dataclass
from typing import Any, Dict, Optional, Tuple


PROTECTED_SOCIAL_DOMAINS: Tuple[str, ...] = (
    "x.com",
    "twitter.com",
    "twimg.com",
    "t.co",
    "instagram.com",
    "cdninstagram.com",
    "threads.com",
    "threads.net",
    "facebook.com",
    "messenger.com",
    "fbcdn.net",
    "fbsbx.com",
    "linkedin.com",
    "licdn.com",
    "reddit.com",
    "redd.it",
    "redditmedia.com",
    "tiktok.com",
    "tiktokcdn.com",
    "youtube.com",
    "youtu.be",
    "googlevideo.com",
    "studio.youtube.com",
    "zalo.me",
    "chat.zalo.me",
    "zadn.vn",
    "whatsapp.com",
    "web.whatsapp.com",
    "whatsapp.net",
    "chotot.com",
    "chotot.org",
)


def is_protected_social_host(hostname: str) -> bool:
    clean = (hostname or "").strip().lower().rstrip(".")
    if clean.startswith("[") and clean.endswith("]"):
        clean = clean[1:-1]
    if not clean:
        return False
    for dom in PROTECTED_SOCIAL_DOMAINS:
        if clean == dom or clean.endswith("." + dom):
            return True
    return False


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


@dataclass
class UpstreamProxySpec:
    scheme: str  # "http" | "socks5"
    host: str
    port: int
    username: str = ""
    password: str = ""

    @classmethod
    def parse(cls, raw_url: str) -> Optional["UpstreamProxySpec"]:
        cleaned = (raw_url or "").strip()
        if not cleaned:
            return None
        if "://" not in cleaned:
            cleaned = "http://" + cleaned
        parsed = urllib.parse.urlsplit(cleaned)
        scheme = (parsed.scheme or "").lower()
        if scheme in ("http", "https"):
            norm_scheme = "http"
        elif scheme in ("socks5", "socks5h"):
            norm_scheme = "socks5"
        else:
            raise ValueError(f"Unsupported CHROME_PROXY_SERVER scheme: {scheme}")
        if not parsed.hostname or not parsed.port:
            raise ValueError("CHROME_PROXY_SERVER must include host:port")
        return cls(
            scheme=norm_scheme,
            host=parsed.hostname,
            port=int(parsed.port),
            username=urllib.parse.unquote(parsed.username or ""),
            password=urllib.parse.unquote(parsed.password or ""),
        )

    @property
    def basic_auth_header(self) -> Optional[str]:
        if not self.username and not self.password:
            return None
        token = base64.b64encode(f"{self.username}:{self.password}".encode("utf-8")).decode("ascii")
        return f"Basic {token}"


class FailClosedChromeProxyForwarder:
    """Loopback HTTP/CONNECT proxy enforcing residential-IP isolation for Agent Chrome `:9222`."""

    def __init__(
        self,
        bind_host: str = "127.0.0.1",
        port: int = 19223,
        upstream_url: str = "",
        host_public_ip: str = "",
        connect_timeout: float = 10.0,
    ) -> None:
        self.bind_host = bind_host
        self.port = port
        self.upstream = UpstreamProxySpec.parse(upstream_url)
        self.host_public_ip = (host_public_ip or "").strip()
        self.connect_timeout = connect_timeout

        self.upstream_exit_ip: str = ""
        self.upstream_healthy: bool = False
        self.exit_ip_verified_non_datacenter: bool = False
        self.last_checked_at: str = ""
        self.last_check_error: str = ""
        self._server: Optional[asyncio.AbstractServer] = None
        self._probe_task: Optional[asyncio.Task[None]] = None

    def health_payload(self) -> Dict[str, Any]:
        return {
            "ok": True,
            "proxyConfigured": self.upstream is not None,
            "upstreamScheme": self.upstream.scheme if self.upstream else "none",
            "upstreamHealthy": self.upstream_healthy,
            "exitIpVerifiedNonDatacenter": self.exit_ip_verified_non_datacenter,
            "hostPublicIp": self.host_public_ip,
            "upstreamExitIp": self.upstream_exit_ip,
            "checkedAt": self.last_checked_at or utc_now_iso(),
            "lastError": self.last_check_error or None,
        }

    async def _open_upstream_tunnel(
        self,
        target_host: str,
        target_port: int,
    ) -> Tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        """Connect to `(target_host, target_port)` strictly via upstream proxy (0 retries)."""
        assert self.upstream is not None
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(self.upstream.host, self.upstream.port),
            timeout=self.connect_timeout,
        )
        try:
            if self.upstream.scheme == "http":
                req = f"CONNECT {target_host}:{target_port} HTTP/1.1\r\nHost: {target_host}:{target_port}\r\n"
                auth = self.upstream.basic_auth_header
                if auth:
                    req += f"Proxy-Authorization: {auth}\r\n"
                req += "Proxy-Connection: Keep-Alive\r\n\r\n"
                writer.write(req.encode("utf-8"))
                await writer.drain()
                resp_head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=self.connect_timeout)
                status_line = resp_head.split(b"\r\n", 1)[0].decode("latin-1", errors="replace")
                parts = status_line.split(" ", 2)
                if len(parts) < 2 or parts[1] != "200":
                    raise RuntimeError(f"Upstream HTTP CONNECT failed: {status_line}")
                return reader, writer

            # SOCKS5 with ATYP=0x03 remote domain resolution (zero local DNS leak)
            has_auth = bool(self.upstream.username or self.upstream.password)
            methods = b"\x05\x02\x00\x02" if has_auth else b"\x05\x01\x00"
            writer.write(methods)
            await writer.drain()
            choice = await asyncio.wait_for(reader.readexactly(2), timeout=self.connect_timeout)
            if choice[0] != 0x05:
                raise RuntimeError("Invalid SOCKS5 greeting")
            if choice[1] == 0x02:
                u_b = self.upstream.username.encode("utf-8")
                p_b = self.upstream.password.encode("utf-8")
                auth_pkt = bytes([0x01, len(u_b)]) + u_b + bytes([len(p_b)]) + p_b
                writer.write(auth_pkt)
                await writer.drain()
                auth_res = await asyncio.wait_for(reader.readexactly(2), timeout=self.connect_timeout)
                if auth_res[1] != 0x00:
                    raise RuntimeError("SOCKS5 authentication rejected")
            elif choice[1] != 0x00:
                raise RuntimeError(f"SOCKS5 unsupported auth method: {choice[1]}")

            host_b = target_host.encode("idna")
            if len(host_b) > 255:
                raise ValueError("Target hostname too long for SOCKS5")
            connect_pkt = b"\x05\x01\x00\x03" + bytes([len(host_b)]) + host_b + struct.pack("!H", target_port)
            writer.write(connect_pkt)
            await writer.drain()
            hdr = await asyncio.wait_for(reader.readexactly(4), timeout=self.connect_timeout)
            if hdr[1] != 0x00:
                raise RuntimeError(f"SOCKS5 CONNECT failed with code {hdr[1]}")
            atyp = hdr[3]
            if atyp == 0x01:
                await asyncio.wait_for(reader.readexactly(4 + 2), timeout=self.connect_timeout)
            elif atyp == 0x03:
                alen = (await asyncio.wait_for(reader.readexactly(1), timeout=self.connect_timeout))[0]
                await asyncio.wait_for(reader.readexactly(alen + 2), timeout=self.connect_timeout)
            elif atyp == 0x04:
                await asyncio.wait_for(reader.readexactly(16 + 2), timeout=self.connect_timeout)
            return reader, writer
        except Exception:
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass
            raise

    async def refresh_egress_verification(self) -> Dict[str, Any]:
        """Verify host datacenter IP vs upstream residential proxy exit IP."""
        self.last_checked_at = utc_now_iso()
        if not self.host_public_ip:
            self.host_public_ip = await self._probe_plain_http_ip(via_upstream=False)

        if self.upstream is None:
            self.upstream_healthy = False
            self.upstream_exit_ip = ""
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "CHROME_PROXY_SERVER is not configured"
            return self.health_payload()

        ip = await self._probe_plain_http_ip(via_upstream=True)
        if not ip:
            self.upstream_healthy = False
            self.upstream_exit_ip = ""
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "Failed to verify exit IP through CHROME_PROXY_SERVER"
            return self.health_payload()

        self.upstream_exit_ip = ip
        self.upstream_healthy = True
        if not self.host_public_ip:
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "Host datacenter public IP unknown; cannot verify non-datacenter proxy egress"
        elif ip == self.host_public_ip:
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = f"Proxy exit IP ({ip}) matches host datacenter IP"
        else:
            self.exit_ip_verified_non_datacenter = True
            self.last_check_error = ""
        return self.health_payload()

    async def _probe_plain_http_ip(self, via_upstream: bool) -> str:
        probe_host = "api.ipify.org"
        try:
            if via_upstream:
                r, w = await self._open_upstream_tunnel(probe_host, 80)
            else:
                r, w = await asyncio.wait_for(asyncio.open_connection(probe_host, 80), timeout=5.0)
            try:
                w.write(f"GET / HTTP/1.1\r\nHost: {probe_host}\r\nConnection: close\r\n\r\n".encode("ascii"))
                await w.drain()
                raw = await asyncio.wait_for(r.read(2048), timeout=6.0)
                if b"\r\n\r\n" in raw:
                    body = raw.split(b"\r\n\r\n", 1)[1].decode("utf-8", errors="replace").strip()
                    if 6 <= len(body) <= 45 and " " not in body and "<" not in body:
                        return body
            finally:
                w.close()
                await w.wait_closed()
        except Exception:
            pass
        return ""

    async def _periodic_probe_loop(self) -> None:
        while True:
            await asyncio.sleep(180.0)
            try:
                await self.refresh_egress_verification()
            except Exception:
                pass

    def _check_domain_allowed(self, target_host: str) -> Tuple[bool, int, str]:
        """Return `(allowed, http_error_code, reason)`."""
        is_social = is_protected_social_host(target_host)
        if self.upstream is None:
            if is_social:
                return (
                    False,
                    403,
                    f"Blocked by platform-ban-guard: {target_host} requires CHROME_PROXY_SERVER (residential ISP IP)",
                )
            return (True, 200, "direct-non-social")

        # When CHROME_PROXY_SERVER is set, protected social domains ALSO require verified non-datacenter exit IP
        if is_social and not self.exit_ip_verified_non_datacenter:
            return (
                False,
                503,
                f"Blocked by platform-ban-guard: residential proxy egress not verified for {target_host}",
            )
        return (True, 200, "via-upstream")

    async def _pipe_bidirectional(
        self,
        r1: asyncio.StreamReader,
        w1: asyncio.StreamWriter,
        r2: asyncio.StreamReader,
        w2: asyncio.StreamWriter,
    ) -> None:
        async def _copy(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
            try:
                while True:
                    chunk = await src.read(65536)
                    if not chunk:
                        break
                    dst.write(chunk)
                    await dst.drain()
            except Exception:
                pass
            finally:
                try:
                    dst.close()
                except Exception:
                    pass

        await asyncio.gather(_copy(r1, w2), _copy(r2, w1))

    @staticmethod
    async def _send_error(writer: asyncio.StreamWriter, code: int, status_text: str, message: str) -> None:
        payload = json.dumps({"ok": False, "error": message}).encode("utf-8")
        hdr = (
            f"HTTP/1.1 {code} {status_text}\r\n"
            f"Content-Type: application/json; charset=utf-8\r\n"
            f"Content-Length: {len(payload)}\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("ascii")
        writer.write(hdr + payload)
        await writer.drain()

    async def _handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            head_b = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=20.0)
            head_str = head_b[:-4].decode("latin-1", errors="replace")
            lines = head_str.split("\r\n")
            if not lines:
                return
            parts = lines[0].split(" ")
            if len(parts) < 2:
                return
            method = parts[0].upper()
            target = parts[1]

            # Loopback health endpoint (`GET /__proxy_health__` or `http://127.0.0.1:19223/__proxy_health__`)
            if method == "GET" and (target == "/__proxy_health__" or target.endswith("/__proxy_health__")):
                body = json.dumps(self.health_payload()).encode("utf-8")
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n"
                    + f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode("ascii")
                    + body
                )
                await writer.drain()
                return

            if method == "CONNECT":
                if ":" in target:
                    h_part, p_part = target.rsplit(":", 1)
                    target_host = h_part.strip("[]")
                    target_port = int(p_part)
                else:
                    target_host = target.strip("[]")
                    target_port = 443

                allowed, err_code, reason = self._check_domain_allowed(target_host)
                if not allowed:
                    await self._send_error(writer, err_code, "Forbidden" if err_code == 403 else "Service Unavailable", reason)
                    return

                try:
                    if self.upstream is not None:
                        up_r, up_w = await self._open_upstream_tunnel(target_host, target_port)
                    else:
                        up_r, up_w = await asyncio.wait_for(
                            asyncio.open_connection(target_host, target_port),
                            timeout=self.connect_timeout,
                        )
                except Exception as exc:
                    await self._send_error(writer, 502, "Bad Gateway", f"Upstream connection failed (0 retries): {exc}")
                    return

                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
                await self._pipe_bidirectional(reader, writer, up_r, up_w)
                return

            # Plain HTTP proxy request (`GET http://host[:port]/path HTTP/1.1`)
            parsed = urllib.parse.urlsplit(target)
            target_host = parsed.hostname or ""
            target_port = int(parsed.port or 80)
            if not target_host:
                for hline in lines[1:]:
                    if hline.lower().startswith("host:"):
                        hv = hline.split(":", 1)[1].strip()
                        if ":" in hv:
                            target_host, p_s = hv.rsplit(":", 1)
                            target_port = int(p_s)
                        else:
                            target_host = hv
                        break

            allowed, err_code, reason = self._check_domain_allowed(target_host)
            if not allowed:
                await self._send_error(writer, err_code, "Forbidden" if err_code == 403 else "Service Unavailable", reason)
                return

            rel_path = parsed.path or "/"
            if parsed.query:
                rel_path += "?" + parsed.query
            rebuilt_first = f"{method} {rel_path} {parts[2] if len(parts) > 2 else 'HTTP/1.1'}"
            filtered_hdrs = [
                hl for hl in lines[1:] if not hl.lower().startswith(("proxy-authorization:", "proxy-connection:"))
            ]
            outbound_head = ("\r\n".join([rebuilt_first, *filtered_hdrs]) + "\r\n\r\n").encode("latin-1")

            try:
                if self.upstream is not None:
                    up_r, up_w = await self._open_upstream_tunnel(target_host, target_port)
                else:
                    up_r, up_w = await asyncio.wait_for(
                        asyncio.open_connection(target_host, target_port),
                        timeout=self.connect_timeout,
                    )
            except Exception as exc:
                await self._send_error(writer, 502, "Bad Gateway", f"Upstream connection failed (0 retries): {exc}")
                return

            up_w.write(outbound_head)
            await up_w.drain()
            await self._pipe_bidirectional(reader, writer, up_r, up_w)
        except Exception:
            pass
        finally:
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    async def start(self, run_initial_probe: bool = True) -> Tuple[str, int]:
        if run_initial_probe:
            await self.refresh_egress_verification()
        self._server = await asyncio.start_server(
            self._handle_client,
            host=self.bind_host,
            port=self.port,
            reuse_address=True,
        )
        sock = self._server.sockets[0]
        h, p = sock.getsockname()[:2]
        self.port = int(p)
        self._probe_task = asyncio.create_task(self._periodic_probe_loop())
        return str(h), int(p)

    async def stop(self) -> None:
        if self._probe_task:
            self._probe_task.cancel()
            self._probe_task = None
        if self._server:
            self._server.close()
            await self._server.wait_closed()
            self._server = None


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Fail-Closed Loopback Proxy Firewall for Headed Agent Chrome :9222")
    p.add_argument("--bind", default="127.0.0.1")
    p.add_argument("--port", type=int, default=int(os.environ.get("CHROME_FORWARDER_PORT", "19223")))
    p.add_argument("--upstream", default=os.environ.get("CHROME_PROXY_SERVER", ""))
    p.add_argument("--host-public-ip", default=os.environ.get("SERVER_PUBLIC_IP", ""))
    return p.parse_args()


async def _async_main() -> int:
    args = parse_args()
    fwd = FailClosedChromeProxyForwarder(
        bind_host=args.bind,
        port=args.port,
        upstream_url=args.upstream,
        host_public_ip=args.host_public_ip,
    )
    h, p = await fwd.start(run_initial_probe=True)
    print(f"[chrome-proxy-forwarder] Listening on http://{h}:{p} health={json.dumps(fwd.health_payload())}", flush=True)
    stop_ev = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_ev.set)
        except NotImplementedError:
            pass
    await stop_ev.wait()
    await fwd.stop()
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(_async_main()))
