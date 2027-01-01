import Foundation

/// What the person marked on a screenshot: the part to keep and red pen lines on it. Everything is
/// in pixels of the full picture, so choosing another area later does not move the lines.
struct ShotMarkup: Codable, Equatable {
    let imageSize: CGSize
    private(set) var area: CGRect
    private(set) var strokes: [[CGPoint]] = []

    init(imageSize: CGSize) {
        self.imageSize = imageSize
        area = CGRect(origin: .zero, size: imageSize)
    }

    var bounds: CGRect { CGRect(origin: .zero, size: imageSize) }
    var isWhole: Bool { area == bounds }
    var isUntouched: Bool { isWhole && strokes.isEmpty }

    /// Looks equally thick on a small area, a normal screen, and a tall full-page capture.
    var lineWidth: CGFloat {
        let shortEdge = min(area.width, area.height)
        let longEdge = max(area.width, area.height)
        let reference = shortEdge > 0 ? min(longEdge, shortEdge * 2.2) : longEdge
        return max(3, reference * 0.008)
    }

    /// The rectangle between two corners, cut at the edges. nil for a tap or a slip of the finger.
    func area(from start: CGPoint, to end: CGPoint) -> CGRect? {
        let rect = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        ).intersection(bounds)
        let shortEdge = min(imageSize.width, imageSize.height)
        let smallest = max(24, (shortEdge > 0 ? shortEdge : max(imageSize.width, imageSize.height)) * 0.04)
        guard !rect.isNull, rect.width >= smallest, rect.height >= smallest else { return nil }
        return rect.integral.intersection(bounds)
    }

    /// On a tall full-page capture, returns a padded 1:1 crop around the red strokes so the agent
    /// also receives a full-resolution closeup of the marked elements alongside the full page.
    func markedCropRect(padding: CGFloat = 220) -> CGRect? {
        guard area.width > 0, area.height > area.width * 2.6, !strokes.isEmpty else { return nil }
        let points = strokes.flatMap { $0 }
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        // Full width of the page keeps horizontal layout context intact while cropping vertically.
        let padded = CGRect(
            x: area.minX,
            y: minY - padding,
            width: area.width,
            height: max(area.width * 0.75, (maxY - minY) + padding * 2)
        ).integral.intersection(area)
        guard !padded.isNull, padded.height > 0, padded.height < area.height * 0.72 else { return nil }
        return padded
    }

    mutating func select(_ rect: CGRect) { area = rect }
    mutating func selectAll() { area = bounds }

    mutating func add(_ stroke: [CGPoint]) {
        if !stroke.isEmpty { strokes.append(stroke) }
    }

    mutating func undo() {
        if !strokes.isEmpty { strokes.removeLast() }
    }
}

/// Places a part of the picture in a view, either fitted inside a box or fitted to full width for
/// vertical scrolling on tall full-page captures, and converts points both ways.
struct ShotViewport: Equatable {
    /// The visible part, in pixels.
    let shown: CGRect
    /// Where it sits in the view.
    let frame: CGRect

    init(shown: CGRect, in box: CGSize) {
        self.shown = shown
        guard shown.width > 0, shown.height > 0, box.width > 0, box.height > 0 else {
            frame = .zero
            return
        }
        let scale = min(box.width / shown.width, box.height / shown.height)
        let size = CGSize(width: shown.width * scale, height: shown.height * scale)
        frame = CGRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// Fits the width of a scroll container so a tall full-page screenshot stays readable edge to edge.
    init(fittingWidthOf shown: CGRect, width: CGFloat, minHeight: CGFloat = 0) {
        self.shown = shown
        guard shown.width > 0, shown.height > 0, width > 0 else {
            frame = .zero
            return
        }
        let scale = width / shown.width
        let height = shown.height * scale
        let yOffset = height < minHeight ? (minHeight - height) / 2 : 0
        frame = CGRect(x: 0, y: yOffset, width: width, height: height)
    }

    /// True when fitting the whole height on screen would shrink a tall webpage into an unreadable strip.
    static func prefersVerticalScroll(shown: CGRect, in box: CGSize) -> Bool {
        guard shown.width > 0, shown.height > 0, box.width > 0, box.height > 0 else { return false }
        let imageAspect = shown.height / shown.width
        let boxAspect = box.height / box.width
        return imageAspect > max(2.35, boxAspect * 1.45)
    }

    var scale: CGFloat { shown.width > 0 ? frame.width / shown.width : 0 }

    /// Points outside the picture stick to its edge.
    func pixel(at point: CGPoint) -> CGPoint {
        guard scale > 0 else { return shown.origin }
        let x = min(max(point.x, frame.minX), frame.maxX)
        let y = min(max(point.y, frame.minY), frame.maxY)
        return CGPoint(x: shown.minX + (x - frame.minX) / scale, y: shown.minY + (y - frame.minY) / scale)
    }

    func view(from pixel: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + (pixel.x - shown.minX) * scale, y: frame.minY + (pixel.y - shown.minY) * scale)
    }

    func view(from rect: CGRect) -> CGRect {
        CGRect(origin: view(from: rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale))
    }
}
