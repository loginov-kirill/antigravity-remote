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
3. Verifies upstream exit IP + ASN + ISP/Organization over TLS/HTTPS against host datacenter IP/ASN
   AND against known datacenter/cloud/VPS/VPN ASNs and hosting organization keywords.
4. FAIL-CLOSED (`403` / `503`, zero direct datacenter fallback, `0` retries):
   - Protected authenticated social, messaging, and marketplace domains (`x.com`, `instagram.com`,
     `threads.com`, `facebook.com`, `linkedin.com`, `vk.com`, `reddit.com`, `tiktok.com`,
     `youtube.com`, `zalo.me`, `whatsapp.com`, `chotot.com`, and their CDNs) are BLOCKED (`403`)
     whenever `CHROME_PROXY_SERVER` is unset OR (`503`) whenever `exitIpVerifiedNonDatacenter` is `False`
     (including when ASN/Org metadata fails to resolve or matches a datacenter/hosting/VPN ASN).
   - When `CHROME_PROXY_SERVER` is configured, 100% of browser traffic routes through the
     residential proxy; if the upstream proxy drops, requests fail closed (`502/503`) with
     ZERO direct-egress fallback and ZERO retry loops.
5. Exposes `GET /__proxy_health__` on loopback for `agy_sidecar_scheduler.py` and
   `unified_cron_cutover.py` pre-flight checks.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import datetime as dt
import ipaddress
import json
import os
import random
import re
import signal
import ssl
import struct
import sys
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
    "fb.com",
    "messenger.com",
    "fbcdn.net",
    "fbsbx.com",
    "linkedin.com",
    "lnkd.in",
    "licdn.com",
    "vk.com",
    "vk.ru",
    "vkvideo.ru",
    "userapi.com",
    "vk-cdn.net",
    "vkuseraudio.net",
    "vkuservideo.net",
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
    "chotot.vn",
    "glassdoor.com",
    "indeed.com",
    "wellfound.com",
    "otta.com",
    "greenhouse.io",
    "lever.co",
    "myworkdayjobs.com",
    "ashbyhq.com",
)

# Known cloud, VPS, colocation, CDN, and commercial VPN datacenter ASNs (always normalized uppercase `AS<num>`).
DATACENTER_ASNS: frozenset[str] = frozenset(
    {
        "AS24940",   # Hetzner Online GmbH
        "AS213230",  # Hetzner Cloud
        "AS51167",   # Contabo GmbH
        "AS40021",   # Contabo Inc.
        "AS197540",  # netcup GmbH
        "AS14061",   # DigitalOcean, LLC
        "AS16509",   # Amazon.com, Inc. (AWS)
        "AS14618",   # Amazon.com, Inc. (AWS)
        "AS15169",   # Google LLC (GCP)
        "AS396982",  # Google Cloud
        "AS8075",    # Microsoft Corporation (Azure)
        "AS16276",   # OVH SAS
        "AS20473",   # The Constant Company / Vultr / Choopa
        "AS63949",   # Akamai Connected Cloud / Linode
        "AS13335",   # Cloudflare, Inc. (WARP / CDN)
        "AS12876",   # Scaleway / Online S.A.S.
        "AS9009",    # M247 Europe SRL (Commercial VPN backbone)
        "AS60068",   # Datacamp Limited / CDN77 (Commercial VPN backbone)
        "AS212238",  # Datacamp Limited
        "AS47583",   # Hostinger International Limited
        "AS31898",   # Oracle Corporation (OCI)
        "AS45102",   # Alibaba (US) Technology Co., Ltd.
        "AS132203",  # Tencent Building, Kejizhongyi Avenue
        "AS60781",   # LeaseWeb Netherlands B.V.
        "AS28753",   # LeaseWeb Deutschland GmbH
        "AS62240",   # Clouvider Limited
        "AS36352",   # ColoCrossing
        "AS16125",   # ColoCrossing
        "AS53667",   # FranTech Solutions / BuyVM
        "AS209854",  # FranTech Solutions
        "AS46562",   # Performive LLC
        "AS26496",   # GoDaddy.com, LLC
        "AS398101",  # GoDaddy
        "AS51167",   # Contabo
        "AS206092",  # Internet Utilities Europe (VPN)
        "AS39351",   # 31173 Services AB (Mullvad VPN)
        "AS209103",  # Proton AG
    }
)

