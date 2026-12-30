import CoreGraphics
import Foundation

// The status widget: a strip that sits in the menu bar band and unfolds a list of sessions.
// The geometry and the settings live here, apart from AppKit, so they can be tested.

/// One status the widget counts, and one group of its list.
enum HudStatus: String, Sendable, Equatable, CaseIterable {
    case running
    case waiting
    case failed
    case finished

    /// Heading of the group in the list. The wording of the menu bar item.
    var title: String {
        switch self {
        case .running: return "Running"
        case .waiting: return "Waiting for you"
        case .failed: return "Failed"
        case .finished: return "Finished"
        }
    }

    /// Left to right in the strip: what is happening, what wants you, what is done.
    static let stripOrder: [HudStatus] = [.running, .waiting, .failed, .finished]

    /// Top to bottom in the list: what wants you first.
    static let listOrder: [HudStatus] = [.waiting, .failed, .running, .finished]
}

extension AttentionSummary {
    func rows(_ status: HudStatus) -> [SessionRow] {
        switch status {
        case .running: return running
        case .waiting: return waiting
        case .failed: return failed
        case .finished: return finished
        }
    }

    func count(_ status: HudStatus) -> Int {
        rows(status).count
    }

    /// Nothing is happening and nothing wants the user.
    var isQuiet: Bool { isEmpty && running.isEmpty }
}

/// Where the widget is docked.
enum HudEdge: String, Sendable, Equatable, CaseIterable {
    /// In the menu bar band, beside the notch.
    case menuBar
    /// Just above the Dock, in the middle of the screen.
    case bottom

    /// What its menu item says.
    var title: String {
        switch self {
        case .menuBar: return "In the menu bar"
        case .bottom: return "At the bottom"
        }
    }
}

/// The parts of a screen the placement needs. Filled in from an NSScreen by the controller.
struct HudScreen: Sendable, Equatable {
    /// The whole screen, menu bar band included.
    var frame: CGRect
    /// Top of the area ordinary windows get: the band is what is left above it.
    var visibleTop: CGFloat
    /// Bottom of the area ordinary windows get, so the list stops above the Dock.
    var visibleBottom: CGFloat
    /// Right edge of the menu bar room left of the notch, when this screen has one.
    var notchLeft: CGFloat?
    /// Left edge of the menu bar room right of the notch.
    var notchRight: CGFloat?

    init(
        frame: CGRect,
        visibleTop: CGFloat,
        visibleBottom: CGFloat,
        notchLeft: CGFloat? = nil,
        notchRight: CGFloat? = nil
    ) {
        self.frame = frame
        self.visibleTop = visibleTop
        self.visibleBottom = visibleBottom
        self.notchLeft = notchLeft
        self.notchRight = notchRight
    }

    /// Height of the menu bar band. Zero while the menu bar is hidden.
    var bandHeight: CGFloat { max(0, frame.maxY - visibleTop) }

    var hasNotch: Bool { notchLeft != nil && notchRight != nil }
}

/// Where the strip and the list sit. Pure geometry.
enum HudPlacement {
    static let stripHeight: CGFloat = 20
    /// Between the strip and the list under it.
    static let gap: CGFloat = 6
    /// Kept free at the edges of the screen.
    static let inset: CGFloat = 6
    /// Kept free around the notch.
    static let notchMargin: CGFloat = 8

    /// Top edge of the strip, placed so it reads as part of the menu bar.
    static func stripTop(on screen: HudScreen) -> CGFloat {
        let band = screen.bandHeight
        // The menu bar is hidden, in full screen for instance. Stay just under the top edge.
        guard band >= 20 else { return screen.frame.maxY - 2 }
        // A notched band is 38pt tall and its text sits lower than the middle.
        let center = band >= 30 ? screen.frame.maxY - 19 : screen.visibleTop + band / 2
        return min(screen.frame.maxY - 1, (center + stripHeight / 2).rounded())
    }

    /// Where the strip sits until the user drags it: beside the notch in the menu bar, and in the
    /// middle of the screen at the bottom or on a display without a notch.
    static func defaultCenterX(width: CGFloat, edge: HudEdge, on screen: HudScreen) -> CGFloat {
        guard edge == .menuBar, let notchLeft = screen.notchLeft else { return screen.frame.midX }
        return notchLeft - notchMargin - width / 2
    }

