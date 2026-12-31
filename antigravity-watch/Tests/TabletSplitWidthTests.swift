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
        TestRunner.equal("a narrow list still reflows", TabletSplitWidth.sidebarLayout(visible: 240), 240)
        TestRunner.equal("a very narrow list slides out instead", TabletSplitWidth.sidebarLayout(visible: 120), 220)
        TestRunner.check("the default list is not compact", !TabletSplitWidth.isCompactList(width: 320))
        TestRunner.check("a narrowed list is compact", TabletSplitWidth.isCompactList(width: 280))
        TestRunner.check("the phone is never compact", !TabletSplitWidth.isCompactList(width: 0))
        TestRunner.check("the host name goes before the buttons do", !TabletSplitWidth.fitsHostName(width: 220))
        TestRunner.check("the phone keeps the host name", TabletSplitWidth.fitsHostName(width: 0))
        TestRunner.equal("a wide chat is laid out as shown", TabletSplitWidth.detailLayout(visible: 700), 700)
        TestRunner.equal("a narrow chat is covered, not squeezed", TabletSplitWidth.detailLayout(visible: 100), 360)

        TestRunner.group("iPad files column")
        TestRunner.check("fits a portrait iPad once the list is hidden", TabletSplitWidth.fitsFiles(container: 820))
        TestRunner.check("does not fit next to the list in portrait", !TabletSplitWidth.fitsFiles(container: 820 - 320))
        TestRunner.check("fits next to the list in landscape", TabletSplitWidth.fitsFiles(container: 1180 - 380))
        TestRunner.equal("default leaves the chat more than half", TabletSplitWidth.defaultFiles(container: 800), 360)
        TestRunner.equal("a squeezed column keeps its layout", TabletSplitWidth.filesLayout(visible: 60), 320)

        TestRunner.group("iPad swipe from the left edge")
        TestRunner.equal("the list follows the finger", TabletSplitWidth.revealed(drag: 90, sidebar: 320), 90)
        TestRunner.equal("the list stops at its own width", TabletSplitWidth.revealed(drag: 500, sidebar: 320), 320)
        TestRunner.equal("a pull to the left shows nothing", TabletSplitWidth.revealed(drag: -40, sidebar: 320), 0)
        TestRunner.check("a flick opens the list", TabletSplitWidth.shouldReveal(drag: 40, predicted: 260, sidebar: 320))
        TestRunner.check("a slow long pull opens the list", TabletSplitWidth.shouldReveal(drag: 180, predicted: 180, sidebar: 320))
        TestRunner.check("a touch at the edge does not", !TabletSplitWidth.shouldReveal(drag: 10, predicted: 300, sidebar: 320))
        TestRunner.check("a half-hearted pull does not", !TabletSplitWidth.shouldReveal(drag: 60, predicted: 80, sidebar: 320))
    }
}