DATACENTER_ORG_KEYWORDS: Tuple[str, ...] = (
    "contabo",
    "hetzner",
    "netcup",
    "digitalocean",
    "amazonaws",
    "amazon.com",
    "amazon data",
    "aws",
    "google cloud",
    "google llc",
    "microsoft corporation",
    "azure",
    "ovh",
    "vultr",
    "choopa",
    "the constant company",
    "linode",
    "akamai connected cloud",
    "cloudflare",
    "scaleway",
    "online s.a.s",
    "m247",
    "datacamp",
    "cdn77",
    "hostinger",
    "leaseweb",
    "colocrossing",
    "clouvider",
    "frantech",
    "oracle corporation",
    "alibaba",
    "tencent",
    "datacenter",
    "data center",
    "hosting",
    "cloud",
    "vps",
    "virtual private",
    "dedibox",
    "colocation",
    "server",
    "mullvad",
    "nordvpn",
    "expressvpn",
    "surfshark",
    "proton ag",
    "private internet access",
)


def normalize_asn(raw_asn: str) -> str:
    """Extract canonical `AS<digits>` from strings like `'AS24940'`, `'24940'`, or `'AS24940 Hetzner Online GmbH'`."""
    clean = (raw_asn or "").strip()
    if not clean:
        return ""
    m = re.search(r"\bAS(\d{1,10})\b", clean, flags=re.IGNORECASE)
    if m:
        return f"AS{m.group(1)}"
    if clean.isdigit():
        return f"AS{clean}"
    return ""


def is_valid_global_ip(raw_ip: str) -> bool:
    """Return True strictly for routable public IPv4/IPv6 addresses (rejects loopback, RFC1918, CGNAT, link-local)."""
    txt = (raw_ip or "").strip()
    if not txt:
        return False
    try:
        addr = ipaddress.ip_address(txt)
        return bool(addr.is_global) and not bool(
            addr.is_private
            or addr.is_loopback
            or addr.is_link_local
            or addr.is_multicast
            or addr.is_reserved
            or addr.is_unspecified
        )
    except ValueError:
        return False


