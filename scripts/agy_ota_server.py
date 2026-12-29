#!/usr/bin/env python3
"""Minimal HTTPS static server for over-the-air iPhone installs.

iOS only accepts an `itms-services` manifest from a publicly trusted HTTPS
origin, so this serves the pinned `.ipa`, its manifest and a one-button install
page using the real Let's Encrypt certificate Tailscale issues for this Mac's
tailnet name. The phone fetches straight from the Mac over WireGuard, so the
bytes never leave the tailnet and never cross a cloud hop.
"""

from __future__ import annotations

import functools
import http.server
import os
import ssl
import sys
from pathlib import Path

MIME = {
    ".ipa": "application/octet-stream",
    ".plist": "application/xml",
}


class Handler(http.server.SimpleHTTPRequestHandler):
    def guess_type(self, path):  # noqa: D102 - stdlib signature
        suffix = Path(str(path)).suffix.lower()
        if suffix in MIME:
            return MIME[suffix]
        return super().guess_type(path)

    def log_message(self, fmt, *args):  # noqa: D102 - stdlib signature
        sys.stderr.write("ota %s - %s\n" % (self.address_string(), fmt % args))


def main() -> int:
    directory = os.environ.get("AGY_OTA_DIR")
    cert = os.environ.get("AGY_OTA_CERT")
    key = os.environ.get("AGY_OTA_KEY")
    bind = os.environ.get("AGY_OTA_BIND", "0.0.0.0")
    port = int(os.environ.get("AGY_OTA_PORT", "8443"))

    if not directory or not Path(directory).is_dir():
        sys.stderr.write("AGY_OTA_DIR is missing or not a directory\n")
        return 2
    if not cert or not key or not Path(cert).is_file() or not Path(key).is_file():
        sys.stderr.write("AGY_OTA_CERT / AGY_OTA_KEY are missing\n")
        return 2

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert, keyfile=key)

    handler = functools.partial(Handler, directory=directory)
    httpd = http.server.ThreadingHTTPServer((bind, port), handler)
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    sys.stderr.write("ota serving %s on https://%s:%d/\n" % (directory, bind, port))
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
