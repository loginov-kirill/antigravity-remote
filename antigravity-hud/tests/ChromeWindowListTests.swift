import Foundation

/// Which Chrome windows the iPad is offered (`src/ChromeWindowList.swift`).
enum ChromeWindowListTests {
    private static func window(
        _ id: UInt32, _ title: String = "Page - Google Chrome", width: Double = 1200, height: Double = 800,
        onScreen: Bool = true, depth: Int = 0, agent: Bool = false
    ) -> ChromeWindowCandidate {
        ChromeWindowCandidate(id: id, title: title, width: width, height: height, isOnScreen: onScreen, depth: depth, isAgent: agent)
    }

    static func run() {
        TestRunner.group("Chrome windows for the iPad")

        let picked = ChromeWindowList.pickable([
            window(1, depth: 0, agent: true),
            window(2, depth: 5),
            window(3, depth: 1, agent: true),
            window(4, depth: 3),
            window(5, onScreen: false, depth: 2),
            window(6, width: 2056, height: 39),
            window(7, " - Google Chrome"),
            window(8, "")
        ])
        TestRunner.equal("own Chrome first, visible first, front first, no helper windows",
                         picked.map(\.id), [4, 2, 5, 1, 3])
        TestRunner.equal("the list has an end",
                         ChromeWindowList.pickable((0..<40).map { window($0, depth: Int($0)) }).count, ChromeWindowList.limit)

        TestRunner.equal("the browser name is cut", ChromeWindowList.pageTitle("Pricing - Google Chrome - Work"), "Pricing")
        TestRunner.equal("dashes of the page stay", ChromeWindowList.pageTitle("A - B - Google Chrome"), "A - B")
        TestRunner.equal("a bare title stays", ChromeWindowList.pageTitle("Inbox"), "Inbox")

        TestRunner.check("a debugging port means an agent",
                         ChromeWindowList.isAgentCommandLine(["Google Chrome", "--remote-debugging-port=9222"]))
        TestRunner.check("a normal start does not",
                         !ChromeWindowList.isAgentCommandLine(["Google Chrome", "--restore-last-session"]))

        let small = ChromeWindowList.pixelSize(width: 800, height: 600, scale: 2, maxSide: 2400)
        TestRunner.check("a small window keeps every pixel", small.width == 1600 && small.height == 1200)
        let large = ChromeWindowList.pixelSize(width: 2000, height: 1000, scale: 2, maxSide: 2400)
        TestRunner.check("a large one shrinks in proportion", large.width == 2400 && large.height == 1200)
    }
}
