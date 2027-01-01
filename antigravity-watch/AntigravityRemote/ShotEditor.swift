import SwiftUI
import UIKit

enum ShotTool { case area, pen }

/// A screenshot with an area to keep and red lines on it. Works with a finger and with Apple Pencil.
struct ShotEditor: View {
    let image: UIImage
    @Binding var markup: ShotMarkup
    @Binding var tool: ShotTool
    /// Alone on the screen, dropping the picture and closing are the same thing.
    var closes = false
    let onDiscard: () -> Void

    @State private var dragStart: CGPoint?
    @State private var draftArea: CGRect?
    @State private var draftStroke: [CGPoint] = []

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                canvas(ShotViewport(shown: tool == .area ? markup.bounds : markup.area, in: geo.size))
            }
            toolbar
        }
    }

    // MARK: Picture

    private func canvas(_ port: ShotViewport) -> some View {
        ZStack {
            Canvas { context, _ in
                context.clip(to: Path(port.frame))
                context.draw(Image(uiImage: image), in: port.view(from: markup.bounds))
            }
            Canvas { context, _ in
                context.clip(to: Path(port.frame))
                drawStrokes(in: context, port)
                if tool == .area { drawArea(in: context, port) }
            }
        }
        .contentShape(Rectangle())
        .gesture(drag(port))
        .accessibilityElement()
        .accessibilityLabel(tool == .area ? "Screenshot. Drag to select an area" : "Screenshot. Draw to mark it")
        .accessibilityIdentifier("shot-canvas")
    }

    private func drawStrokes(in context: GraphicsContext, _ port: ShotViewport) {
        for stroke in markup.strokes + [draftStroke] where !stroke.isEmpty {
            context.stroke(
                Path(ShotRenderer.path(stroke.map { port.view(from: $0) })),
                with: .color(Color(uiColor: ShotRenderer.ink)),
                style: StrokeStyle(lineWidth: markup.lineWidth * port.scale, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func drawArea(in context: GraphicsContext, _ port: ShotViewport) {
        guard let area = draftArea ?? (markup.isWhole ? nil : markup.area) else { return }
        let hole = port.view(from: area)
        var shade = Path(port.frame)
        shade.addRect(hole)
        context.fill(shade, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
        context.stroke(Path(hole), with: .color(.white), lineWidth: 2)
    }

    private func drag(_ port: ShotViewport) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let point = port.pixel(at: value.location)
                switch tool {
                case .area:
                    let start = dragStart ?? port.pixel(at: value.startLocation)
                    dragStart = start
                    draftArea = markup.area(from: start, to: point)
                case .pen:
                    // A touch that starts beside the picture is not a line on it.
                    guard !draftStroke.isEmpty || port.frame.contains(value.startLocation) else { return }
                    draftStroke.append(point)
                }
            }
            .onEnded { _ in
                if let area = draftArea {
                    markup.select(area)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeOut(duration: 0.2)) { tool = .pen }
                }
                markup.add(draftStroke)
                dragStart = nil
                draftArea = nil
                draftStroke = []
            }
    }

    // MARK: Tools

    private var toolbar: some View {
        HStack(spacing: 8) {
            toolButton("Area", "crop", .area)
            toolButton("Pen", "pencil.tip", .pen)
            Spacer(minLength: 0)
            iconButton("arrow.uturn.backward", "Undo line") { markup.undo() }
                .disabled(markup.strokes.isEmpty)
                .opacity(markup.strokes.isEmpty ? 0.4 : 1)
            iconButton(closes ? "xmark" : "trash", closes ? "Close" : "Discard screenshot", action: onDiscard)
        }
    }

    private func toolButton(_ title: String, _ symbol: String, _ value: ShotTool) -> some View {
        let isOn = tool == value
        return Button {
            tool = value
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isOn ? .black : AGYTheme.textPrimary)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(isOn ? AGYTheme.accent : AGYTheme.surfaceElevated, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(AGYTheme.textPrimary)
                .frame(width: 40, height: 40)
                .background(AGYTheme.surfaceElevated, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Draws the chosen area with the lines on it into the picture that gets sent.
enum ShotRenderer {
    static let ink = UIColor(red: 1, green: 0.16, blue: 0.16, alpha: 1)

    /// Expects a picture with one point per pixel, see `load`.
    static func jpeg(_ image: UIImage, _ markup: ShotMarkup) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: markup.area.size, format: format).jpegData(withCompressionQuality: 0.88) { context in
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
