import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

enum ShotTool: Equatable {
    case scroll
    case area
    case pen
}

/// A screenshot with an area to keep and red lines on it. Supports 1-finger red drawing, 2-finger
/// pinch-to-zoom and pan, full-width vertical scrolling on tall full-page captures, and Apple Pencil.
struct ShotEditor: View {
    let image: UIImage
    @Binding var markup: ShotMarkup
    @Binding var tool: ShotTool
    /// Alone on the screen, dropping the picture and closing are the same thing.
    var closes = false
    /// Off where the screen around the editor has its own Cancel.
    var showsDiscard = true
    let onDiscard: () -> Void

    private static let redPillColor = Color(red: 1.0, green: 0.20, blue: 0.20)

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let shown = tool == .area ? markup.bounds : markup.area
                let isTall = ShotViewport.prefersVerticalScroll(shown: shown, in: geo.size)
                InteractiveShotCanvas(
                    image: image,
                    markup: $markup,
                    tool: $tool,
                    containerSize: geo.size,
                    prefersVerticalScroll: isTall
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
                .accessibilityIdentifier("shot-canvas")
            }
            toolbar
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 6) {
            penButton
            toolButton("Scroll", "hand.draw", .scroll)
            toolButton("Area", "crop", .area)
            if !markup.isWhole {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    markup.selectAll()
                } label: {
                    Text("All")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AGYTheme.accent)
                        .padding(.horizontal, 10)
                        .frame(height: 38)
                        .background(AGYTheme.surfaceElevated, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset area to whole image")
            }
            Spacer(minLength: 0)
            iconButton("arrow.uturn.backward", "Undo line") {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                markup.undo()
            }
            .disabled(markup.strokes.isEmpty)
            .opacity(markup.strokes.isEmpty ? 0.38 : 1)
            if showsDiscard {
                iconButton(closes ? "xmark" : "trash", closes ? "Close" : "Discard screenshot", action: onDiscard)
            }
        }
    }

    private var penButton: some View {
        let isOn = tool == .pen
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tool = .pen
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isOn ? Color.white : Self.redPillColor)
                    .frame(width: 8, height: 8)
                Text("Red")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(isOn ? .white : AGYTheme.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(isOn ? Self.redPillColor : AGYTheme.surfaceElevated, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Red pen")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func toolButton(_ title: String, _ symbol: String, _ value: ShotTool) -> some View {
        let isOn = tool == value
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tool = value
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(isOn ? .black : AGYTheme.textPrimary)
                .padding(.horizontal, 11)
                .frame(height: 38)
                .background(isOn ? AGYTheme.accent : AGYTheme.surfaceElevated, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(AGYTheme.textPrimary)
                .frame(width: 38, height: 38)
                .background(AGYTheme.surfaceElevated, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Native Scrollable & Zoomable UIKit Canvas (Zero Gesture Conflict, Zero Bitmap Bloat)

private struct InteractiveShotCanvas: UIViewRepresentable {
    let image: UIImage
    @Binding var markup: ShotMarkup
    @Binding var tool: ShotTool
    let containerSize: CGSize
    let prefersVerticalScroll: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ShotScrollHostView {
        let host = ShotScrollHostView()
        host.scrollView.delegate = context.coordinator
        host.onCommitStroke = { points in
            context.coordinator.commitStroke(points)
        }
        host.onCommitArea = { rect in
            context.coordinator.commitArea(rect)
        }
        return host
    }

    func updateUIView(_ uiView: ShotScrollHostView, context: Context) {
        context.coordinator.parent = self
        uiView.configure(
            image: image,
            markup: markup,
            tool: tool,
            containerSize: containerSize,
            prefersVerticalScroll: prefersVerticalScroll
        )
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: InteractiveShotCanvas

        init(parent: InteractiveShotCanvas) {
            self.parent = parent
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView.superview as? ShotScrollHostView)?.canvasView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView.superview as? ShotScrollHostView)?.centerCanvasIfSmallerThanBounds()
        }

        func commitStroke(_ points: [CGPoint]) {
            guard !points.isEmpty else { return }
            parent.markup.add(points)
        }

        func commitArea(_ rect: CGRect) {
            parent.markup.select(rect)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeOut(duration: 0.18)) {
                parent.tool = .pen
            }
        }
    }
}

private final class ShotScrollHostView: UIView {
    let scrollView = UIScrollView()
    let canvasView = UIView()
    private let imageView = UIImageView()
    private let strokesLayer = CAShapeLayer()
    private let draftStrokeLayer = CAShapeLayer()
    private let areaShadeLayer = CAShapeLayer()
    private let areaBorderLayer = CAShapeLayer()

    private var drawGesture: ShotSingleTouchGestureRecognizer!

    var onCommitStroke: (([CGPoint]) -> Void)?
    var onCommitArea: ((CGRect) -> Void)?

    private var currentImage: UIImage?
    private var currentMarkup = ShotMarkup(imageSize: .zero)
    private var currentTool: ShotTool = .pen
    private var currentViewport = ShotViewport(shown: .zero, in: .zero)
    private var lastLayoutKey = LayoutKey(imageSize: .zero, shown: .zero, box: .zero, verticalScroll: false)

    private var dragStartPixel: CGPoint?
    private var draftAreaRect: CGRect?
    private var draftStrokePixels: [CGPoint] = []

    private struct LayoutKey: Equatable {
        let imageSize: CGSize
        let shown: CGRect
        let box: CGSize
        let verticalScroll: Bool
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.045, green: 0.049, blue: 0.060, alpha: 1.0)

        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        addSubview(scrollView)

        canvasView.backgroundColor = .clear
        scrollView.addSubview(canvasView)

        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        canvasView.addSubview(imageView)

        for layer in [strokesLayer, draftStrokeLayer] {
            layer.fillColor = nil
            layer.strokeColor = ShotRenderer.ink.cgColor
            layer.lineCap = .round
            layer.lineJoin = .round
            canvasView.layer.addSublayer(layer)
        }

        areaShadeLayer.fillRule = .evenOdd
        areaShadeLayer.fillColor = UIColor.black.withAlphaComponent(0.55).cgColor
        canvasView.layer.addSublayer(areaShadeLayer)

        areaBorderLayer.fillColor = nil
        areaBorderLayer.strokeColor = UIColor.white.cgColor
        areaBorderLayer.lineWidth = 2
        canvasView.layer.addSublayer(areaBorderLayer)

        let recognizer = ShotSingleTouchGestureRecognizer(target: self, action: #selector(handleDrawGesture(_:)))
        recognizer.shouldClaimTouch = { [weak self] touch in
            guard let self else { return false }
            if touch.type == .pencil { return true }
            return self.currentTool != .scroll
        }
        canvasView.addGestureRecognizer(recognizer)
        self.drawGesture = recognizer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if scrollView.frame != bounds {
            scrollView.frame = bounds
        }
    }

    func configure(
        image: UIImage,
        markup: ShotMarkup,
        tool: ShotTool,
        containerSize: CGSize,
        prefersVerticalScroll: Bool
    ) {
        let imageChanged = currentImage !== image
        currentImage = image
        currentMarkup = markup
        currentTool = tool

        // When drawing or selecting an area, 1 finger draws immediately while 2 fingers still pan and zoom.
        scrollView.panGestureRecognizer.minimumNumberOfTouches = (tool == .scroll) ? 1 : 2
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 2
        scrollView.alwaysBounceVertical = prefersVerticalScroll
        scrollView.showsVerticalScrollIndicator = prefersVerticalScroll

        let box = CGSize(width: max(1, containerSize.width), height: max(1, containerSize.height))
        scrollView.frame = CGRect(origin: .zero, size: box)

        let shown = tool == .area ? markup.bounds : markup.area
        let key = LayoutKey(imageSize: markup.imageSize, shown: shown, box: box, verticalScroll: prefersVerticalScroll)

        if imageChanged {
            imageView.image = image
        }

        if key != lastLayoutKey || imageChanged {
            lastLayoutKey = key
            scrollView.setZoomScale(1.0, animated: false)

            let port: ShotViewport
            if prefersVerticalScroll {
                port = ShotViewport(fittingWidthOf: shown, width: box.width, minHeight: box.height)
                let contentHeight = max(box.height, port.frame.maxY)
                canvasView.frame = CGRect(x: 0, y: 0, width: box.width, height: contentHeight)
                scrollView.contentSize = canvasView.frame.size
                scrollView.setContentOffset(.zero, animated: false)
            } else {
                port = ShotViewport(shown: shown, in: box)
                canvasView.frame = CGRect(origin: .zero, size: box)
                scrollView.contentSize = box
                scrollView.setContentOffset(.zero, animated: false)
            }
            currentViewport = port
            imageView.frame = port.frame
            applyContentsRect(shown: shown, fullBounds: markup.bounds)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        redrawVectorLayers()
        CATransaction.commit()
    }

    func centerCanvasIfSmallerThanBounds() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let insetX = max(0, (boundsSize.width - contentSize.width) * 0.5)
        let insetY = max(0, (boundsSize.height - contentSize.height) * 0.5)
        scrollView.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
    }

    private func applyContentsRect(shown: CGRect, fullBounds: CGRect) {
        guard fullBounds.width > 0, fullBounds.height > 0 else {
            imageView.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            return
        }
        imageView.layer.contentsRect = CGRect(
            x: shown.minX / fullBounds.width,
            y: shown.minY / fullBounds.height,
            width: shown.width / fullBounds.width,
            height: shown.height / fullBounds.height
        )
    }

    private func redrawVectorLayers() {
        let port = currentViewport
        let strokeWidth = max(2.2, currentMarkup.lineWidth * port.scale)
        strokesLayer.lineWidth = strokeWidth
        draftStrokeLayer.lineWidth = strokeWidth

        let committed = CGMutablePath()
        for stroke in currentMarkup.strokes where !stroke.isEmpty {
            committed.addPath(ShotRenderer.path(stroke.map { port.view(from: $0) }))
        }
        strokesLayer.path = committed

        if draftStrokePixels.isEmpty {
            draftStrokeLayer.path = nil
        } else {
            draftStrokeLayer.path = ShotRenderer.path(draftStrokePixels.map { port.view(from: $0) })
        }

        if currentTool == .area,
           let area = draftAreaRect ?? (currentMarkup.isWhole ? nil : currentMarkup.area) {
            let hole = port.view(from: area)
            let shade = CGMutablePath()
            shade.addRect(port.frame)
            shade.addRect(hole)
            areaShadeLayer.path = shade
            areaBorderLayer.path = CGPath(rect: hole, transform: nil)
        } else {
            areaShadeLayer.path = nil
            areaBorderLayer.path = nil
        }
    }

    @objc private func handleDrawGesture(_ gesture: ShotSingleTouchGestureRecognizer) {
        let port = currentViewport
        guard port.scale > 0 else { return }

        let activeTool: ShotTool = (gesture.isPencilTouch && currentTool == .scroll) ? .pen : currentTool

        switch gesture.state {
        case .began:
            let startLoc = gesture.startLocation
            guard port.frame.insetBy(dx: -8, dy: -8).contains(startLoc) else {
                gesture.state = .cancelled
                return
            }
            let startPixel = port.pixel(at: startLoc)
            switch activeTool {
            case .area:
                dragStartPixel = startPixel
                draftAreaRect = nil
            case .pen:
                draftStrokePixels = gesture.consumeSampleLocations().map { port.pixel(at: $0) }
                if draftStrokePixels.isEmpty { draftStrokePixels = [startPixel] }
            case .scroll:
                break
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            redrawVectorLayers()
            CATransaction.commit()

        case .changed:
            let samples = gesture.consumeSampleLocations()
            let currentLoc = samples.last ?? gesture.location(in: canvasView)
            switch activeTool {
            case .area:
                let start = dragStartPixel ?? port.pixel(at: gesture.startLocation)
                dragStartPixel = start
                draftAreaRect = currentMarkup.area(from: start, to: port.pixel(at: currentLoc))
            case .pen:
                for loc in samples {
                    draftStrokePixels.append(port.pixel(at: loc))
                }
            case .scroll:
                break
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            redrawVectorLayers()
            CATransaction.commit()

        case .ended:
            for loc in gesture.consumeSampleLocations() where activeTool == .pen {
                draftStrokePixels.append(port.pixel(at: loc))
            }
            let finishedArea = draftAreaRect
            let finishedStroke = draftStrokePixels
            dragStartPixel = nil
            draftAreaRect = nil
            draftStrokePixels = []
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            redrawVectorLayers()
            CATransaction.commit()

            if let area = finishedArea {
                onCommitArea?(area)
            } else if !finishedStroke.isEmpty {
                onCommitStroke?(finishedStroke)
            }

        case .cancelled, .failed:
            dragStartPixel = nil
            draftAreaRect = nil
            draftStrokePixels = []
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            redrawVectorLayers()
            CATransaction.commit()

        default:
            break
        }
    }
}

/// Immediate 1-touch recognizer that yields cleanly to 2-finger pan/pinch gestures and captures
/// coalesced 120Hz/240Hz touch samples for smooth curves.
private final class ShotSingleTouchGestureRecognizer: UIGestureRecognizer {
    var shouldClaimTouch: ((UITouch) -> Bool)?
    private(set) var startLocation: CGPoint = .zero
    private(set) var isPencilTouch = false

    private weak var trackedTouch: UITouch?
    private var bufferedLocations: [CGPoint] = []

    func consumeSampleLocations() -> [CGPoint] {
        let out = bufferedLocations
        bufferedLocations.removeAll(keepingCapacity: true)
        return out
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
        isPencilTouch = false
        bufferedLocations.removeAll(keepingCapacity: false)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let allTouches = event.touches(for: view ?? UIView()) ?? touches
        if allTouches.count > 1 || trackedTouch != nil {
            state = (state == .possible) ? .failed : .cancelled
            return
        }
        guard let touch = touches.first, shouldClaimTouch?(touch) == true else {
            state = .failed
            return
        }
        trackedTouch = touch
        isPencilTouch = (touch.type == .pencil)
        let loc = touch.location(in: view)
        startLocation = loc
        bufferedLocations = [loc]
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if (event.touches(for: view ?? UIView())?.count ?? 0) > 1 {
            state = .cancelled
            return
        }
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        let samples = event.coalescedTouches(for: tracked) ?? [tracked]
        for sample in samples {
            bufferedLocations.append(sample.location(in: view))
        }
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        let samples = event.coalescedTouches(for: tracked) ?? [tracked]
        for sample in samples {
            bufferedLocations.append(sample.location(in: view))
        }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        state = .cancelled
    }
}

// MARK: - Exporting Marked Screenshots

/// Draws the chosen area with the lines on it into the picture(s) that get sent.
enum ShotRenderer {
    static let ink = UIColor(red: 1, green: 0.16, blue: 0.16, alpha: 1)

    /// Expects a picture with one point per pixel, see `load`.
    static func jpeg(_ image: UIImage, _ markup: ShotMarkup) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let quality: CGFloat = markup.area.height > 3000 ? 0.80 : 0.88
        return UIGraphicsImageRenderer(size: markup.area.size, format: format).jpegData(withCompressionQuality: quality) { context in
            context.cgContext.translateBy(x: -markup.area.minX, y: -markup.area.minY)
            image.draw(in: markup.bounds)
            ink.setStroke()
            for stroke in markup.strokes {
                let path = UIBezierPath(cgPath: path(stroke))
                path.lineWidth = markup.lineWidth
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
        }
    }

    /// Exports the marked screenshot, plus an automatic 1:1 closeup crop when red markings sit on a
    /// tall full-page capture so vision models read fine UI text at full resolution.
    static func exportAttachments(
        _ image: UIImage,
        _ markup: ShotMarkup,
        isFullPage: Bool
    ) -> [(nameStem: String, data: Data)] {
        let ts = Int(Date().timeIntervalSince1970)
        let primaryStem = isFullPage ? "full_page_\(ts)" : "screenshot_\(ts)"
        var items: [(nameStem: String, data: Data)] = [(primaryStem, jpeg(image, markup))]

        if let closeupRect = markup.markedCropRect(padding: 220) {
            var closeupMarkup = markup
            closeupMarkup.select(closeupRect)
            items.append(("marked_region_\(ts)", jpeg(image, closeupMarkup)))
        }
        return items
    }

    /// Upright, one point per pixel, and not larger than a screen of any device.
    static func load(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            makeDownsampledThumbnail(from: data, maxPixelSize: 3200)
        }.value
    }

    /// Curves through the middle points take the corners out of a fast line.
    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            // A dot is a line to itself, the round cap makes it visible.
            path.addLine(to: points.last ?? first)
            return path
        }
        for index in 1..<(points.count - 1) {
            let point = points[index], next = points[index + 1]
            path.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}
