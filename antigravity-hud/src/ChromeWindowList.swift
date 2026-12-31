import Foundation

/// One Chrome window as the window server reports it.
struct ChromeWindowCandidate: Equatable {
    let id: UInt32
    let title: String
    let width: Double
    let height: Double
    let isOnScreen: Bool
    /// 0 is the front window.
    let depth: Int
    /// A Chrome that an agent drives over the debugging port, not the one the user browses in.
    let isAgent: Bool
}

/// Which Chrome windows the iPad can pick from. Pure, so `make test-swift` covers it.
enum ChromeWindowList {
    static let limit = 12

    /// Chrome owns many helper windows (tab strips, tooltips, drag images). A page window is large
    /// and has a title. The user's own Chrome comes first, then whatever is visible and in front.
    static func pickable(_ windows: [ChromeWindowCandidate]) -> [ChromeWindowCandidate] {
        let pages = windows.filter { $0.width >= 300 && $0.height >= 200 && !pageTitle($0.title).isEmpty }
        let sorted = pages.sorted { a, b in
            if a.isAgent != b.isAgent { return !a.isAgent }
            if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
            return a.depth < b.depth
        }
        return Array(sorted.prefix(limit))
    }

    /// "Pricing - Google Chrome - Work" becomes "Pricing".
    static func pageTitle(_ raw: String) -> String {
        var title = raw
        for separator in [" - Google Chrome", " \u{2013} Google Chrome", " \u{2014} Google Chrome"] {
            if let range = title.range(of: separator, options: .backwards) {
                title = String(title[..<range.lowerBound])
            }
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isAgentCommandLine(_ arguments: [String]) -> Bool {
        arguments.contains { $0.hasPrefix("--remote-debugging-port") || $0 == "--remote-debugging-pipe" }
    }

    /// Pixel size of a picture whose longer side stays within `maxSide`.
    static func pixelSize(width: Double, height: Double, scale: Double, maxSide: Double) -> (width: Int, height: Int) {
        let longest = max(width, height) * scale
        let factor = longest > maxSide ? scale * maxSide / longest : scale
        return (max(1, Int((width * factor).rounded())), max(1, Int((height * factor).rounded())))
    }
}
