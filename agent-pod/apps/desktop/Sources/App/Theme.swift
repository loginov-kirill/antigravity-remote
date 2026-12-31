import AppKit

/// Colours shared by the native views. They match the web app so the two blend into one window.
enum Theme {
    /// #262624, the page background of the web app in its dark theme.
    static let background = NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 36 / 255, alpha: 1)
    /// #6ea3e8
    static let blue = NSColor(srgbRed: 110 / 255, green: 163 / 255, blue: 232 / 255, alpha: 1)
    /// #e6b450
    static let amber = NSColor(srgbRed: 230 / 255, green: 180 / 255, blue: 80 / 255, alpha: 1)
    /// #8fb573
    static let green = NSColor(srgbRed: 143 / 255, green: 181 / 255, blue: 115 / 255, alpha: 1)

    /// #faf9f5, #c2c0b6 and #9c9a92: the three text levels of the web app.
    static let primaryText = NSColor(srgbRed: 250 / 255, green: 249 / 255, blue: 245 / 255, alpha: 1)
    static let secondaryText = NSColor(srgbRed: 194 / 255, green: 192 / 255, blue: 182 / 255, alpha: 1)
    static let tertiaryText = NSColor(srgbRed: 156 / 255, green: 154 / 255, blue: 146 / 255, alpha: 1)

    /// The phase colours of the web app: #d97757, #e6b450, #ea4f4b, #8fb573 and #85837b.
    static let running = NSColor(srgbRed: 217 / 255, green: 119 / 255, blue: 87 / 255, alpha: 1)
    static let waiting = amber
    static let failed = NSColor(srgbRed: 234 / 255, green: 79 / 255, blue: 75 / 255, alpha: 1)
    static let finished = green
    static let idle = NSColor(srgbRed: 133 / 255, green: 131 / 255, blue: 123 / 255, alpha: 1)

    static func color(for status: HudStatus) -> NSColor {
        switch status {
        case .running: return running
        case .waiting: return waiting
        case .failed: return failed
        case .finished: return finished
        }
    }

    /// The surfaces of the status widget: #30302e over the desktop, with the border of the web app.
    static let widgetSurface = NSColor(srgbRed: 48 / 255, green: 48 / 255, blue: 46 / 255, alpha: 0.97)
    static let widgetBorder = NSColor(srgbRed: 222 / 255, green: 220 / 255, blue: 209 / 255, alpha: 0.18)
    static let widgetHighlight = NSColor(srgbRed: 222 / 255, green: 220 / 255, blue: 209 / 255, alpha: 0.09)
}

/// The whistle of the app icon, drawn in code in the 64 unit space of `icon.svg`.
enum BrandGlyph {
    /// The part of the icon the drawing covers: the plate's empty margin is left out.
    private static let bounds = CGRect(x: 7, y: 7.5, width: 50, height: 53)

    /// Not tied to the main actor: AppKit may draw a menu bar image on whatever thread it likes.
    /// - Parameter dots: Colours of the three dots of sound. Empty draws the whistle alone.
    static func draw(in rect: CGRect, whistle: NSColor, dots: [NSColor], outlined: Bool = false) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let source = dots.isEmpty ? CGRect(x: 7, y: 24, width: 50, height: 37) : bounds
        let unit = min(rect.width / source.width, rect.height / source.height)
        context.saveGState()
        // The SVG counts downwards from the top left corner.
        context.translateBy(x: rect.midX - source.midX * unit, y: rect.midY + source.midY * unit)
        context.scaleBy(x: unit, y: -unit)
        for (color, dot) in zip(dots, [(14.8, 18.6, 3.4), (26.2, 12.6, 4.4), (38.8, 15.7, 5.4)]) {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: dot.0 - dot.2, y: dot.1 - dot.2, width: dot.2 * 2, height: dot.2 * 2))
        }
        context.translateBy(x: 32, y: 36)
        context.rotate(by: -16 * .pi / 180)
        context.translateBy(x: -31.6, y: -29.6)
        let mouthpiece = CGPath(roundedRect: CGRect(x: 9, y: 22.5, width: 30, height: 14), cornerWidth: 3, cornerHeight: 3, transform: nil)
        let body = mouthpiece.union(CGPath(ellipseIn: CGRect(x: 25, y: 22.5, width: 29, height: 29), transform: nil))
        if outlined {
            context.setStrokeColor(whistle.cgColor)
            context.setLineWidth(1.2 / unit)
            context.addPath(body)
            context.strokePath()
        } else {
            let slit = CGMutablePath()
            slit.addLines(between: [CGPoint(x: 26.6, y: 21.9), CGPoint(x: 32, y: 21.9), CGPoint(x: 29.3, y: 29.8), CGPoint(x: 23.9, y: 29.8)])
            slit.closeSubpath()
            let hole = CGPath(ellipseIn: CGRect(x: 33.8, y: 31.3, width: 11.4, height: 11.4), transform: nil)
            context.setFillColor(whistle.cgColor)
            context.addPath(body.subtracting(slit).subtracting(hole))
            context.fillPath()
        }
        context.restoreGState()
    }
}

/// The mark of the status widget: the whistle and its three dots.
final class BrandMarkView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        BrandGlyph.draw(in: bounds, whistle: Theme.primaryText, dots: [Theme.blue, Theme.amber, Theme.green])
    }
}
