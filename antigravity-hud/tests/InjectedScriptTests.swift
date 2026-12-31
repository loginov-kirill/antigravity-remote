import Foundation
import JavaScriptCore

/// Scripts and pages the HUD hands to a browser it does not control: Google Antigravity's window
/// (`DesktopLabelScript`) and any phone that opens the pairing link (`PairingPage`).
enum InjectedScriptTests {
    static func run() {
        labelScripts()
        pairingPage()
    }

    private static func labelScripts() {
        TestRunner.group("Desktop label scripts (section 60)")
        let install = DesktopLabelScript.install(bridgePort: 17389)
        let reconcile = DesktopLabelScript.reconcile(
            colors: ["a\"b": "red"], updatedAtMs: ["a\"b": 5], clearPendingChatId: "it's"
        )
        let scripts = [
            "style": DesktopLabelScript.installStyle,
            "install": install,
            "reconcile": reconcile,
            "legacy cleanup": DesktopLabelScript.removeLegacyPatches,
            "pairing page": PairingPage.pairingScript
        ]
        for (name, source) in scripts.sorted(by: { $0.key < $1.key }) {
            TestRunner.equal("\(name) script parses", syntaxError(source), nil)
        }

        // The page is never told to reload itself, and the marker is stored before `reload` is
        // answered, so a window that stays patched cannot be reloaded forever.
        let all = scripts.values.joined()
        TestRunner.check("no script reloads the window", !all.contains("location.reload"))
        let first = legacyCleanup(patched: true, draft: "")
        TestRunner.equal("a patched window is reloaded once", first.answers, ["reload", "clean"])
        TestRunner.equal("an unsent draft holds the reload back", legacyCleanup(patched: true, draft: "hi").answers, ["busy", "busy"])
        TestRunner.equal("a half-typed answer holds the reload back",
                         legacyCleanup(patched: true, draft: "", answer: "hi").answers, ["busy", "busy"])
        let clean = legacyCleanup(patched: false, draft: "")
        TestRunner.equal("a stock window is left alone", clean.answers, ["clean", "clean"])
        TestRunner.equal("only queued label edits stay in localStorage", clean.keys, "__agy_hud_pending_color_ops__,other")

        TestRunner.equal(
            "a newer edit made in the window beats the HUD's value",
            reconciled(colors: ["c": "red"], updatedAt: ["c": 10], pendingTs: 20), "blue|1"
        )
        TestRunner.equal(
            "an older edit loses and leaves the queue",
            reconciled(colors: ["c": "red"], updatedAt: ["c": 30], pendingTs: 20), "red|0"
        )
    }

    private static func pairingPage() {
        TestRunner.group("Pairing page (section 60)")
        let remote = PairingPage.html(for: .remote)
        TestRunner.check("a remote visitor gets no Pod address", !remote.contains("7717") && !remote.contains("127.0.0.1"))
        TestRunner.check("a remote visitor gets the app button", remote.contains("Open in the iPhone app"))
        let mac = PairingPage.html(for: .thisMac(podURL: PairingPage.localPodURL))
        TestRunner.check("a browser on this Mac gets the Pod link", mac.contains("href=\"http://127.0.0.1:7717\""))
        TestRunner.check("no Pod link while Pod is down", !PairingPage.html(for: .thisMac(podURL: nil)).contains("7717"))
    }

    // MARK: - JavaScriptCore helpers

    private static func syntaxError(_ source: String) -> String? {
        let context = JSContext()!
        context.setObject(source, forKeyedSubscript: "source" as NSString)
        context.evaluateScript("new Function(source)")
        return context.exception?.toString()
    }

    /// Just enough of a page for the storage and state logic. The drawing code needs a real browser.
    private static func page() -> JSContext {
        let context = JSContext()!
        context.evaluateScript("""
        var window = this;
        function storage(items) {
          return {
            items,
            getItem: k => k in items ? items[k] : null,
            setItem: (k, v) => { items[k] = String(v); },
            removeItem: k => { delete items[k]; }
          };
        }
        var sessionStorage = storage({});
        var localStorage = storage({ other: '1' });
        var setTimeout = () => 0;
        """)
        return context
    }

    private static func legacyCleanup(patched: Bool, draft: String, answer: String = "") -> (answers: [String], keys: String) {
        let context = page()
        context.setObject(draft, forKeyedSubscript: "draft" as NSString)
        context.setObject(answer, forKeyedSubscript: "answer" as NSString)
        context.evaluateScript("""
        window.__AGY_HUD_SIDEBAR_PATCHED__ = \(patched) || undefined;
        for (const key of ['max_convos', 'compact_sidebar', 'inline_see_all', 'group_automations', 'auto_projects',
          'project_mtimes', 'project_default_models', 'chat_colors', 'pending_color_ops']) {
          localStorage.setItem('__agy_hud_' + key + '__', '{}');
        }
        var document = { querySelectorAll: (selector) => selector.includes('ask-question-writein')
          ? [{ matches: () => true, value: answer }]
          : [{ innerText: draft, querySelector: () => null }] };
        """)
        let answers = (0..<2).map { _ in context.evaluateScript(DesktopLabelScript.removeLegacyPatches)!.toString()! }
        return (answers, context.evaluateScript("Object.keys(localStorage.items).sort().join()")!.toString())
    }

    /// `<resulting colour>|<edits still queued>` for one chat whose window edit was "blue".
    private static func reconciled(colors: [String: String], updatedAt: [String: Double], pendingTs: Int) -> String {
        let context = page()
        context.evaluateScript("""
        localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify({ c: { c: 'blue', ts: \(pendingTs) } }));
        var state = \(DesktopLabelScript.reconcile(colors: colors, updatedAtMs: updatedAt));
        """)
        return context.evaluateScript("window.__AGY_HUD_CHAT_COLORS__.c + '|' + Object.keys(state.pending).length")!.toString()
    }
}
