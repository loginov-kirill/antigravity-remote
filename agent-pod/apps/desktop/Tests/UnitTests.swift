import Foundation

// Tests for the logic that needs neither a window nor a daemon.

private let sampleToken = String(repeating: "0a1b2c3d", count: 8)

private let home = URL(fileURLWithPath: "/opt/example-home", isDirectory: true)

private func resolve(_ arguments: [String] = [], _ environment: [String: String] = [:], bundled: String? = nil) throws -> (config: PodConfig, options: LaunchOptions) {
    try PodConfig.resolve(arguments: arguments, environment: environment, bundledRepoRoot: bundled, homeDirectory: home)
}

private func session(_ id: String, _ phase: SessionPhase, project: String = "p1", title: String = "Fix login", updatedAt: Double = 0, archived: Bool = false, answer: String? = nil, error: String? = nil, activity: String? = nil) -> PodSession {
    PodSession(id: id, projectId: project, title: title, phase: phase, lastAnswerPreview: answer, lastError: error, activity: activity, archived: archived, updatedAt: updatedAt)
}

private func snapshot(_ sessions: [PodSession], requests: [PodRequest] = []) -> Snapshot {
    Snapshot(sessions: sessions, projects: [PodProject(id: "p1", name: "website"), PodProject(id: "p2", name: "api")], requests: requests)
}

/// The plist cannot use `ProductName`, so it repeats the word.
@MainActor
private func testProductName() throws {
    Check.section("product name")
    let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Info.template.plist")
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: template), format: nil) as? [String: Any]
    for key in ["CFBundleDisplayName", "CFBundleName"] {
        Check.equal(plist?[key] as? String, ProductName.display, "\(key) in Info.template.plist")
    }
    let makefile = try String(contentsOf: template.deletingLastPathComponent().appendingPathComponent("Makefile"), encoding: .utf8)
    Check.equal(makefile.contains("\nBUNDLE_NAME := \(ProductName.display)\n"), true, "BUNDLE_NAME in the Makefile")
}

@MainActor
func runUnitTests(scratch: Scratch) throws {
    try testProductName()
    try testConfig()
    try testToken(scratch: scratch)
    try testModels()
    testTracker()
    testHud()
    testNotificationText()
    testNavigationPolicy()
    testDeepLink()
    testPairingLinks()
    testPageScript()
    testLogTail()
    try testLaunchPlan(scratch: scratch)
    testFailureText()
}

@MainActor
private func testConfig() throws {
    Check.section("config")
    let defaults = try resolve(bundled: PodConfig.repoRootPlaceholder)
    Check.equal(defaults.config.port, 7717, "default port")
    Check.equal(defaults.config.dataDirectory.path, "/opt/example-home/.agent-pod", "default data folder")
    Check.that(defaults.config.repoRoot == nil, "the plist placeholder is not a repository")
    Check.equal(defaults.config.origin.absoluteString, "http://127.0.0.1:7717", "origin")
    Check.equal(defaults.config.apiURL("ping").absoluteString, "http://127.0.0.1:7717/api/ping", "api address")
    Check.equal(defaults.config.tokenFile.path, "/opt/example-home/.agent-pod/token.json", "token file")
    Check.equal(defaults.options, LaunchOptions(), "no flags by default")

    let fromEnvironment = try resolve([], ["POD_PORT": "7811", "POD_HOME": "/tmp/pod-home", "POD_REPO": "/tmp/pod-repo"], bundled: "/bundled/repo")
    Check.equal(fromEnvironment.config.port, 7811, "POD_PORT")
    Check.equal(fromEnvironment.config.dataDirectory.path, "/tmp/pod-home", "POD_HOME")
    Check.equal(fromEnvironment.config.repoRoot?.path, "/tmp/pod-repo", "POD_REPO wins over the bundle")

    let fromBundle = try resolve(bundled: "/bundled/repo")
    Check.equal(fromBundle.config.repoRoot?.path, "/bundled/repo", "bundled repository")

    let fromArguments = try resolve(
        ["--port", "7900", "--home", "/tmp/other", "--repo", "/tmp/repo2", "--hidden", "--self-test", "--spawn", "-NSDocumentRevisionsDebugMode", "YES"],
        ["POD_PORT": "7811", "POD_HOME": "/tmp/pod-home"]
    )
    Check.equal(fromArguments.config.port, 7900, "--port wins over POD_PORT")
    Check.equal(fromArguments.config.dataDirectory.path, "/tmp/other", "--home wins over POD_HOME")
    Check.equal(fromArguments.config.repoRoot?.path, "/tmp/repo2", "--repo")
    Check.that(fromArguments.options.startHidden && fromArguments.options.selfTest && fromArguments.options.spawnDaemon, "flags")

    Check.throwsError(ConfigError.invalidPort("70000"), "port out of range") { try resolve([], ["POD_PORT": "70000"]) }
    Check.throwsError(ConfigError.invalidPort("abc"), "port that is not a number") { try resolve(["--port", "abc"]) }
    Check.throwsError(ConfigError.missingValue("--home"), "flag without a value") { try resolve(["--home"]) }

    let paired = defaults.config.pairedURL(token: Secret(sampleToken))
    Check.equal(paired.absoluteString, "http://127.0.0.1:7717/#token=\(sampleToken)", "paired address")
}

