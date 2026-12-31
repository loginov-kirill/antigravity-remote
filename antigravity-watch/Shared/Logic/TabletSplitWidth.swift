import CoreGraphics

/// Width rules for the iPad split. The divider stays where it is dropped. On the left it stops where
/// the list still fits, on the right it goes up to the edge of the window.
enum TabletSplitWidth {
    /// What stays visible of a covered pane, so the divider can always be grabbed back.
    static let edgeMargin: CGFloat = 44
    /// The narrowest list that shows the start of every title and all dates and buttons.
    static let minSidebar: CGFloat = 220
    /// Below this width the chat stops reflowing and is covered, because its header no longer fits.
    static let minDetailLayout: CGFloat = 360

    static func defaultSidebar(container: CGFloat) -> CGFloat {
        clamp(min(380, max(320, container * 0.32)), container)
    }

    /// Where the divider stands. `chosen` is the saved width, nil until the divider is first dragged.
    /// A width saved in landscape is only narrowed for portrait here, never overwritten.
    static func sidebar(chosen: CGFloat?, drag: CGFloat = 0, container: CGFloat) -> CGFloat {
        clamp((chosen.map { clamp($0, container) } ?? defaultSidebar(container: container)) + drag, container)
    }

    /// Whether the list has to save space: tighter header, one line where a row normally has two.
    /// 0 means there is no split, on iPhone and in a narrow window.
    static func isCompactList(width: CGFloat) -> Bool {
        width > 0 && width < 320
    }

    /// Whether the name of the Mac still fits next to the buttons above the list.
    static func fitsHostName(width: CGFloat) -> Bool {
        width == 0 || width >= 260
    }

    static func detailLayout(visible: CGFloat) -> CGFloat {
        max(minDetailLayout, visible)
    }

    // MARK: Files column
    //
    // The column on the right of the chat. Its border moves like the one of the list, but it grows
    // when the border moves left, so callers pass the drag with the sign flipped.

    static let minFilesLayout: CGFloat = 320

    static func defaultFiles(container: CGFloat) -> CGFloat {
        min(520, max(minFilesLayout, container * 0.45))
    }

    /// How much of the files column is in view. Unlike the list it can be covered up to the edge.
    static func files(chosen: CGFloat, drag: CGFloat = 0, container: CGFloat) -> CGFloat {
        clamp(clamp(chosen, container, least: edgeMargin) + drag, container, least: edgeMargin)
    }

    static func filesLayout(visible: CGFloat) -> CGFloat {
        max(minFilesLayout, visible)
    }

    /// Whether a chat and the files column fit next to each other in this width.
    static func fitsFiles(container: CGFloat) -> Bool {
        container >= minDetailLayout + minFilesLayout
    }

    // MARK: Swipe from the left edge

    /// How much of the hidden list is in view while a finger pulls it out.
    static func revealed(drag: CGFloat, sidebar: CGFloat) -> CGFloat {
        min(sidebar, max(0, drag))
    }

    /// A short flick counts by where it was heading, a slow pull by how far it got.
    static func shouldReveal(drag: CGFloat, predicted: CGFloat, sidebar: CGFloat) -> Bool {
        drag > 24 && max(drag, predicted) > sidebar * 0.4
    }

    private static func clamp(_ width: CGFloat, _ container: CGFloat, least: CGFloat = minSidebar) -> CGFloat {
        min(max(least, container - edgeMargin), max(least, width))
    }
}
