import Foundation

/// Measurements of the native window the page has to leave room for.
struct WindowChrome: Sendable, Equatable {
    /// Height of the transparent title bar, in CSS pixels.
    var titlebarInset = 28
    /// Width taken by the traffic lights at the top left, in CSS pixels.
    var trafficLightInset = 76
    /// In full screen there is no title bar, so both insets collapse to zero.
    var isFullScreen = false
    var appVersion = "0.0.0"
}

/// JavaScript evaluated in the web app. Everything the page has to know about is listed in the README.
enum PageScript {
    /// `window.webkit.messageHandlers.<name>` in the page.
    static let messageHandlerName = "podDesktop"
    /// Prefix of the messages that carry a page failure for the log.
    static let errorPrefix = "page-error "

    /// A double-quoted JavaScript string literal for any text, safe to paste into a script.
    static func stringLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let array = String(data: data, encoding: .utf8), array.count >= 2
        else { return "\"\"" }
        // JSON allows these two line separators inside strings, JavaScript source did not always.
        return String(array.dropFirst().dropLast())
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Marks the document as running inside the desktop app and publishes the window insets.
    /// Safe to run again whenever the window changes.
    static func chrome(_ chrome: WindowChrome) -> String {
        let titlebar = chrome.isFullScreen ? 0 : chrome.titlebarInset
        let lights = chrome.isFullScreen ? 0 : chrome.trafficLightInset
        return """
        (function () {
          var root = document.documentElement;
          if (!root) { return; }
          root.classList.add('pod-desktop');
          root.classList.toggle('pod-fullscreen', \(chrome.isFullScreen ? "true" : "false"));
          root.style.setProperty('--titlebar-inset', '\(titlebar)px');
          root.style.setProperty('--traffic-light-inset', '\(lights)px');
        })();
        """
    }

    /// Injected at document start in the main frame.
    static func documentStart(_ chrome: WindowChrome) -> String {
        """
        \(PageScript.chrome(chrome))
        (function () {
          if (window.__podDesktop) { return; }
          window.__podDesktop = Object.freeze({ platform: 'macos', version: \(stringLiteral(chrome.appVersion)) });
          var handle = '[data-pod-drag], .drag-region';
          var blocked = 'a, button, input, textarea, select, summary, label, [role="button"], [contenteditable], [data-pod-no-drag], .no-drag';
          document.addEventListener('mousedown', function (event) {
            if (event.button !== 0 || event.ctrlKey) { return; }
            var target = event.target;
            if (!target || typeof target.closest !== 'function') { return; }
            if (!target.closest(handle) || target.closest(blocked)) { return; }
            var handlers = window.webkit && window.webkit.messageHandlers;
            var bridge = handlers && handlers.\(messageHandlerName);
            if (!bridge) { return; }
            event.preventDefault();
            bridge.postMessage(event.detail >= 2 ? 'zoom' : 'drag');
          }, true);

          // Page failures go to the app's log, so a blank window can be explained.
          var reported = 0;
          function report(kind, detail) {
            if (reported >= 20) { return; }
            reported += 1;
            var handlers = window.webkit && window.webkit.messageHandlers;
            var bridge = handlers && handlers.\(messageHandlerName);
            if (bridge) { bridge.postMessage('\(errorPrefix)' + kind + ': ' + String(detail).slice(0, 300)); }
          }
          window.addEventListener('error', function (event) {
            var target = event.target;
            if (target && target !== window && (target.src || target.href)) {
              report('load', (target.tagName || 'resource') + ' ' + String(target.src || target.href).split('#')[0]);
            } else {
              report('script', (event.message || 'error') + ' at ' + String(event.filename || '').split('#')[0] + ':' + (event.lineno || 0));
            }
          }, true);
          window.addEventListener('unhandledrejection', function (event) {
            var reason = event.reason;
            report('promise', reason && reason.message ? reason.message : reason);
          });
          document.addEventListener('securitypolicyviolation', function (event) {
            report('policy', event.violatedDirective + ' blocked ' + String(event.blockedURI || 'inline').split('#')[0]);
          });
        })();
        """
    }

    /// Asks the web app to show one session. Evaluates to true when the app took the request.
    static func selectSession(_ id: String) -> String {
        """
        (function (id) {
          var pod = window.__pod;
          if (pod && typeof pod.selectSession === 'function') { pod.selectSession(id); return true; }
          return false;
        })(\(stringLiteral(id)))
        """
    }

    /// Facts about the loaded page for one log line. Reads no secrets.
    static let diagnostics = """
    (function () {
      var root = document.documentElement;
      return {
        desktopClass: root.classList.contains('pod-desktop'),
        titlebarInset: root.style.getPropertyValue('--titlebar-inset'),
        secureContext: window.isSecureContext === true,
        clipboard: !!(navigator.clipboard && navigator.clipboard.writeText),
        sessionBridge: !!(window.__pod && typeof window.__pod.selectSession === 'function'),
        fragmentConsumed: location.hash.indexOf('token=') === -1
      };
    })()
    """
}
