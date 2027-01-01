import Foundation
import UIKit
import Vision
import WebKit

// MARK: - Browser Address-Bar OCR Detector (Safari & Chrome)

enum SiteAddressBarDetector {
    /// Reads the top and bottom browser chrome strips of a screenshot to find the active website URL
    /// when the system shortcut did not pass one directly (for example from Chrome).
    static func detectURL(in image: UIImage) async -> URL? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 120, height >= 200 else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let bandHeight = max(80, Int(Double(height) * 0.18))
            let topRect = CGRect(x: 0, y: 0, width: width, height: min(height, bandHeight))
            let bottomRect = CGRect(x: 0, y: max(0, height - bandHeight), width: width, height: min(height, bandHeight))

            var lines: [String] = []
            for rect in [topRect, bottomRect] {
                guard let cropped = cgImage.cropping(to: rect) else { continue }
                lines.append(contentsOf: recognizeLines(in: cropped))
            }
            return SiteShotContext.extractAddressBarURL(from: lines)
        }.value
    }

    private static func recognizeLines(in cgImage: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
}

// MARK: - Tile-Stitched Full-Page Mobile Web Snapshotter

@MainActor
enum FullPageWebSnapshotter {
    private static let viewportWidth: CGFloat = 393
    private static let viewportHeight: CGFloat = 852
    private static let pixelScale: CGFloat = 2
    private static let maxTiles = 10

    static func capture(
        url: URL,
        onProgress: @MainActor @escaping (String) -> Void = { _ in }
    ) async -> Result<UIImage, ChromeShotProblem> {
        let runner = SnapshotRunner(
            viewportSize: CGSize(width: viewportWidth, height: viewportHeight),
            pixelScale: pixelScale,
            maxTiles: maxTiles
        )
        return await runner.run(url: url, onProgress: onProgress)
    }
}

@MainActor
private final class SnapshotRunner: NSObject, WKNavigationDelegate {
    private let viewportSize: CGSize
    private let pixelScale: CGFloat
    private let maxTiles: Int

    private var navigationContinuation: CheckedContinuation<Error?, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(viewportSize: CGSize, pixelScale: CGFloat, maxTiles: Int) {
        self.viewportSize = viewportSize
        self.pixelScale = pixelScale
        self.maxTiles = maxTiles
        super.init()
    }