@MainActor
private func testToken(scratch: Scratch) throws {
    Check.section("token")
    let folder = try scratch.folder("token")
    let file = folder.appendingPathComponent("token.json")

    Check.throwsError(TokenError.missing, "missing file") { try TokenStore.read(from: file) }

    try Data("{\"token\":\"\(sampleToken)\",\"rotatedAt\":1}".utf8).write(to: file)
    Check.equal(try TokenStore.read(from: file).value, sampleToken, "valid token")

    try Data("not json".utf8).write(to: file)
    Check.throwsError(TokenError.malformed, "not JSON") { try TokenStore.read(from: file) }

    try Data("{\"token\":\"abc123\"}".utf8).write(to: file)
    Check.throwsError(TokenError.malformed, "too short") { try TokenStore.read(from: file) }

    try Data("{\"token\":\"\(sampleToken.uppercased())\"}".utf8).write(to: file)
    Check.throwsError(TokenError.malformed, "uppercase is not what the daemon writes") { try TokenStore.read(from: file) }

    try Data("{\"token\":\"\(String(sampleToken.dropLast()))/\"}".utf8).write(to: file)
    Check.throwsError(TokenError.malformed, "characters that are not hex") { try TokenStore.read(from: file) }

    let secret = Secret(sampleToken)
    var dumped = ""
    dump(secret, to: &dumped)
    for text in ["\(secret)", String(describing: secret), String(reflecting: secret), dumped, "\([secret])", "\(Optional(secret) as Any)"] {
        Check.that(!text.contains(sampleToken), "a secret never prints its value")
    }

    Check.equal(Redactor.redact("open http://127.0.0.1:7717/#token=\(sampleToken) now"), "open http://127.0.0.1:7717/#token=<redacted> now", "tokens are removed from text")
    Check.equal(Redactor.redact("commit deadbeef in cafe"), "commit deadbeef in cafe", "short hex words stay")
    Check.equal(Redactor.redact(sampleToken), "<redacted>", "a bare token")
}

@MainActor
private func testModels() throws {
    Check.section("models")
    let json = """
    {
      "host": { "name": "mac", "platform": "darwin" },
      "settings": { "theme": "dark", "desktopNotifications": true, "notifyOn": { "waiting": true, "completed": false, "error": true } },
      "projects": [ { "id": "p1", "name": "website", "path": "/somewhere", "isGitRepo": true } ],
      "workspaces": [],
      "sessions": [
        { "id": "s1", "projectId": "p1", "workspaceId": "w1", "title": "Fix login", "phase": "waiting", "pendingRequestCount": 1,
          "lastAnswerPreview": null, "lastError": null, "activity": "Waiting for approval", "archived": false, "updatedAt": 1700000000000,
          "usage": { "inputTokens": 1 }, "queue": [] },
        { "id": "s2", "projectId": "p1", "title": "Later phase", "phase": "hibernating" },
        { "id": "s3", "projectId": "p1", "title": "Done", "phase": "completed", "lastAnswerPreview": "All tests pass." }
      ],
      "requests": [
        { "kind": "permission", "id": "r1", "sessionId": "s1", "createdAt": 1, "toolName": "Bash", "summary": "Run npm test", "input": { "command": "npm test" }, "suggestions": [] },
        { "kind": "something-new", "id": "r2", "sessionId": "s3" }
      ],
      "automations": [], "terminals": [], "account": null, "eventSeq": 12
    }
    """
    let decoded = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    Check.equal(decoded.sessions.count, 3, "sessions")
    Check.equal(decoded.sessions[0].phase, .waiting, "phase")
    Check.equal(decoded.sessions[0].pendingRequestCount, 1, "pending requests")
    Check.equal(decoded.sessions[1].phase, .idle, "an unknown phase is treated as idle")
    Check.equal(decoded.sessions[2].lastAnswerPreview, "All tests pass.", "answer preview")
    Check.equal(decoded.projects, [PodProject(id: "p1", name: "website")], "projects")
    Check.equal(decoded.requests.count, 2, "requests")
    Check.equal(decoded.requests[0].preview, "Run npm test", "permission preview")
    Check.that(decoded.requests[1].preview == nil, "an unknown request kind has no preview")
    Check.equal(decoded.settings.notifyOn.completed, false, "settings are read")

    let minimal = try JSONDecoder().decode(Snapshot.self, from: Data("{\"sessions\":[],\"requests\":\"broken\"}".utf8))
    Check.equal(minimal, Snapshot(), "missing and broken optional parts fall back to defaults")
    Check.that((try? JSONDecoder().decode(Snapshot.self, from: Data("{}".utf8))) == nil, "a snapshot without sessions is not a snapshot")

    Check.equal(PodRequest(sessionId: "s", kind: "question", questions: [.init(question: "Which  branch?\n")]).preview, "Which branch?", "question preview")
    Check.equal(PodRequest(sessionId: "s", kind: "plan").preview, "A plan is ready for review", "plan preview")
    Check.equal(PodRequest(sessionId: "s", kind: "permission", toolName: "Bash").preview, "Permission needed for Bash", "permission without a summary")

    Check.equal(TextShaper.shorten("  a\n\n b   c ", limit: 20), "a b c", "whitespace is collapsed")
    Check.equal(TextShaper.shorten(String(repeating: "x", count: 50), limit: 10), "xxxxxxx...", "long text is cut")
    Check.that(TextShaper.shorten("   ", limit: 10) == nil, "empty text is nil")

    let ping = try JSONDecoder().decode(PingResponse.self, from: Data("{\"ok\":true,\"name\":\"agent-pod\",\"podVersion\":\"0.1.0\",\"protocolVersion\":1,\"requiresAuth\":true,\"hostName\":\"mac\"}".utf8))
    Check.equal(ping, PingResponse(ok: true, name: "agent-pod", podVersion: "0.1.0", protocolVersion: 1), "ping")
}

