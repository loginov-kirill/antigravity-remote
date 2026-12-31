import CoreImage
import SwiftUI
import UIKit
#if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
import ScreenCaptureKit
#endif

/// One picture of another app on this iPad. The system asks what to share every time, an app cannot
/// skip that question. Needs iPadOS 27, older systems keep the photo picker.
@MainActor
enum ScreenGrab {
    enum Outcome {
        case image(UIImage)
        case cancelled
        case failed(String)
    }

    static var isAvailable: Bool {
        #if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
        if #available(iOS 27.0, *) { return SCContentSharingPicker.shared.isAvailable }
        #endif
        return false
    }

    static func take() async -> Outcome {
        #if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
        if #available(iOS 27.0, *) { return await ScreenGrabber().take() }
        #endif
        return .failed("Screen capture needs iPadOS 27")
    }
}

#if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
/// Opens the system picker, runs a stream until the picture settles, and stops it again.
@available(iOS 27.0, *)
private final class ScreenGrabber: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    /// Everything below is only touched on this queue.
    private let queue = DispatchQueue(label: "ScreenGrabber")
    private var continuation: CheckedContinuation<ScreenGrab.Outcome, Never>?
    private var stream: SCStream?
    private var latest: UIImage?

    /// The first frames can still show the system picker closing.
    private static let settleTime: TimeInterval = 0.8
    private static let timeout: TimeInterval = 8

    @MainActor
    func take() async -> ScreenGrab.Outcome {
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        picker.isActive = true
        let outcome = await withCheckedContinuation { continuation in
            queue.async { self.continuation = continuation }
            picker.present()
        }
        picker.remove(self)
        picker.isActive = false
        return outcome
    }

    private func finish(_ outcome: ScreenGrab.Outcome) {
        guard let continuation else { return }
        self.continuation = nil
        let running = stream
        stream = nil
        // Stopping a stream that ended by itself reports an error nobody needs.
        running?.stopCapture { _ in }
        continuation.resume(returning: outcome)
    }

    // MARK: Picker

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        queue.async { self.finish(.cancelled) }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        queue.async { self.finish(.failed(error.localizedDescription)) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        queue.async { self.start(filter) }
    }

    // MARK: Stream

    private func start(_ filter: SCContentFilter) {
        guard continuation != nil, stream == nil else { return }
        // Left alone, the size is the native one of whatever was picked.
        let new = SCStream(filter: filter, configuration: SCStreamConfiguration(), delegate: self)
        do {
            try new.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            finish(.failed(error.localizedDescription))
            return
        }
        stream = new
        new.startCapture { error in
            guard let error else { return }
            self.queue.async { self.finish(.failed(error.localizedDescription)) }
        }
        queue.asyncAfter(deadline: .now() + Self.timeout) {
            self.finish(self.latest.map { .image($0) } ?? .failed("The screen sent no picture"))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, continuation != nil, let image = Self.image(from: sampleBuffer) else { return }
        let isFirst = latest == nil
        latest = image
        guard isFirst else { return }
        // A still page sends no second frame, so the wait runs on a timer and not on frames.
        queue.asyncAfter(deadline: .now() + Self.settleTime) {
            if let latest = self.latest { self.finish(.image(latest)) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.finish(self.latest.map { .image($0) } ?? .failed(error.localizedDescription)) }
    }

    private static let context = CIContext()

    /// nil for the messages without a new picture. The result is upright, one point per pixel.
    private static func image(from buffer: CMSampleBuffer) -> UIImage? {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let info = attachments?.first ?? [:]
        if let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete, status != .started {
            return nil
        }
        guard let pixels = buffer.imageBuffer else { return nil }
        let turn = (info[.videoOrientation] as? NSNumber).flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        let picture = CIImage(cvPixelBuffer: pixels).oriented(turn)
        return context.createCGImage(picture, from: picture.extent).map { UIImage(cgImage: $0) }
    }
}
#endif
