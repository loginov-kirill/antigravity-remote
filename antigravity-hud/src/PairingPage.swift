import Foundation

/// The one page the bridge serves at `GET /`: what a phone camera opens from the pairing QR code.
///
/// It is served without authentication and may sit behind a public tunnel, so the HTML holds no
/// token and no LAN or tailnet address. The pairing token is read from the page's own `?token=`,
/// which only somebody who scanned the QR code has. Pod gives a full shell, so its address is
/// shown only to a browser on this Mac, and Pod itself is never proxied through the bridge.
enum PairingPage {
    enum Visitor: Equatable {
        case remote
        /// `podURL` is nil when Pod did not answer.
        case thisMac(podURL: String?)
    }

    static let localPodURL = "http://127.0.0.1:7717"

    static func html(for visitor: Visitor) -> String {
        let main: String
        switch visitor {
        case .remote:
            main = """
            <p id="hint">This link has no pairing key. On your Mac, open \(ProductName.notchApp), choose Connect iPhone / QR Code, and scan the code again.</p>
            <a id="open" class="button" hidden>Open in the iPhone app</a>
            <p class="small" id="missing" hidden>Nothing happens? Install \(ProductName.display) on this phone first, then tap again.</p>
            <p class="small">Looking for the cockpit? Open \(ProductName.display) on your Mac and pair this phone from there.</p>
            <script>\(pairingScript)</script>
            """
        case .thisMac(let podURL?):
            main = """
            <p>The cockpit on this Mac is \(ProductName.display).</p>
            <a class="button" href="\(podURL)">Open \(ProductName.display)</a>
            <p class="small">To pair a phone, choose Connect iPhone / QR Code in the \(ProductName.notchApp) menu.</p>
            """
        case .thisMac(nil):
            main = """
            <p>The cockpit on this Mac is \(ProductName.display), and it is not running. Start it and reload this page.</p>
            <p class="small">To pair a phone, choose Connect iPhone / QR Code in the \(ProductName.notchApp) menu.</p>
            """
        }
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="referrer" content="no-referrer">
        <meta name="robots" content="noindex">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'">
        <title>\(ProductName.display)</title>
        <style>
          *{box-sizing:border-box}
          [hidden]{display:none!important}
          body{margin:0;min-height:100vh;min-height:100dvh;display:flex;align-items:center;justify-content:center;padding:24px;background:#0b0c10;color:#f3f5f9;font:16px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif}
          main{width:100%;max-width:360px}
          h1{margin:0 0 8px;font-size:24px;letter-spacing:-.3px}
          p{margin:0 0 20px}
          .button{display:block;padding:14px 18px;border-radius:14px;background:#38bdf8;color:#04131e;font-weight:650;text-align:center;text-decoration:none;margin-bottom:20px}
          .button:focus-visible{outline:3px solid #f3f5f9;outline-offset:3px}
          .small{color:#a3abbc;font-size:14px;margin-bottom:12px}
        </style>
        </head>
        <body>
        <main>
        <h1>\(ProductName.display)</h1>
        \(main)
        </main>
        </body>
        </html>
        """
    }

    /// Builds the same `antigravity-remote://pair` link the in-app QR code carries. The full link
    /// comes from `/api/pairing-link` with the visitor's token. If that request fails, the address
    /// the page was opened from is enough for the app to connect.
    static let pairingScript = """
    (() => {
      try { localStorage.removeItem('agy_token'); } catch (e) {}
      const token = new URLSearchParams(location.search).get('token');
      if (!token) return;
      try { history.replaceState(null, '', location.pathname); } catch (e) {}
      const hint = document.getElementById('hint');
      const open = document.getElementById('open');
      const missing = document.getElementById('missing');
      const address = location.protocol === 'https:'
        ? 'url=' + encodeURIComponent(location.origin)
        : 'lan=' + encodeURIComponent(location.host);
      const expired = hint.textContent;
      hint.textContent = 'Connect this iPhone to your Mac.';
      open.href = 'antigravity-remote://pair?' + address + '&token=' + encodeURIComponent(token);
      open.hidden = missing.hidden = false;
      fetch('/api/pairing-link', { headers: { Authorization: 'Bearer ' + token } }).then(r => {
        if (r.status === 401) {
          hint.textContent = expired.replace('has no pairing key', 'is out of date');
          open.hidden = missing.hidden = true;
          return null;
        }
        return r.ok ? r.json() : null;
      }).then(d => {
        if (d && typeof d.link === 'string' && d.link.startsWith('antigravity-remote://pair?')) open.href = d.link;
      }).catch(() => {});
    })();
    """
}