@MainActor
private func testTracker() {
    Check.section("session tracker")
    var tracker = SessionTracker()

    // Whatever is there at launch only sets the baseline.
    let first = tracker.ingest(snapshot([session("a", .waiting), session("b", .running), session("c", .completed), session("d", .error), session("e", .idle)]))
    Check.equal(first, TrackerUpdate(), "nothing is reported for sessions seen at launch")

    let request = PodRequest(sessionId: "b", kind: "permission", summary: "Run npm test")
    let second = tracker.ingest(snapshot(
        [session("a", .running), session("b", .waiting), session("c", .completed), session("d", .error), session("e", .running)],
        requests: [request]
    ))
    Check.equal(second.events.map(\.sessionId), ["b"], "running to waiting is reported")
    Check.equal(second.events.first?.kind, .waiting, "kind")
    Check.equal(second.events.first?.preview, "Run npm test", "preview comes from the pending request")
    Check.equal(second.events.first?.projectName, "website", "project name")
    Check.equal(second.cleared, ["a"], "a session that left waiting is cleared")

    let third = tracker.ingest(snapshot([
        session("a", .completed, answer: "Done, 3 files changed."), session("b", .completed), session("c", .idle),
        session("d", .error), session("e", .error, error: "Rate limit reached"), session("f", .completed), session("g", .waiting, archived: true),
    ]))
    let kinds = Dictionary(uniqueKeysWithValues: third.events.map { ($0.sessionId, $0.kind) })
    Check.equal(kinds["a"], .finished, "running to completed")
    Check.equal(kinds["b"], .finished, "waiting to completed, the running step was missed between polls")
    Check.that(kinds["c"] == nil, "completed to idle is silent")
    Check.that(kinds["d"] == nil, "a session that stays failed is not reported again")
    Check.equal(kinds["e"], .failed, "running to error")
    Check.equal(kinds["f"], .finished, "a new session that already finished")
    Check.that(kinds["g"] == nil, "archived sessions are silent")
    Check.equal(third.events.first(where: { $0.sessionId == "a" })?.preview, "Done, 3 files changed.", "answer preview")
    Check.equal(third.events.first(where: { $0.sessionId == "e" })?.preview, "Rate limit reached", "error preview")
    Check.equal(third.cleared, ["c"], "only stale notifications are cleared")

    let fourth = tracker.ingest(snapshot([session("a", .completed), session("c", .completed), session("h", .idle)]))
    Check.that(fourth.events.isEmpty, "idle to completed without a visible turn is silent, and so is a new idle session")
    Check.equal(Set(fourth.cleared), ["b", "d", "e", "f", "g"], "removed sessions are cleared")

    Check.equal(SessionTracker.transition(from: .idle, to: .waiting, known: true), .waiting, "idle to waiting")
    Check.equal(SessionTracker.transition(from: nil, to: .waiting, known: false), .waiting, "new and waiting")
    Check.equal(SessionTracker.transition(from: nil, to: .error, known: false), .failed, "new and failed")
    Check.that(SessionTracker.transition(from: .waiting, to: .waiting, known: true) == nil, "still waiting")
    Check.that(SessionTracker.transition(from: .completed, to: .running, known: true) == nil, "running is not an event")

    let summary = SessionTracker.summarize(snapshot([
        session("w1", .waiting, title: "Older", updatedAt: 10),
        session("w2", .waiting, project: "p2", title: "Newer", updatedAt: 20),
        session("r1", .running, activity: "Reading src/app.ts"), session("r2", .running),
        session("x1", .error, error: "Boom"),
        session("c1", .completed, answer: "Shipped"),
        session("i1", .idle),
        session("z1", .waiting, archived: true),
        session("u1", .completed, project: "gone", title: "   "),
    ]))
    Check.equal(summary.waiting.map(\.id), ["w2", "w1"], "waiting, most recent first, archived left out")
    Check.equal(summary.waiting.first?.projectName, "api", "project of a row")
    Check.equal(summary.failed.map(\.detail), ["Boom"], "failed rows carry the error")
    Check.equal(summary.finished.map(\.id), ["c1", "u1"], "finished rows")
    Check.equal(summary.finished.last?.title, "Untitled session", "a blank title gets a placeholder")
    Check.equal(summary.finished.last?.projectName, "", "an unknown project has no name")
    Check.equal(summary.runningCount, 2, "running count")
    Check.equal(summary.running.map(\.detail), ["Reading src/app.ts", nil], "running rows carry what the agent is doing")
    Check.that(!summary.isEmpty && AttentionSummary().isEmpty, "isEmpty")
    Check.that(!summary.isQuiet && AttentionSummary().isQuiet, "isQuiet")
    Check.equal(summary.rows(.waiting).map(\.id), ["w2", "w1"], "rows by status")
    Check.equal(summary.count(.finished), 2, "count by status")
}

