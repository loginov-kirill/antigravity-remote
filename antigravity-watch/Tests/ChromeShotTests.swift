import Foundation

/// Chrome screenshots on the iPad (`Shared/Logic/ChromeShot.swift`).
enum ChromeShotTests {
    private static func chat(_ id: String, _ title: String, project: String = "storefront", done: Bool = false) -> WatchChatItem {
        WatchChatItem(
            id: id, title: title, projectName: project, projectId: project, stepCount: 0, activeSubagents: 0,
            currentAction: "", actionIcon: "", phase: "idle", startedAt: "", lastModifiedAt: "",
            pendingQuestionText: nil, isDone: done
        )
    }

    private static func problem(_ result: Result<[ChromeWindow], ChromeShotProblem>) -> String? {
        if case .failure(let problem) = result { return problem.message }
        return nil
    }

    static func run() {
        TestRunner.group("Chrome screenshots")

        let two = #"{"ok":true,"windows":[{"id":7,"title":"Pricing","isAgent":false,"thumbnail":""},{"id":9,"title":"Flow","isAgent":true,"thumbnail":"AA=="}]}"#
        TestRunner.equal("windows arrive in the order of the Mac",
                         (try? ChromeShotAnswer.windows(status: 200, body: Data(two.utf8)).get())?.map(\.id), [7, 9])
        TestRunner.equal("no windows is said out loud",
                         problem(ChromeShotAnswer.windows(status: 200, body: Data(#"{"windows":[]}"#.utf8))),
                         "No open Chrome windows on your Mac")
        TestRunner.equal("an old notch app asks for an update",
                         problem(ChromeShotAnswer.windows(status: 404, body: Data(#"{"error":"Not found"}"#.utf8))),
                         ChromeShotAnswer.outdatedMac)
        TestRunner.equal("the Mac's own words come through",
                         problem(ChromeShotAnswer.windows(status: 409, body: Data(#"{"error":"Allow it"}"#.utf8))), "Allow it")

        let active = [chat("a", "Fix checkout"), chat("b", "Dark mode")]
        let recent = [chat("b", "Dark mode"), chat("c", "Old work", done: true), chat("d", "Résumé page", project: "docs")]
        let groups = [
            WatchProjectGroup(id: "n", name: "nightly", projectId: "n", isAutomation: true, activeCount: 0, totalCount: 1,
                              chats: [chat("e", "Nightly report", project: "nightly")]),
            WatchProjectGroup(id: "p", name: "storefront", projectId: "p", isAutomation: false, activeCount: 0, totalCount: 9,
                              chats: (0..<9).map { chat("p\($0)", "Task \($0)") })
        ]
        func ids(_ query: String, open: String? = nil) -> [String] {
            ShotDestinations.chats(openChatId: open, active: active, recent: recent, groups: groups, query: query).map(\.id)
        }
        TestRunner.equal("open chat first, no repeats, no finished or scheduled ones", ids("", open: "d"),
                         ["d", "a", "b", "p0", "p1", "p2"])
        TestRunner.equal("a finished chat that is open still counts", ids("", open: "c").first, "c")
        TestRunner.equal("search ignores case and accents", ids("resume DOCS"), ["d"])
        TestRunner.equal("search reaches finished and scheduled chats", ids("old") + ids("nightly"), ["c", "e"])

        let projects = [LaunchableProject(id: "1", name: "storefront", liveCount: 0), LaunchableProject(id: "2", name: "docs", liveCount: 0)]
        TestRunner.equal("projects follow the same search", ShotDestinations.projects(projects, query: "DOC").map(\.id), ["2"])
    }
}