    func run(
        url: URL,
        onProgress: @MainActor @escaping (String) -> Void
    ) async -> Result<UIImage, ChromeShotProblem> {
        onProgress("Loading full page…")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true

        let container = UIView(frame: CGRect(x: -5000, y: 0, width: viewportSize.width, height: viewportSize.height))
        container.clipsToBounds = true
        container.isUserInteractionEnabled = false
        container.alpha = 0.01

        let webView = WKWebView(frame: CGRect(origin: .zero, size: viewportSize), configuration: config)
        webView.navigationDelegate = self
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        container.addSubview(webView)

        let hostWindow = Self.activeHostWindow()
        hostWindow?.addSubview(container)
        defer {
            timeoutTask?.cancel()
            webView.stopLoading()
            webView.navigationDelegate = nil
            container.removeFromSuperview()
        }

        let navError: Error? = await withCheckedContinuation { continuation in
            self.navigationContinuation = continuation
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 11_000_000_000)
                self?.finishNavigation(error: nil)
            }
            let request = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 12)
            webView.load(request)
        }

        if let navError {
            let nsErr = navError as NSError
            if nsErr.code != NSURLErrorCancelled {
                return .failure(ChromeShotProblem(message: "Could not load \(url.host ?? "the page"): \(navError.localizedDescription)"))
            }
        }

        // Give web fonts, CSS animations, and hero images a moment to settle.
        try? await Task.sleep(nanoseconds: 420_000_000)

        // Expand lazy-loaded sections briefly and measure true document height.
        let totalHeight = await measureScrollHeight(in: webView)
        let clampedHeight = min(max(viewportSize.height, totalHeight), viewportSize.height * CGFloat(maxTiles))
        let tileCount = max(1, Int(ceil(clampedHeight / viewportSize.height)))

        var tiles: [(image: UIImage, heightPoints: CGFloat)] = []
        tiles.reserveCapacity(tileCount)

        for index in 0..<tileCount {
            if tileCount > 1 {
                onProgress("Capturing full page (\(index + 1)/\(tileCount))…")
            }
            let remaining = clampedHeight - CGFloat(index) * viewportSize.height
            let sliceHeight = min(viewportSize.height, max(1, remaining))
            let targetScrollY = max(0, min(CGFloat(index) * viewportSize.height, clampedHeight - sliceHeight))
            let actualCropTop = (CGFloat(index) * viewportSize.height) - targetScrollY

            if index == 1 {
                await hideFixedOverlaysForScrollingTiles(in: webView)
            }

            await scrollTo(y: targetScrollY, in: webView)
            try? await Task.sleep(nanoseconds: index == 0 ? 120_000_000 : 150_000_000)

            let snapRect = CGRect(
                x: 0,
                y: actualCropTop,
                width: viewportSize.width,
                height: sliceHeight
            )
            guard let tileImage = await takeTileSnapshot(of: webView, rect: snapRect) else {
                if tiles.isEmpty {
                    return .failure(ChromeShotProblem(message: "Could not render the full web page"))
                }
                break
            }
            tiles.append((tileImage, sliceHeight))
        }

        guard !tiles.isEmpty else {
            return .failure(ChromeShotProblem(message: "The page produced an empty image"))
        }

        onProgress("Stitching full page…")
        let pixelWidth = round(viewportSize.width * pixelScale)
        let capturedTiles = tiles
        let scale = pixelScale

        let stitched = await Task.detached(priority: .userInitiated) { () -> UIImage in
            let totalPixelHeight = capturedTiles.reduce(CGFloat(0)) { $0 + round($1.heightPoints * scale) }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let size = CGSize(width: max(1, pixelWidth), height: max(1, totalPixelHeight))
            return UIGraphicsImageRenderer(size: size, format: format).image { _ in
                var cursorY: CGFloat = 0
                for tile in capturedTiles {
                    let tilePixelHeight = round(tile.heightPoints * scale)
                    tile.image.draw(in: CGRect(x: 0, y: cursorY, width: size.width, height: tilePixelHeight))
                    cursorY += tilePixelHeight
                }
            }
        }.value

        return .success(stitched)
    }

    private func finishNavigation(error: Error?) {
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(returning: error)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            self?.finishNavigation(error: nil)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.finishNavigation(error: error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            self?.finishNavigation(error: error)
        }
    }

    // MARK: - Page Scripting Helpers

    private func measureScrollHeight(in webView: WKWebView) async -> CGFloat {
        let js = """
        (() => {
          const doc = document.documentElement;
          const body = document.body;
          return Math.max(
            window.innerHeight || 0,
            doc ? doc.scrollHeight : 0,
            doc ? doc.offsetHeight : 0,
            body ? body.scrollHeight : 0,
            body ? body.offsetHeight : 0
          );
        })()
        """
        if let num = (try? await webView.evaluateJavaScript(js)) as? NSNumber {
            return CGFloat(truncating: num)
        }
        return max(viewportSize.height, webView.scrollView.contentSize.height)
    }

    private func scrollTo(y: CGFloat, in webView: WKWebView) async {
        _ = try? await webView.evaluateJavaScript("window.scrollTo(0, \(Int(round(y)))); true;")
        webView.scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
    }

    /// Prevents sticky navbars, floating chat bubbles, and fixed banners from repeating on every tile.
    private func hideFixedOverlaysForScrollingTiles(in webView: WKWebView) async {
        let js = """
        (() => {
          for (const el of document.querySelectorAll('*')) {
            const pos = getComputedStyle(el).position;
            if (pos === 'fixed' || pos === 'sticky') {
              const r = el.getBoundingClientRect();
              if (r.height < window.innerHeight * 0.65) {
                el.style.setProperty('visibility', 'hidden', 'important');
              }
            }
          }
          return true;
        })()
        """
        _ = try? await webView.evaluateJavaScript(js)
    }

    private func takeTileSnapshot(of webView: WKWebView, rect: CGRect) async -> UIImage? {
        let cfg = WKSnapshotConfiguration()
        cfg.rect = rect
        cfg.snapshotWidth = NSNumber(value: Int(round(rect.width * pixelScale)))
        cfg.afterScreenUpdates = true
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: cfg) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private static func activeHostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        return active?.keyWindow ?? active?.windows.first
    }
}