/// A notched 14 inch MacBook, with the Dock at the bottom.
private let laptop = HudScreen(
    frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
    visibleTop: 944,
    visibleBottom: 76,
    notchLeft: 646,
    notchRight: 866
)

/// An external display with a 24pt menu bar and no Dock.
private let display = HudScreen(
    frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
    visibleTop: 1056,
    visibleBottom: 0
)

/// A settings store that keeps everything in memory, so the tests touch no real preferences.
private final class MemoryStore: HudStore {
    private var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }

    func set(_ value: Any?, forKey key: String) {
        if let value {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
    }
}

@MainActor
private func testHud() {
    Check.section("status widget")

    // In the menu bar the strip sits inside the band, not above or below it.
    let laptopStrip = HudPlacement.stripFrame(width: 120, centerX: HudPlacement.defaultCenterX(width: 120, edge: .menuBar, on: laptop), edge: .menuBar, on: laptop)
    Check.equal(laptopStrip, CGRect(x: 518, y: 953, width: 120, height: 20), "beside the notch on a laptop")
    Check.that(laptopStrip.maxX <= laptop.notchLeft!, "clear of the notch")
    Check.that(laptopStrip.minY >= laptop.visibleTop, "inside the band")

    let displayStrip = HudPlacement.stripFrame(width: 120, centerX: HudPlacement.defaultCenterX(width: 120, edge: .menuBar, on: display), edge: .menuBar, on: display)
    Check.equal(displayStrip.midX, display.frame.midX, "in the middle of an empty menu bar")
    Check.that(displayStrip.minY >= display.visibleTop && displayStrip.maxY <= display.frame.maxY, "inside a 24pt band")

    // Dragging onto the notch pushes the strip to the nearer shoulder.
    Check.equal(HudPlacement.stripFrame(width: 120, centerX: 700, edge: .menuBar, on: laptop).maxX, 638, "dragged left of the notch")
    Check.equal(HudPlacement.stripFrame(width: 120, centerX: 800, edge: .menuBar, on: laptop).minX, 874, "dragged right of the notch")
    Check.equal(HudPlacement.stripFrame(width: 120, centerX: 4000, edge: .menuBar, on: laptop).maxX, 1506, "a place off the screen is pulled back")
    Check.equal(HudPlacement.stripFrame(width: 120, centerX: -400, edge: .menuBar, on: laptop).minX, 6, "and so is one off the left edge")

    // At the bottom it stands above the Dock, in the middle, and the notch means nothing there.
    let bottomStrip = HudPlacement.stripFrame(width: 120, centerX: HudPlacement.defaultCenterX(width: 120, edge: .bottom, on: laptop), edge: .bottom, on: laptop)
    Check.equal(bottomStrip, CGRect(x: 696, y: 82, width: 120, height: 20), "in the middle, just above the Dock")
    Check.equal(bottomStrip.midX, laptop.frame.midX, "centered")

    // The list hangs under a strip in the menu bar and stands on one at the bottom.
    let right = HudPlacement.stripFrame(width: 120, centerX: 1400, edge: .menuBar, on: laptop)
    let rightList = HudPlacement.listFrame(from: right, width: 330, height: 200, edge: .menuBar, on: laptop)
    Check.equal(rightList.maxX, right.maxX, "a strip on the right aligns the list to its right edge")
    Check.equal(rightList.maxY, right.minY - HudPlacement.gap, "right under the strip")
    Check.equal(rightList.height, 200, "as tall as it asked for")

    let left = HudPlacement.stripFrame(width: 120, centerX: 200, edge: .menuBar, on: laptop)
    let leftList = HudPlacement.listFrame(from: left, width: 330, height: 4000, edge: .menuBar, on: laptop)
    Check.equal(leftList.minX, left.minX, "a strip on the left aligns the list to its left edge")
    Check.equal(leftList.height, HudPlacement.room(from: left, edge: .menuBar, on: laptop), "a long list stops above the Dock")
    Check.that(leftList.minY >= laptop.visibleBottom, "and never runs under it")

    let bottomList = HudPlacement.listFrame(from: bottomStrip, width: 330, height: 200, edge: .bottom, on: laptop)
    Check.equal(bottomList.minY, bottomStrip.maxY + HudPlacement.gap, "right above the strip")
    Check.equal(bottomList.midX, bottomStrip.midX, "a strip in the middle carries the list centered")
    let tallList = HudPlacement.listFrame(from: bottomStrip, width: 330, height: 4000, edge: .bottom, on: laptop)
    Check.equal(tallList.height, HudPlacement.room(from: bottomStrip, edge: .bottom, on: laptop), "a long list stops under the menu bar")
    Check.that(tallList.maxY <= laptop.visibleTop, "and never runs into it")

    // Settings survive a restart, and a fresh Mac gets the widget without having to ask for it.
    let store = MemoryStore()
    Check.equal(HudPreferences.read(from: store), HudPreferences(), "the widget is on, at the bottom, by default")
    HudPreferences(isVisible: false, isPinned: true, edge: .menuBar, centers: [.menuBar: 412, .bottom: 700]).write(to: store)
    let read = HudPreferences.read(from: store)
    Check.equal(
        read,
        HudPreferences(isVisible: false, isPinned: true, edge: .menuBar, centers: [.menuBar: 412, .bottom: 700]),
        "settings are read back"
    )
    Check.equal(read.centerX, 412, "the place of the edge the strip is docked to")
    HudPreferences(isVisible: true, isPinned: false, edge: .bottom, centers: [.bottom: 700]).write(to: store)
    Check.that(HudPreferences.read(from: store).centers[.menuBar] == nil, "putting the widget back forgets its place")
    Check.equal(HudPreferences.read(from: store).centerX, 700, "and leaves the other edge alone")
}