    /// The strip, centered on `centerX`, kept on the screen and out of the notch.
    static func stripFrame(width: CGFloat, centerX: CGFloat, edge: HudEdge, on screen: HudScreen) -> CGRect {
        var minX = centerX - width / 2
        if edge == .menuBar, let left = screen.notchLeft, let right = screen.notchRight,
           minX < right, minX + width > left {
            // The notch is no place for a window: step aside to the nearer shoulder.
            minX = centerX <= (left + right) / 2 ? left - notchMargin - width : right + notchMargin
        }
        minX = min(max(screen.frame.minX + inset, minX), screen.frame.maxX - width - inset)
        let minY = edge == .menuBar ? stripTop(on: screen) - stripHeight : screen.visibleBottom + inset
        return CGRect(x: minX.rounded(), y: minY.rounded(), width: width, height: stripHeight)
    }

    /// How tall the list may grow next to the strip. It hangs below a strip in the menu bar and
    /// stands on one at the bottom, so the room is what is left towards the other edge.
    static func room(from strip: CGRect, edge: HudEdge, on screen: HudScreen) -> CGFloat {
        switch edge {
        case .menuBar: return max(0, strip.minY - gap - screen.visibleBottom - inset)
        case .bottom: return max(0, screen.visibleTop - inset - strip.maxY - gap)
        }
    }

    /// The list keeps to the side the strip leans to, so one near an edge of the screen does not
    /// push the list off it. A strip near the middle carries the list centered under it.
    static func listFrame(from strip: CGRect, width: CGFloat, height: CGFloat, edge: HudEdge, on screen: HudScreen) -> CGRect {
        var minX: CGFloat
        if abs(strip.midX - screen.frame.midX) < screen.frame.width / 6 {
            minX = strip.midX - width / 2
        } else {
            minX = strip.midX > screen.frame.midX ? strip.maxX - width : strip.minX
        }
        minX = min(max(screen.frame.minX + inset, minX), screen.frame.maxX - width - inset)
        let tall = min(height, room(from: strip, edge: edge, on: screen))
        let minY = edge == .menuBar ? strip.minY - gap - tall : strip.maxY + gap
        return CGRect(x: minX.rounded(), y: minY.rounded(), width: width, height: tall.rounded())
    }
}

/// The small part of UserDefaults the widget needs, so the settings can be tested in memory.
protocol HudStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: HudStore {}

/// What the user chose about the widget. It lives on this Mac, not in the daemon.
struct HudPreferences: Sendable, Equatable {
    static let visibleKey = "PodHudVisible"
    static let pinnedKey = "PodHudPinned"
    static let edgeKey = "PodHudEdge"

    /// The widget is on unless it was turned off.
    var isVisible = true
    /// The list stays open without hovering.
    var isPinned = false
    /// Which edge of the screen the strip is docked to.
    var edge = HudEdge.bottom
    /// Middle of the strip in screen coordinates, once the user has dragged it. Each edge keeps
    /// the place it was given, so moving between them is not a surprise.
    var centers: [HudEdge: Double] = [:]

    init(isVisible: Bool = true, isPinned: Bool = false, edge: HudEdge = .bottom, centers: [HudEdge: Double] = [:]) {
        self.isVisible = isVisible
        self.isPinned = isPinned
        self.edge = edge
        self.centers = centers
    }

    /// Where the strip was left on the edge it is docked to.
    var centerX: Double? { centers[edge] }

    static func read(from store: HudStore) -> HudPreferences {
        var centers: [HudEdge: Double] = [:]
        for edge in HudEdge.allCases {
            centers[edge] = store.object(forKey: centerKey(edge)) as? Double
        }
        return HudPreferences(
            isVisible: store.object(forKey: visibleKey) as? Bool ?? true,
            isPinned: store.object(forKey: pinnedKey) as? Bool ?? false,
            edge: (store.object(forKey: edgeKey) as? String).flatMap(HudEdge.init(rawValue:)) ?? .bottom,
            centers: centers
        )
    }

    func write(to store: HudStore) {
        store.set(isVisible, forKey: HudPreferences.visibleKey)
        store.set(isPinned, forKey: HudPreferences.pinnedKey)
        store.set(edge.rawValue, forKey: HudPreferences.edgeKey)
        for edge in HudEdge.allCases {
            store.set(centers[edge], forKey: HudPreferences.centerKey(edge))
        }
    }

    static func centerKey(_ edge: HudEdge) -> String {
        switch edge {
        case .menuBar: return "PodHudCenterX"
        case .bottom: return "PodHudBottomCenterX"
        }
    }
}
