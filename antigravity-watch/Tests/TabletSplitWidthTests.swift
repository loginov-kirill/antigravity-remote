import CoreGraphics

/// iPad Air 11 is 820 points wide in portrait and 1180 in landscape.
enum TabletSplitWidthTests {
    static func run() {
        TestRunner.group("iPad split width")
        let portrait: CGFloat = 820, landscape: CGFloat = 1180
        TestRunner.equal("default in portrait", TabletSplitWidth.sidebar(chosen: nil, container: portrait), 320)
        TestRunner.equal("default never exceeds 380", TabletSplitWidth.sidebar(chosen: nil, container: 1400), 380)
        TestRunner.equal("drag follows the finger", TabletSplitWidth.sidebar(chosen: 400, drag: 120, container: landscape), 520)
        TestRunner.equal("the divider reaches the right edge", TabletSplitWidth.sidebar(chosen: 400, drag: 900, container: portrait), 776)
        TestRunner.equal("the divider reaches the left edge", TabletSplitWidth.sidebar(chosen: 400, drag: -900, container: portrait), 44)
        TestRunner.equal("it stays anywhere in between", TabletSplitWidth.sidebar(chosen: 400, drag: -250, container: portrait), 150)
        TestRunner.equal("a landscape width is narrowed in portrait", TabletSplitWidth.sidebar(chosen: 1000, container: portrait), 776)
        TestRunner.equal("a drag starts from the narrowed width", TabletSplitWidth.sidebar(chosen: 1000, drag: -40, container: portrait), 736)
        TestRunner.equal("a wide list is laid out as shown", TabletSplitWidth.sidebarLayout(visible: 500), 500)
        TestRunner.equal("a narrow list is covered, not squeezed", TabletSplitWidth.sidebarLayout(visible: 120), 300)
        TestRunner.equal("a wide chat is laid out as shown", TabletSplitWidth.detailLayout(visible: 700), 700)
        TestRunner.equal("a narrow chat is covered, not squeezed", TabletSplitWidth.detailLayout(visible: 100), 360)
    }
}