@MainActor
private func testNotificationText() {
    Check.section("notification text")
    let waiting = SessionEvent(kind: .waiting, sessionId: "s1", projectId: "p1", projectName: "website", sessionTitle: "Fix login", preview: "Run npm test")
    Check.equal(NotificationText.title(for: waiting), "Waiting for you in website", "status first, then project")
    Check.equal(NotificationText.body(for: waiting), "Fix login\nRun npm test", "title, then preview")
    let bare = SessionEvent(kind: .failed, sessionId: "s2", projectId: "", projectName: "", sessionTitle: "Deploy", preview: nil)
    Check.equal(NotificationText.title(for: bare), "Failed", "no project")
    Check.equal(NotificationText.body(for: bare), "Deploy", "no preview")
    Check.equal(NotificationText.title(for: SessionEvent(kind: .finished, sessionId: "s", projectId: "p", projectName: "api", sessionTitle: "t", preview: nil)), "Finished in api", "finished")
    Check.equal(NotificationText.identifier(forSession: "s1"), "pod.session.s1", "identifier")

    Check.that(NotificationText.isEnabled(.waiting, settings: PodSettings()), "on by default")
    Check.that(!NotificationText.isEnabled(.waiting, settings: PodSettings(desktopNotifications: false)), "the main switch")
    let quiet = PodSettings(notifyOn: .init(waiting: true, completed: false, error: true))
    Check.that(!NotificationText.isEnabled(.finished, settings: quiet) && NotificationText.isEnabled(.failed, settings: quiet), "per kind switches")
}

