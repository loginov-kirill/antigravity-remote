import Foundation

/// Marking a screenshot in the floating panel (`Shared/Logic/ShotMarkup.swift`).
enum ShotMarkupTests {
    static func run() {
        TestRunner.group("Marks on a screenshot")

        var markup = ShotMarkup(imageSize: CGSize(width: 2000, height: 1000))
        TestRunner.check("starts with the whole picture", markup.isWhole)
        TestRunner.equal("corners in any order",
                         markup.area(from: CGPoint(x: 900, y: 600), to: CGPoint(x: 100, y: 200)),
                         CGRect(x: 100, y: 200, width: 800, height: 400))
        TestRunner.equal("the area ends at the edge",
                         markup.area(from: CGPoint(x: 1500, y: 500), to: CGPoint(x: 2600, y: 1400)),
                         CGRect(x: 1500, y: 500, width: 500, height: 500))
        TestRunner.check("a tap selects nothing", markup.area(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 12, y: 11)) == nil)

        markup.add([CGPoint(x: 300, y: 300), CGPoint(x: 400, y: 310)])
        markup.add([])
        markup.select(CGRect(x: 100, y: 200, width: 800, height: 400))
        TestRunner.equal("another area keeps the lines", markup.strokes, [[CGPoint(x: 300, y: 300), CGPoint(x: 400, y: 310)]])
        markup.undo()
        markup.undo()
        TestRunner.check("undo stops at an empty picture", markup.strokes.isEmpty)
        markup.selectAll()
        TestRunner.check("back to the whole picture", markup.isWhole)

        let port = ShotViewport(shown: CGRect(x: 100, y: 200, width: 800, height: 400), in: CGSize(width: 400, height: 600))
        TestRunner.equal("fits the width and is centered", port.frame, CGRect(x: 0, y: 200, width: 400, height: 200))
        TestRunner.equal("view to pixel", port.pixel(at: CGPoint(x: 200, y: 300)), CGPoint(x: 500, y: 400))
        TestRunner.equal("and back", port.view(from: CGPoint(x: 500, y: 400)), CGPoint(x: 200, y: 300))
        TestRunner.equal("a finger past the edge stays on it", port.pixel(at: CGPoint(x: 900, y: 0)), CGPoint(x: 900, y: 200))
        TestRunner.equal("no room, no crash", ShotViewport(shown: .zero, in: .zero).pixel(at: .zero), .zero)

        let project = QuickDestination(project: LaunchableProject(id: "p1", name: "storefront", liveCount: 0))
        TestRunner.equal("a project means a new chat", project.title, "New chat in storefront")
        TestRunner.equal("the destination survives a restart", QuickDestination.from(json: project.json), project)
        TestRunner.check("broken storage means nothing chosen", QuickDestination.from(json: "") == nil)

        var tall = ShotMarkup(imageSize: CGSize(width: 800, height: 6400))
        TestRunner.check("tall full-page pen stays slim instead of 80px wide", tall.lineWidth <= 15)
        TestRunner.check("tall full-page prefers vertical scroll layout",
                         ShotViewport.prefersVerticalScroll(shown: tall.bounds, in: CGSize(width: 390, height: 520)))
        let tallPort = ShotViewport(fittingWidthOf: tall.bounds, width: 400)
        TestRunner.equal("full-width viewport scales height proportionally", tallPort.frame, CGRect(x: 0, y: 0, width: 400, height: 3200))
        TestRunner.equal("tall scroll pixel mapping", tallPort.pixel(at: CGPoint(x: 200, y: 1600)), CGPoint(x: 400, y: 3200))

        tall.add([CGPoint(x: 200, y: 2400), CGPoint(x: 500, y: 2560)])
        let closeup = tall.markedCropRect(padding: 200)
        TestRunner.check("tall marked page emits a 1:1 closeup crop", closeup != nil && closeup!.width == 800 && closeup!.height < 1200)
    }
}
