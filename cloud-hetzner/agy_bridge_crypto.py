#!/usr/bin/env python3
"""
Cryptographic & Wire-Protocol Helpers for Antigravity Linux Cloud Bridge.

Provides byte-for-byte compatibility with `SharedRendezvousCrypto` (`SharedBridgeStore.swift`),
`RemoteTunnelManager` (`RemoteTunnelManager.swift`), and `WatchBridgeServer.computeETag`:
- HKDF-SHA256 (RFC 5869) symmetric key derivation (`AntigravityRendezvousSaltV1` / `AES256GCM-Beacon`)
- Deterministic HMAC-SHA256 `ntfy.sh` rendezvous topic (`agy-rv-<28-hex-chars>`)
- AES-256-GCM (`v1:<base64(nonce12 || ciphertext || tag16)>`) seal & open using `cryptography`
  when installed, with a NIST-verified pure-Python 3 stdlib AES-256-GCM fallback so the bridge
  runs out-of-the-box on any minimal Python 3.10+ environment with zero mandatory pip packages.
- 64-bit FNV-1a HTTP ETag computation matching `WatchBridgeServer.swift`.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import time
from typing import Any, Dict, Optional, Tuple

try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM as _NativeAESGCM  # type: ignore
except Exception:  # pragma: no cover - fallback exercised explicitly in tests
    _NativeAESGCM = None


RENDEZVOUS_SALT = b"AntigravityRendezvousSaltV1"
RENDEZVOUS_INFO = b"AES256GCM-Beacon"
RENDEZVOUS_TOPIC_KEY = b"AntigravityRendezvousTopicV1"


def generate_secure_token(num_bytes: int = 24) -> str:
    """Generate a 192-bit CSPRNG hex pairing token matching `RemoteTunnelManager.generateSecureToken`."""
    return secrets.token_hex(num_bytes)


def constant_time_equals(a: str, b: str) -> bool:
    if not a or not b:
        return False
    return secrets.compare_digest(a.encode("utf-8"), b.encode("utf-8"))


def compute_fnv1a_etag(data: bytes) -> str:
    """Compute the exact 64-bit FNV-1a ETag formatted identically to `WatchBridgeServer.computeETag`."""
    h = 14695981039346656037
    prime = 1099511628211
    mask = 0xFFFFFFFFFFFFFFFF
    for b in data:
        h ^= b
        h = (h * prime) & mask
    return f'"{h:016x}-{len(data):x}"'


def hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int = 32) -> bytes:
    """RFC 5869 HKDF-SHA256 matching Apple CryptoKit `HKDF<SHA256>.deriveKey`."""
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    okm = bytearray()
    t = b""
    counter = 1
    while len(okm) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha256).digest()
        okm.extend(t)
        counter += 1
    return bytes(okm[:length])


def derive_rendezvous_symmetric_key(auth_token: str) -> bytes:
    clean = auth_token.strip()
    if not clean:
        raise ValueError("auth_token must not be empty")
    return hkdf_sha256(clean.encode("utf-8"), RENDEZVOUS_SALT, RENDEZVOUS_INFO, 32)


def derive_ntfy_rendezvous_topic(auth_token: str) -> str:
    """Derive deterministic `agy-rv-<28hex>` ntfy topic matching `SharedRendezvousCrypto.deriveNtfyTopic`."""
    clean = auth_token.strip()
    mac = hmac.new(RENDEZVOUS_TOPIC_KEY, clean.encode("utf-8"), hashlib.sha256).digest()
    return "agy-rv-" + mac[:14].hex()


# ---------------------------------------------------------------------------
# Pure-Python AES-256-GCM (RFC 5116 / NIST SP 800-38D) Fallback
# Used only when `python3-cryptography` is not installed in the Python runtime.
# ---------------------------------------------------------------------------

_SBOX = (
    0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
    0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
    0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
    0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
    0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
    0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
    0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
    0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
    0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
    0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
    0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
    0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
    0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
    0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
    0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
    0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
)

_RCON = (0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36)


def _xtime(a: int) -> int:
    return ((a << 1) ^ 0x1B) & 0xFF if (a & 0x80) else (a << 1)


def _aes256_expand_key(key: bytes) -> list[list[int]]:
    if len(key) != 32:
        raise ValueError("AES-256 requires a 32-byte key")
    words: list[list[int]] = [list(key[i : i + 4]) for i in range(0, 32, 4)]
    for i in range(8, 60):
        temp = list(words[i - 1])
        if i % 8 == 0:
            temp = [_SBOX[temp[1]] ^ _RCON[i // 8], _SBOX[temp[2]], _SBOX[temp[3]], _SBOX[temp[0]]]
        elif i % 8 == 4:
            temp = [_SBOX[b] for b in temp]
        words.append([words[i - 8][j] ^ temp[j] for j in range(4)])
    round_keys: list[list[int]] = []
    for r in range(15):
        rk: list[int] = []
        for c in range(4):
            rk.extend(words[r * 4 + c])
        round_keys.append(rk)
    return round_keys


def _aes256_encrypt_block(block: bytes, round_keys: list[list[int]]) -> bytes:
    s = [block[i] ^ round_keys[0][i] for i in range(16)]
    for r in range(1, 14):
        # SubBytes + ShiftRows
        s = [
            _SBOX[s[0]],  _SBOX[s[5]],  _SBOX[s[10]], _SBOX[s[15]],
            _SBOX[s[4]],  _SBOX[s[9]],  _SBOX[s[14]], _SBOX[s[3]],
            _SBOX[s[8]],  _SBOX[s[13]], _SBOX[s[2]],  _SBOX[s[7]],
            _SBOX[s[12]], _SBOX[s[1]],  _SBOX[s[6]],  _SBOX[s[11]],
        ]
        # MixColumns + AddRoundKey
        rk = round_keys[r]
        for c in range(0, 16, 4):
            a0, a1, a2, a3 = s[c], s[c + 1], s[c + 2], s[c + 3]
            t = a0 ^ a1 ^ a2 ^ a3
            s[c] = a0 ^ t ^ _xtime(a0 ^ a1) ^ rk[c]
            s[c + 1] = a1 ^ t ^ _xtime(a1 ^ a2) ^ rk[c + 1]
            s[c + 2] = a2 ^ t ^ _xtime(a2 ^ a3) ^ rk[c + 2]
            s[c + 3] = a3 ^ t ^ _xtime(a3 ^ a0) ^ rk[c + 3]
    # Final round (no MixColumns)
    rk = round_keys[14]
    out = [
        _SBOX[s[0]] ^ rk[0],   _SBOX[s[5]] ^ rk[1],   _SBOX[s[10]] ^ rk[2],  _SBOX[s[15]] ^ rk[3],
        _SBOX[s[4]] ^ rk[4],   _SBOX[s[9]] ^ rk[5],   _SBOX[s[14]] ^ rk[6],  _SBOX[s[3]] ^ rk[7],
        _SBOX[s[8]] ^ rk[8],   _SBOX[s[13]] ^ rk[9],  _SBOX[s[2]] ^ rk[10],  _SBOX[s[7]] ^ rk[11],
        _SBOX[s[12]] ^ rk[12], _SBOX[s[1]] ^ rk[13],  _SBOX[s[6]] ^ rk[14],  _SBOX[s[11]] ^ rk[15],
    ]
    return bytes(out)


def _ghash_mul(x: int, y: int) -> int:
    z = 0
    v = y
    for i in range(127, -1, -1):
        if (x >> i) & 1:
            z ^= v
        if v & 1:
            v = (v >> 1) ^ 0xE1000000000000000000000000000000
        else:
            v >>= 1
    return z


def _ghash(h_int: int, aad: bytes, ciphertext: bytes) -> bytes:
    y = 0

    def _feed(buf: bytes) -> None:
        nonlocal y
        rem = len(buf) % 16
        padded = buf + (b"\x00" * ((16 - rem) % 16))
        for off in range(0, len(padded), 16):
            blk = int.from_bytes(padded[off : off + 16], "big")
            y = _ghash_mul(y ^ blk, h_int)

    _feed(aad)
    _feed(ciphertext)
    lengths_block = ((len(aad) * 8) << 64) | (len(ciphertext) * 8)
    y = _ghash_mul(y ^ lengths_block, h_int)
    return y.to_bytes(16, "big")


def _aes256_gctr(round_keys: list[list[int]], icb: bytes, data: bytes) -> bytes:
    if not data:
        return b""
    out = bytearray(len(data))
    prefix = icb[:12]
    ctr = int.from_bytes(icb[12:16], "big")
    for off in range(0, len(data), 16):
        cb = prefix + (ctr & 0xFFFFFFFF).to_bytes(4, "big")
        ctr = (ctr + 1) & 0xFFFFFFFF
        ks = _aes256_encrypt_block(cb, round_keys)
        chunk = data[off : off + 16]
        for i, b in enumerate(chunk):
            out[off + i] = b ^ ks[i]
    return bytes(out)


def aes256_gcm_seal_pure(key: bytes, nonce: bytes, plaintext: bytes, aad: bytes = b"") -> bytes:
    """Pure-Python AES-256-GCM returning `ciphertext || tag16`."""
    if len(nonce) != 12:
        raise ValueError("AES-GCM requires a 12-byte nonce")
    rks = _aes256_expand_key(key)
    h_int = int.from_bytes(_aes256_encrypt_block(b"\x00" * 16, rks), "big")
    j0 = nonce + b"\x00\x00\x00\x01"
    icb = nonce + b"\x00\x00\x00\x02"
    ciphertext = _aes256_gctr(rks, icb, plaintext)
    s = _ghash(h_int, aad, ciphertext)
    tag = _aes256_gctr(rks, j0, s)
    return ciphertext + tag


def aes256_gcm_open_pure(key: bytes, nonce: bytes, ciphertext_and_tag: bytes, aad: bytes = b"") -> bytes:
    """Pure-Python AES-256-GCM authenticated decryption."""
    if len(nonce) != 12 or len(ciphertext_and_tag) < 16:
        raise ValueError("Invalid AES-GCM input lengths")
    ciphertext = ciphertext_and_tag[:-16]
    tag = ciphertext_and_tag[-16:]
    rks = _aes256_expand_key(key)
    h_int = int.from_bytes(_aes256_encrypt_block(b"\x00" * 16, rks), "big")
    j0 = nonce + b"\x00\x00\x00\x01"
    s = _ghash(h_int, aad, ciphertext)
    expected_tag = _aes256_gctr(rks, j0, s)
    if not secrets.compare_digest(tag, expected_tag):
        raise ValueError("AES-GCM authentication tag mismatch")
    icb = nonce + b"\x00\x00\x00\x02"
    return _aes256_gctr(rks, icb, ciphertext)


def aes256_gcm_seal(key: bytes, plaintext: bytes, nonce: Optional[bytes] = None, aad: bytes = b"") -> bytes:
    """Return CryptoKit-compatible combined representation: `nonce12 || ciphertext || tag16`."""
    iv = nonce if nonce is not None else os.urandom(12)
    if len(iv) != 12:
        raise ValueError("Nonce must be 12 bytes")
    if _NativeAESGCM is not None:
        ct_and_tag = _NativeAESGCM(key).encrypt(iv, plaintext, aad or None)
    else:
        ct_and_tag = aes256_gcm_seal_pure(key, iv, plaintext, aad)
    return iv + ct_and_tag


def aes256_gcm_open(key: bytes, combined: bytes, aad: bytes = b"") -> bytes:
    """Open CryptoKit-compatible combined representation: `nonce12 || ciphertext || tag16`."""
    if len(combined) < 28:
        raise ValueError("Combined AES-GCM payload too short")
    iv = combined[:12]
    ct_and_tag = combined[12:]
    if _NativeAESGCM is not None:
        return _NativeAESGCM(key).decrypt(iv, ct_and_tag, aad or None)
    return aes256_gcm_open_pure(key, iv, ct_and_tag, aad)


def encrypt_rendezvous_beacon_envelope(
    url: str,
    lan: str,
    host: str,
    auth_token: str,
    ts: Optional[float] = None,
    role: Optional[str] = "cloud",
) -> str:
    """
    Create the JSON beacon envelope consumed by `SharedRendezvousResolver` on iOS/watchOS:
    `{"v": 1, "enc": "v1:<base64(nonce12 || ciphertext || tag16)>", "updatedAt": <epoch_sec>}`
    """
    now = float(ts if ts is not None else time.time())
    beacon_payload: Dict[str, Any] = {
        "v": 1,
        "url": url.strip(),
        "lan": lan.strip(),
        "host": host.strip(),
        "ts": now,
    }
    if role:
        beacon_payload["role"] = role.strip()
    plain = json.dumps(beacon_payload, separators=(",", ":")).encode("utf-8")
    key = derive_rendezvous_symmetric_key(auth_token)
    combined = aes256_gcm_seal(key, plain)
    enc_str = "v1:" + base64.b64encode(combined).decode("ascii")
    return json.dumps({"v": 1, "enc": enc_str, "updatedAt": int(now)}, separators=(",", ":"))


def decrypt_rendezvous_beacon_envelope(raw_text: str, auth_token: str) -> Optional[Dict[str, Any]]:
    """Decrypt a `v1:...` string or JSON `{"enc": "v1:..."}` envelope matching iOS `decryptBeacon`."""
    trimmed = (raw_text or "").strip()
    clean_token = (auth_token or "").strip()
    if not trimmed or not clean_token:
        return None

    enc_str = ""
    if trimmed.startswith("v1:"):
        enc_str = trimmed
    else:
        try:
            obj = json.loads(trimmed)
            if isinstance(obj, dict) and isinstance(obj.get("enc"), str) and obj["enc"].startswith("v1:"):
                enc_str = obj["enc"]
        except Exception:
            return None
    if not enc_str:
        return None

    try:
        combined = base64.b64decode(enc_str[3:])
        key = derive_rendezvous_symmetric_key(clean_token)
        plain = aes256_gcm_open(key, combined)
        decoded = json.loads(plain.decode("utf-8"))
        if isinstance(decoded, dict) and decoded.get("url"):
            return decoded
    except Exception:
        return None
    return None


def build_pairing_uri(
    public_url: str,
    auth_token: str,
    host_name: str,
    lan_endpoint: str = "127.0.0.1:17389",
    gist_id: str = "",
) -> str:
    """Build the `antigravity-remote://pair?...` deep-link URI for iOS one-tap pairing."""
    from urllib.parse import urlencode

    params: list[Tuple[str, str]] = []
    if public_url.strip():
        params.append(("url", public_url.strip()))
    if lan_endpoint.strip():
        params.append(("lan", lan_endpoint.strip()))
    params.append(("token", auth_token.strip()))
    if gist_id.strip():
        params.append(("gist", gist_id.strip()))
    params.append(("name", host_name.strip() or "Hetzner Cloud"))
    return "antigravity-remote://pair?" + urlencode(params)