@MainActor
private func testNavigationPolicy() {
    Check.section("navigation policy")
    let policy = NavigationPolicy(origin: URL(string: "http://127.0.0.1:7717")!)
    func url(_ text: String) -> URL { URL(string: text)! }

    Check.that(policy.isInsideOrigin(url("http://127.0.0.1:7717/")), "the daemon itself")
    Check.that(policy.isInsideOrigin(url("http://127.0.0.1:7717/sessions/1?tab=diff#x")), "any path of the daemon")
    Check.that(!policy.isInsideOrigin(url("http://127.0.0.1:7718/")), "another port")
    Check.that(!policy.isInsideOrigin(url("http://localhost:7717/")), "another host name, even a local one")
    Check.that(!policy.isInsideOrigin(url("https://127.0.0.1:7717/")), "another scheme")
    Check.that(!policy.isInsideOrigin(url("http://127.0.0.1:7717@example.com/")), "a host hidden behind user info")
    Check.that(!policy.isInsideOrigin(url("http://user@127.0.0.1:7717/")), "user info")
    Check.that(!policy.isInsideOrigin(url("http://127.0.0.1.example.com:7717/")), "a look-alike host")

    Check.equal(policy.decide(url: url("http://127.0.0.1:7717/a"), isMainFrame: true, opensNewWindow: false), .allow, "inside the origin")
    let external = url("https://example.com/docs")
    Check.equal(policy.decide(url: external, isMainFrame: true, opensNewWindow: false), .openExternally(external), "other sites leave for the browser")
    let sameOrigin = url("http://127.0.0.1:7717/file")
    Check.equal(policy.decide(url: sameOrigin, isMainFrame: true, opensNewWindow: true), .openExternally(sameOrigin), "a new window always leaves for the browser")
    Check.equal(policy.decide(url: external, isMainFrame: false, opensNewWindow: true), .openExternally(external), "target=_blank inside a frame")
    let mail = url("mailto:someone@example.com")
    Check.equal(policy.decide(url: mail, isMainFrame: true, opensNewWindow: false), .openExternally(mail), "mail links")
    Check.equal(policy.decide(url: url("file:///etc/passwd"), isMainFrame: true, opensNewWindow: false), .cancel, "local files are dropped")
    Check.equal(policy.decide(url: url("vscode://file/x"), isMainFrame: true, opensNewWindow: true), .cancel, "custom schemes are dropped")
    Check.equal(policy.decide(url: url("blob:http://127.0.0.1:7717/1234"), isMainFrame: true, opensNewWindow: true), .cancel, "blob in a new window")
    Check.equal(policy.decide(url: url("about:blank"), isMainFrame: true, opensNewWindow: false), .cancel, "about:blank in the main frame")
    Check.equal(policy.decide(url: nil, isMainFrame: true, opensNewWindow: false), .cancel, "no address")
    Check.equal(policy.decide(url: url("http://localhost:3000/"), isMainFrame: false, opensNewWindow: false), .allow, "a preview frame")
    Check.equal(policy.decide(url: url("about:srcdoc"), isMainFrame: false, opensNewWindow: false), .allow, "srcdoc frame")
    Check.equal(policy.decide(url: url("file:///etc/passwd"), isMainFrame: false, opensNewWindow: false), .cancel, "local files in a frame")

    var limiter = OpenRateLimiter(limit: 2, window: 10)
    Check.that(limiter.allow(at: 0) && limiter.allow(at: 1), "within the limit")
    Check.that(!limiter.allow(at: 2), "over the limit")
    Check.that(limiter.allow(at: 10.5), "the window moves on")
}

@MainActor
private func testPairingLinks() {
    Check.section("pairing links")
    let local = PairingInfo.Link(kind: "local", url: "http://127.0.0.1:7717/#token=\(sampleToken)")
    let tailnet = PairingInfo.Link(kind: "tailscale", url: "http://mac.example.ts.net:7717/#token=\(sampleToken)")
    let lan = PairingInfo.Link(kind: "lan", url: "http://mac.local:7717/#token=\(sampleToken)")
    Check.that(PairingInfo(links: [local]).bestRemoteLink == nil, "local only means remote access is off")
    Check.equal(PairingInfo(links: [local, tailnet, lan]).bestRemoteLink, tailnet.url, "first remote link wins")
    Check.equal(PairingInfo(links: [local, lan]).bestRemoteLink, lan.url, "lan link")
    let mislabeled = PairingInfo.Link(kind: "lan", url: "http://localhost:7717/#token=\(sampleToken)")
    let broken = PairingInfo.Link(kind: "tailscale", url: "not a link")
    let wrongScheme = PairingInfo.Link(kind: "tailscale", url: "ftp://mac.example.ts.net/")
    Check.that(PairingInfo(links: [mislabeled, broken, wrongScheme]).bestRemoteLink == nil, "loopback, broken and odd links are skipped")
    Check.that(PairingInfo(links: []).bestRemoteLink == nil, "no links")
}

