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

/// The three dots of the app icon, drawn in code.
final class BrandDotsView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 56, height: 50) }

    override func draw(_ dirtyRect: NSRect) {
        let unit = min(bounds.width / 56, bounds.height / 50)
        let diameter = 18 * unit
        let dots: [(NSColor, CGFloat, CGFloat)] = [
            (Theme.blue, 6, 28),
            (Theme.amber, 32, 28),
            (Theme.green, 19, 4),
        ]
        for (color, x, y) in dots {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x * unit, y: y * unit, width: diameter, height: diameter)).fill()
        }
    }
}