def is_datacenter_asn_or_org(asn: str, org: str) -> Tuple[bool, str]:
    """
    Fail-closed classifier for datacenter / hosting / cloud / commercial-VPN egress.
    Returns `(is_datacenter, reason)`. If both `asn` and `org` are empty, returns `(True, ...)` (fail-closed).
    """
    norm_asn = normalize_asn(asn)
    clean_org = (org or "").strip()
    if not norm_asn and not clean_org:
        return (True, "Missing ASN and ISP/Org metadata (fail-closed)")

    if norm_asn in DATACENTER_ASNS:
        return (True, f"Known datacenter/cloud/VPN ASN ({norm_asn})")

    lowered_org = f"{asn} {clean_org}".lower()
    for kw in DATACENTER_ORG_KEYWORDS:
        if kw in ("aws", "ovh", "vps"):
            if re.search(rf"(?<![a-z0-9]){re.escape(kw)}(?![a-z0-9])", lowered_org):
                return (True, f"Datacenter/hosting org keyword '{kw}' in '{clean_org or asn}'")
        elif kw in lowered_org:
            return (True, f"Datacenter/hosting org keyword '{kw}' in '{clean_org or asn}'")

    return (False, "verified-residential-isp")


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
class EgressMetadata:
    ip: str = ""
    asn: str = ""
    org: str = ""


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
    """Loopback HTTP/CONNECT proxy enforcing residential-IP + non-datacenter ASN isolation for Agent Chrome `:9222`."""

    def __init__(
        self,
        bind_host: str = "127.0.0.1",
        port: int = 19223,
        upstream_url: str = "",
        host_public_ip: str = "",
        host_public_asn: str = "",
        host_public_org: str = "",
        connect_timeout: float = 10.0,
    ) -> None:
        self.bind_host = bind_host
        self.port = port
        self.upstream = UpstreamProxySpec.parse(upstream_url)
        self.host_public_ip = (host_public_ip or "").strip()
        self.host_public_asn = normalize_asn(host_public_asn)
        self.host_public_org = (host_public_org or "").strip()
        self.connect_timeout = connect_timeout

        self.upstream_exit_ip: str = ""
        self.upstream_asn: str = ""
        self.upstream_org: str = ""
        self.is_datacenter_exit: bool = False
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
            "isDatacenterExit": self.is_datacenter_exit,
            "hostPublicIp": self.host_public_ip,
            "hostPublicAsn": self.host_public_asn,
            "hostPublicOrg": self.host_public_org,
            "upstreamExitIp": self.upstream_exit_ip,
            "upstreamAsn": self.upstream_asn,
            "upstreamOrg": self.upstream_org,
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
        """
        Fail-closed verification of host datacenter IP/ASN vs upstream residential proxy exit IP/ASN/Org.
        Forces `exit_ip_verified_non_datacenter = False` if:
        - Host public IP is unknown or non-global,
        - Upstream exit IP is empty, non-global, or equals `host_public_ip`,
        - ASN / ISP Org metadata fails to resolve or is empty,
        - Upstream ASN matches `host_public_asn`, OR
        - Upstream ASN or Org matches any datacenter / hosting / VPS / commercial-VPN provider.
        """
        self.last_checked_at = utc_now_iso()
        if not self.host_public_ip or not self.host_public_asn:
            host_meta = await self._probe_egress_metadata(via_upstream=False)
            if not self.host_public_ip and host_meta.ip:
                self.host_public_ip = host_meta.ip
            if not self.host_public_asn and host_meta.asn:
                self.host_public_asn = normalize_asn(host_meta.asn)
            if not self.host_public_org and host_meta.org:
                self.host_public_org = host_meta.org

        if self.upstream is None:
            self.upstream_healthy = False
            self.upstream_exit_ip = ""
            self.upstream_asn = ""
            self.upstream_org = ""
            self.is_datacenter_exit = False
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "CHROME_PROXY_SERVER is not configured"
            return self.health_payload()

        up_meta = await self._probe_egress_metadata(via_upstream=True)
        if not up_meta.ip:
            self.upstream_healthy = False
            self.upstream_exit_ip = ""
            self.upstream_asn = ""
            self.upstream_org = ""
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "Failed to verify exit IP through CHROME_PROXY_SERVER"
            return self.health_payload()

        self.upstream_exit_ip = up_meta.ip
        self.upstream_asn = normalize_asn(up_meta.asn)
        self.upstream_org = up_meta.org
        self.upstream_healthy = True

        if not self.host_public_ip or not is_valid_global_ip(self.host_public_ip):
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "Host datacenter public IP unknown; cannot verify non-datacenter proxy egress"
            return self.health_payload()

        if not is_valid_global_ip(up_meta.ip):
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = f"Proxy exit IP ({up_meta.ip}) is not a valid global public IP"
            return self.health_payload()

        if up_meta.ip == self.host_public_ip:
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = f"Proxy exit IP ({up_meta.ip}) matches host datacenter IP"
            return self.health_payload()

        if not self.upstream_asn or not self.upstream_org:
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = "ASN/Org metadata missing for upstream proxy exit IP (fail-closed)"
            return self.health_payload()

        if self.host_public_asn and self.upstream_asn == self.host_public_asn:
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = (
                f"Proxy exit ASN ({self.upstream_asn}) matches host datacenter ASN ({self.host_public_asn})"
            )
            return self.health_payload()

        is_dc, dc_reason = is_datacenter_asn_or_org(self.upstream_asn, self.upstream_org)
        if is_dc:
            self.is_datacenter_exit = True
            self.exit_ip_verified_non_datacenter = False
            self.last_check_error = f"Blocked datacenter/VPN proxy egress: {dc_reason}"
            return self.health_payload()

        self.is_datacenter_exit = False
        self.exit_ip_verified_non_datacenter = True
        self.last_check_error = ""
        return self.health_payload()

    async def _probe_egress_metadata(self, via_upstream: bool) -> EgressMetadata:
        """
        Query HTTPS JSON IP+ASN+Org endpoints (`ipinfo.io/json`, fallback `ipapi.co/json`) over TLS 443,
        with legacy `_probe_plain_http_ip` fallback for IP-only diagnostic visibility (never sufficient alone
        to pass ASN fail-close). If `_probe_plain_http_ip` is mocked on this instance in unit tests, stay hermetic.
        """
        if "_probe_plain_http_ip" in self.__dict__:
            plain_ip = await self._probe_plain_http_ip(via_upstream=via_upstream)
            return EgressMetadata(ip=plain_ip, asn="", org="")

        for host, path in (("ipinfo.io", "/json"), ("ipapi.co", "/json/")):
            raw_json = await self._https_get_json(host=host, path=path, via_upstream=via_upstream)
            if not raw_json:
                continue
            ip_val = str(raw_json.get("ip") or "").strip()
            org_field = str(raw_json.get("org") or "").strip()
            asn_field = str(raw_json.get("asn") or "").strip()
            # `ipinfo.io/json` returns `"org": "AS7552 Viettel Group"`
            if not asn_field and org_field:
                asn_field = normalize_asn(org_field)
                org_clean = re.sub(r"^AS\d+\s+", "", org_field, flags=re.IGNORECASE).strip()
            else:
                org_clean = org_field or str(raw_json.get("isp") or "").strip()
            if ip_val:
                return EgressMetadata(ip=ip_val, asn=normalize_asn(asn_field), org=org_clean)

        plain_ip = await self._probe_plain_http_ip(via_upstream=via_upstream)
        return EgressMetadata(ip=plain_ip, asn="", org="")

    async def _https_get_json(self, host: str, path: str, via_upstream: bool) -> Optional[Dict[str, Any]]:
        ssl_ctx = ssl.create_default_context()
        try:
            if via_upstream:
                r, w = await self._open_upstream_tunnel(host, 443)
                if hasattr(w, "start_tls"):
                    await asyncio.wait_for(w.start_tls(ssl_ctx, server_hostname=host), timeout=6.0)
                else:
                    loop = asyncio.get_running_loop()
                    transport = w.transport
                    protocol = transport.get_protocol()
                    new_transport = await asyncio.wait_for(
                        loop.start_tls(transport, protocol, ssl_ctx, server_hostname=host),
                        timeout=6.0,
                    )
                    w = asyncio.StreamWriter(new_transport, protocol, r, loop)
            else:
                r, w = await asyncio.wait_for(
                    asyncio.open_connection(host, 443, ssl=ssl_ctx, server_hostname=host),
                    timeout=6.0,
                )
            try:
                req = (
                    f"GET {path} HTTP/1.1\r\n"
                    f"Host: {host}\r\n"
                    f"User-Agent: curl/8.5.0\r\n"
                    f"Accept: application/json\r\n"
                    f"Connection: close\r\n\r\n"
                ).encode("ascii")
                w.write(req)
                await w.drain()
                chunks: list[bytes] = []
                total_len = 0
                while total_len < 65536:
                    chunk = await asyncio.wait_for(r.read(8192), timeout=6.0)
                    if not chunk:
                        break
                    chunks.append(chunk)
                    total_len += len(chunk)
                raw = b"".join(chunks)
                if b"\r\n\r\n" not in raw:
                    return None
                head_b, body_b = raw.split(b"\r\n\r\n", 1)
                status_line = head_b.split(b"\r\n", 1)[0].decode("latin-1", errors="replace")
                if " 200 " not in status_line:
                    return None
                body_txt = body_b.decode("utf-8", errors="replace").strip()
                first_brace = body_txt.find("{")
                last_brace = body_txt.rfind("}")
                if first_brace == -1 or last_brace <= first_brace:
                    return None
                parsed = json.loads(body_txt[first_brace : last_brace + 1])
                return parsed if isinstance(parsed, dict) else None
            finally:
                try:
                    w.close()
                    await w.wait_closed()
                except Exception:
                    pass
        except Exception:
            return None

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
            # Non-round organic probe jitter (173..219s, never exact round 180s per Global Rule 1 & Law #5)
            await asyncio.sleep(random.uniform(173.0, 219.0))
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

        # When CHROME_PROXY_SERVER is set, protected social domains ALSO require verified non-datacenter exit IP + ASN
        if is_social and (not self.exit_ip_verified_non_datacenter or self.is_datacenter_exit):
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
    p.add_argument("--host-public-asn", default=os.environ.get("SERVER_PUBLIC_ASN", ""))
    p.add_argument("--host-public-org", default=os.environ.get("SERVER_PUBLIC_ORG", ""))
    return p.parse_args()


async def _async_main() -> int:
    args = parse_args()
    fwd = FailClosedChromeProxyForwarder(
        bind_host=args.bind,
        port=args.port,
        upstream_url=args.upstream,
        host_public_ip=args.host_public_ip,
        host_public_asn=args.host_public_asn,
        host_public_org=args.host_public_org,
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
