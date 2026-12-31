import CoreGraphics

/// iPad Air 11 is 820 points wide in portrait and 1180 in landscape.
enum TabletSplitWidthTests {
    static func run() {
        TestRunner.group("iPad split width")
        let portrait: CGFloat = 820, landscape: CGFloat = 1180
        TestRunner.equal("default in portrait", TabletSplitWidth.sidebar(chosen: nil, container: portrait), 320)
        TestRunner.equal("default never exceeds 380", TabletSplitWidth.sidebar(chosen: nil, container: 1400), 380)
        TestRunner.equal("drag follows the finger", TabletSplitWidth.sidebar(chosen: 400, drag: 120, container: landscape), 520)
        TestRunner.equal("the chat keeps its minimum", TabletSplitWidth.sidebar(chosen: 400, drag: 900, container: portrait), 420)
        TestRunner.equal("the list keeps its minimum", TabletSplitWidth.sidebar(chosen: 400, drag: -100, container: portrait), 320)
        TestRunner.equal("a landscape width is narrowed in portrait", TabletSplitWidth.sidebar(chosen: 700, container: portrait), 420)
        TestRunner.equal("a drag starts from the narrowed width", TabletSplitWidth.sidebar(chosen: 700, drag: -40, container: portrait), 380)
        TestRunner.equal("a window too narrow for both keeps the list", TabletSplitWidth.sidebar(chosen: nil, container: 600), 320)
        TestRunner.check("stopping at the minimum keeps the list", !TabletSplitWidth.shouldCollapse(chosen: 400, drag: -150, container: portrait))
        TestRunner.check("pulling well past it hides the list", TabletSplitWidth.shouldCollapse(chosen: 400, drag: -200, container: portrait))
    }
}
