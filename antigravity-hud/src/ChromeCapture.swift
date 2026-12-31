import AppKit
import Darwin
import ScreenCaptureKit

/// Pictures of the Chrome windows on this Mac, for the screenshot button on the iPad.
enum ChromeCapture {
    enum Failure: Error {
        case noPermission
        case windowGone
        case failed(String)

        var message: String {
            switch self {
            case .noPermission:
                return "Allow \(ProductName.notchApp) on your Mac: System Settings, Privacy & Security, Screen Recording"
            case .windowGone:
                return "That Chrome window is closed"
            case .failed(let reason):
                return "Could not take the screenshot: \(reason)"
            }
        }
    }

    struct Window {
        let id: UInt32
        let title: String
        let isAgent: Bool
        let thumbnail: Data?
    }

    private static let bundleId = "com.google.Chrome"

    static func windows() async throws -> [Window] {
        let open = try await chromeWindows()
        let depths = windowDepths()
        var agentByPid: [pid_t: Bool] = [:]
        let candidates = open.map { window -> ChromeWindowCandidate in
            let pid = window.owningApplication?.processID ?? 0
            let isAgent = agentByPid[pid] ?? ChromeWindowList.isAgentCommandLine(commandLine(of: pid))
            agentByPid[pid] = isAgent
            return ChromeWindowCandidate(
                id: window.windowID,
                title: window.title ?? "",
                width: window.frame.width,
                height: window.frame.height,
                isOnScreen: window.isOnScreen,
                depth: depths[window.windowID] ?? .max,
                isAgent: isAgent
            )
        }

        var result: [Window] = []
        for candidate in ChromeWindowList.pickable(candidates) {
            guard let window = open.first(where: { $0.windowID == candidate.id }) else { continue }
            // One window that cannot be drawn must not hide the others.
            let thumbnail = try? await jpeg(of: window, maxSide: 360, quality: 0.6)
            result.append(Window(
                id: candidate.id,
                title: ChromeWindowList.pageTitle(candidate.title),
                isAgent: candidate.isAgent,
                thumbnail: thumbnail
            ))
        }
        return result
    }

    static func image(windowId: UInt32) async throws -> Data {
        guard let window = try await chromeWindows().first(where: { $0.windowID == windowId }) else {
            throw Failure.windowGone
        }
        return try await jpeg(of: window, maxSide: 2400, quality: 0.85)
    }

    private static func chromeWindows() async throws -> [SCWindow] {
        guard CGPreflightScreenCaptureAccess() else {
            // Shows the system question once and puts the app on the list in System Settings.
            CGRequestScreenCaptureAccess()
            throw Failure.noPermission
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            return content.windows.filter { $0.owningApplication?.bundleIdentifier == bundleId && $0.windowLayer == 0 }
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
    }

    private static func jpeg(of window: SCWindow, maxSide: Double, quality: Double) async throws -> Data {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let size = ChromeWindowList.pixelSize(
            width: filter.contentRect.width,
            height: filter.contentRect.height,
            scale: Double(filter.pointPixelScale),
            maxSide: maxSide
        )
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
        guard let data = NSBitmapImageRep(cgImage: image)
            .representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            throw Failure.failed("the picture could not be encoded")
        }
        return data
    }

    /// The window server lists windows front to back.
    private static func windowDepths() -> [UInt32: Int] {
        let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var depths: [UInt32: Int] = [:]
        for (index, info) in list.enumerated() {
            if let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                depths[number] = index
            }
        }
        return depths
    }

    private static func commandLine(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        // Layout: argument count, executable path, zero padding, then the arguments. The environment
        // follows them and is never read.
        let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let strings = buffer[MemoryLayout<Int32>.size..<size].split(separator: 0, omittingEmptySubsequences: true)
        return strings.dropFirst().prefix(max(0, count)).map { String(decoding: $0, as: UTF8.self) }
    }
}