@MainActor
private func testPageScript() {
    Check.section("page script")
    Check.equal(PageScript.stringLiteral("abc-123"), "\"abc-123\"", "plain id")
    Check.equal(PageScript.stringLiteral("a'b\"c\\d"), "\"a'b\\\"c\\\\d\"", "quotes and backslashes")
    Check.equal(PageScript.stringLiteral("line\nbreak"), "\"line\\nbreak\"", "newline")
    Check.equal(PageScript.stringLiteral("x\u{2028}y\u{2029}z"), "\"x\\u2028y\\u2029z\"", "line separators")
    let hostile = "'); alert(1); ('"
    let script = PageScript.selectSession(hostile)
    Check.that(script.contains(PageScript.stringLiteral(hostile)), "the id is passed as one string literal")
    Check.that(script.contains("window.__pod") && script.contains("selectSession(id)"), "calls window.__pod.selectSession")

    let windowed = PageScript.chrome(WindowChrome(titlebarInset: 28, trafficLightInset: 76, isFullScreen: false, appVersion: "1.2.3"))
    Check.that(windowed.contains("classList.add('pod-desktop')"), "desktop class")
    Check.that(windowed.contains("'--titlebar-inset', '28px'"), "titlebar inset")
    Check.that(windowed.contains("'--traffic-light-inset', '76px'"), "traffic light inset")
    Check.that(windowed.contains("'pod-fullscreen', false"), "not full screen")
    let fullScreen = PageScript.chrome(WindowChrome(titlebarInset: 28, trafficLightInset: 76, isFullScreen: true, appVersion: "1.2.3"))
    Check.that(fullScreen.contains("'--titlebar-inset', '0px'") && fullScreen.contains("'pod-fullscreen', true"), "full screen has no insets")
    let start = PageScript.documentStart(WindowChrome(appVersion: "1.2.3"))
    Check.that(start.contains("version: \"1.2.3\"") && start.contains("messageHandlers") && start.contains("[data-pod-drag]"), "document start script")
    Check.that(start.contains("securitypolicyviolation") && start.contains("'\(PageScript.errorPrefix)'"), "page failures are reported to the app")
    Check.that(!start.contains("location.hash"), "the failure report never reads the pairing fragment")
}

@MainActor
private func testLogTail() {
    Check.section("log tail")
    let raw = "\u{1B}[36m[pod]\u{1B}[0m listening\n\n  second line  \ntoken \(sampleToken)\n" + (1...20).map { "line \($0)" }.joined(separator: "\n")
    let shaped = LogTail.shape(raw, maxLines: 30)
    Check.that(shaped.hasPrefix("[pod] listening\nsecond line\ntoken <redacted>\nline 1\n"), "colour codes, blank lines and tokens are removed")
    Check.equal(LogTail.shape(raw, maxLines: 3), "line 18\nline 19\nline 20", "only the last lines are kept")
    Check.equal(LogTail.shape(String(repeating: "y", count: 500), maxLines: 1).count, 220, "long lines are cut")
    Check.equal(LogTail.read(URL(fileURLWithPath: "/nonexistent/pod/daemon.log")), "", "a missing log is empty")
}

