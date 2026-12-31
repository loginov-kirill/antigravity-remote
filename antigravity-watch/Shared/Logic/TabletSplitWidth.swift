import CoreGraphics

/// Width rules for the iPad split. The divider goes from one edge of the window to the other and
/// stays where it is dropped.
enum TabletSplitWidth {
    /// What stays visible of either pane at the far ends, so the divider can always be grabbed back.
    static let edgeMargin: CGFloat = 44
    /// Below these widths a pane stops reflowing and is covered instead, because its header and
    /// buttons no longer fit.
    static let minSidebarLayout: CGFloat = 300
    static let minDetailLayout: CGFloat = 360

    static func defaultSidebar(container: CGFloat) -> CGFloat {
        clamp(min(380, max(320, container * 0.32)), container)
    }

    /// Where the divider stands. `chosen` is the saved width, nil until the divider is first dragged.
    /// A width saved in landscape is only narrowed for portrait here, never overwritten.
    static func sidebar(chosen: CGFloat?, drag: CGFloat = 0, container: CGFloat) -> CGFloat {
        clamp((chosen.map { clamp($0, container) } ?? defaultSidebar(container: container)) + drag, container)
    }

    /// The width the list is laid out at, which can be more than what is visible of it.
    static func sidebarLayout(visible: CGFloat) -> CGFloat {
        max(minSidebarLayout, visible)
    }

    static func detailLayout(visible: CGFloat) -> CGFloat {
        max(minDetailLayout, visible)
    }

    private static func clamp(_ width: CGFloat, _ container: CGFloat) -> CGFloat {
        min(max(edgeMargin, container - edgeMargin), max(edgeMargin, width))
    }
}
