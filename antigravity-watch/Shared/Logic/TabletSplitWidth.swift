import CoreGraphics

/// Width rules for the iPad split: how wide the chat list may get next to an open chat.
enum TabletSplitWidth {
    /// The list header (Mac picker, five buttons, tabs) stops fitting below this.
    static let minSidebar: CGFloat = 320
    /// About a phone width. Below it the Label and Done buttons above the chat break into two lines.
    static let minDetail: CGFloat = 400
    /// How far past the minimum the divider has to be pulled before letting go hides the list.
    static let collapseOvershoot: CGFloat = 110

    static func defaultSidebar(container: CGFloat) -> CGFloat {
        min(380, max(minSidebar, container * 0.32))
    }

    static func maxSidebar(container: CGFloat) -> CGFloat {
        max(minSidebar, container - minDetail)
    }

    /// The width to draw. `chosen` is the saved width, nil until the divider is first dragged.
    /// A width saved in landscape is only narrowed for portrait here, never overwritten.
    static func sidebar(chosen: CGFloat?, drag: CGFloat = 0, container: CGFloat) -> CGFloat {
        clamp((chosen.map { clamp($0, container) } ?? defaultSidebar(container: container)) + drag, container)
    }

    static func shouldCollapse(chosen: CGFloat?, drag: CGFloat, container: CGFloat) -> Bool {
        sidebar(chosen: chosen, container: container) + drag < minSidebar - collapseOvershoot
    }

    private static func clamp(_ width: CGFloat, _ container: CGFloat) -> CGFloat {
        min(maxSidebar(container: container), max(minSidebar, width))
    }
}