@MainActor
private func testLaunchPlan(scratch: Scratch) throws {
    Check.section("launch plan")
    let environment = ["SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"]
    var config = try resolve(["--port", "7811", "--home", "/tmp/pod-home", "--log-dir", "/tmp/pod-logs"]).config

    Check.throwsError(DaemonLaunchError.repoNotConfigured, "no repository") { try DaemonLauncher.plan(config: config, environment: environment) }

    let repo = try scratch.folder("repo with spaces")
    config.repoRoot = repo.appendingPathComponent("missing", isDirectory: true)
    Check.throwsError(DaemonLaunchError.repoMissing(path: config.repoRoot!.path), "missing folder") { try DaemonLauncher.plan(config: config, environment: environment) }

    config.repoRoot = repo
    Check.throwsError(DaemonLaunchError.repoIncomplete(path: repo.path, missing: "apps/server/src/main.ts"), "no server entry") { try DaemonLauncher.plan(config: config, environment: environment) }

    try FileManager.default.createDirectory(at: repo.appendingPathComponent("apps/server/src"), withIntermediateDirectories: true)
    try Data().write(to: repo.appendingPathComponent("apps/server/src/main.ts"))
    Check.throwsError(DaemonLaunchError.repoIncomplete(path: repo.path, missing: "node_modules/.bin/tsx"), "dependencies not installed") { try DaemonLauncher.plan(config: config, environment: environment) }

    try FileManager.default.createDirectory(at: repo.appendingPathComponent("node_modules/.bin"), withIntermediateDirectories: true)
    try Data().write(to: repo.appendingPathComponent("node_modules/.bin/tsx"))
    let plan = try DaemonLauncher.plan(config: config, environment: environment)
    Check.equal(plan.shell, "/bin/sh", "the user's shell")
    Check.equal(plan.arguments, ["-lc", DaemonLauncher.command], "run through a login shell")
    Check.equal(plan.workingDirectory, repo, "working directory is the repository")
    Check.equal(plan.environment["POD_DESKTOP_REPO"], repo.path, "repository travels in the environment")
    Check.equal(plan.environment["POD_DESKTOP_PORT"], "7811", "port")
    Check.equal(plan.environment["POD_DESKTOP_HOME"], "/tmp/pod-home", "data folder")
    Check.equal(plan.environment["PATH"], "/usr/bin:/bin", "the rest of the environment is kept")
    Check.equal(plan.logFile.path, "/tmp/pod-logs/daemon.log", "log file")
    Check.that(DaemonLauncher.command.contains("node node_modules/.bin/tsx apps/server/src/main.ts"), "the documented start command")
    Check.that(!DaemonLauncher.command.contains(repo.path), "no path is pasted into the command text")

    Check.equal(DaemonLauncher.loginShell(environment: ["SHELL": "relative/sh"]).hasPrefix("/"), true, "a broken SHELL falls back to a real shell")
    Check.equal(DaemonChild.describe(status: 3 << 8), "exit code 3", "exit status")
    Check.equal(DaemonChild.describe(status: 9), "signal 9", "signal status")
}

@MainActor
private func testFailureText() {
    Check.section("failure text")
    let config = (try? resolve(["--home", "/tmp/pod-home"]).config)!
    let failures: [StartupFailure] = [
        .portInUse(7717), .launch(.repoNotConfigured), .launch(.repoMissing(path: "/x")), .launch(.repoIncomplete(path: "/x", missing: "node_modules/.bin/tsx")),
        .launch(.spawnFailed("No such file or directory")), .exitedEarly(reason: "exit code 1", log: "boom"), .timedOut(seconds: 45, log: ""),
        .token(.missing), .token(.unreadable), .token(.malformed), .pageLoad("Could not connect to the server."),
    ]
    for failure in failures {
        let text = FailureText.describe(failure, config: config)
        Check.that(!text.title.isEmpty && !text.message.isEmpty, "every failure has a title and a message")
        Check.that((text.title + text.message).unicodeScalars.allSatisfy(\.isASCII), "plain ASCII wording")
    }
    Check.equal(FailureText.describe(.exitedEarly(reason: "exit code 1", log: "boom"), config: config).log, "boom", "the log tail is shown")
    let leaky = FailureText.describe(.pageLoad("failed for http://127.0.0.1:7717/#token=\(sampleToken)"), config: config)
    Check.that(!leaky.message.contains(sampleToken), "a token never reaches the error view")
}

@MainActor
private func testDeepLink() {
    Check.section("deep link")
    func id(_ text: String) -> String? { URL(string: text).flatMap(DeepLink.sessionId(from:)) }
    Check.equal(id("agentpod://session/ses_id8y1og3-A"), "ses_id8y1og3-A", "a session link")
    Check.equal(id("AgentPod://Session/abc"), "abc", "scheme and host ignore case")
    Check.equal(id("agentpod://session/" + String(repeating: "a", count: 100)), String(repeating: "a", count: 100), "the longest id")
    for (text, name) in [
        ("https://session/abc", "another scheme"),
        ("agentpod://project/abc", "another host"),
        ("agentpod:session/abc", "no host"),
        ("agentpod://session", "no id"),
        ("agentpod://session/", "an empty id"),
        ("agentpod://session/abc/", "a trailing slash"),
        ("agentpod://session/a/b", "a nested path"),
        ("agentpod://session/a%2Fb", "an encoded slash"),
        ("agentpod://session/a%27)", "script characters"),
        ("agentpod://session/a.b", "a dot"),
        ("agentpod://session/%D0%B0bc", "a letter outside ASCII"),
        ("agentpod://session/abc?x=1", "a query"),
        ("agentpod://session/abc#x", "a fragment"),
        ("agentpod://user@session/abc", "a user name"),
        ("agentpod://session/" + String(repeating: "a", count: 101), "an over-long id"),
    ] {
        Check.that(URL(string: text) != nil, "\(name) parses as an address")
        Check.that(id(text) == nil, "\(name) is refused")
    }
}
