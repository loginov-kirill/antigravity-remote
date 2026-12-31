import CoreGraphics

/// Text size on iPad, set by a pinch. 1 is the size the phone uses.
enum ChatTextScale {
    static let storageKey = "tabletChatTextScaleV1"
    /// The chat list has a size of its own.
    static let listStorageKey = "tabletListTextScaleV1"
    static let range: ClosedRange<CGFloat> = 0.8...1.8
    /// Every step lays the visible text out again, so a pinch moves in steps and not per frame.
    static let step: CGFloat = 0.05

    static func clamp(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return 1 }
        let snapped = (scale / step).rounded() * step
        return min(range.upperBound, max(range.lowerBound, snapped))
    }

    /// `start` is the size at the moment the fingers came down.
    static func pinched(from start: CGFloat, magnification: CGFloat) -> CGFloat {
        clamp(start * magnification)
    }

    static func percent(_ scale: CGFloat) -> Int {
        Int((scale * 100).rounded())
    }
}
