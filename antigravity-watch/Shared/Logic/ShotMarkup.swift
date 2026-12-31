import Foundation

/// What the person marked on a screenshot: the part to keep and red pen lines on it. Everything is
/// in pixels of the full picture, so choosing another area later does not move the lines.
struct ShotMarkup: Equatable {
    let imageSize: CGSize
    private(set) var area: CGRect
    private(set) var strokes: [[CGPoint]] = []

    init(imageSize: CGSize) {
        self.imageSize = imageSize
        area = CGRect(origin: .zero, size: imageSize)
    }

    var bounds: CGRect { CGRect(origin: .zero, size: imageSize) }
    var isWhole: Bool { area == bounds }

    /// Looks equally thick on a small area and on the whole picture.
    var lineWidth: CGFloat { max(3, max(area.width, area.height) * 0.008) }

    /// The rectangle between two corners, cut at the edges. nil for a tap or a slip of the finger.
    func area(from start: CGPoint, to end: CGPoint) -> CGRect? {
        let rect = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        ).intersection(bounds)
        let smallest = max(imageSize.width, imageSize.height) * 0.03
        guard !rect.isNull, rect.width >= smallest, rect.height >= smallest else { return nil }
        return rect.integral.intersection(bounds)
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

/// Places a part of the picture in a view, as large as it fits, and converts points both ways.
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
