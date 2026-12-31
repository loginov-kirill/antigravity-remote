import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension View {
    /// Accepts photos, files, links and selected text dragged in from other apps, iPad only. Items
    /// arrive one by one, in the order they were dragged.
    @ViewBuilder
    func acceptsAttachmentDrop(
        accent: Color,
        onAttachment: @escaping @MainActor (PendingAttachment) -> Void,
        onText: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            modifier(AttachmentDropModifier(accent: accent, onAttachment: onAttachment, onText: onText, onError: onError))
        } else {
            self
        }
    }
}

private struct AttachmentDropModifier: ViewModifier {
    let accent: Color
    let onAttachment: @MainActor (PendingAttachment) -> Void
    let onText: @MainActor (String) -> Void
    let onError: @MainActor (String) -> Void

    @State private var target: DropTarget?

    func body(content: Content) -> some View {
        content
            .overlay {
                if let target {
                    // For files it has to take the hit: a text field underneath would swallow a dropped
                    // text file and paste its contents. Links and text pass through, so over the field
                    // they still land at the cursor. The tap is a way out should the system miss an exit.
                    AttachmentDropHighlight(accent: accent, target: target)
                        .contentShape(Rectangle())
                        .onTapGesture { self.target = nil }
                        .allowsHitTesting(target == .attachment)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: target)
            // Outside the overlay, so the highlight counts as part of the drop area.
            .onDrop(of: [.item], delegate: AttachmentDropDelegate(
                target: $target,
                onAttachment: onAttachment,
                onText: onText,
                onError: onError
            ))
    }
}

/// What the dragged items turn into.
private enum DropTarget {
    case attachment
    /// Links and selected text go into the message.
    case text
}

private struct AttachmentDropHighlight: View {
    let accent: Color
    let target: DropTarget

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(accent.opacity(0.10))
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent, style: StrokeStyle(lineWidth: 2.5, dash: [9, 6]))
            Label(target == .text ? "Drop to add to the message" : "Drop to attach", systemImage: target == .text ? "text.insert" : "paperclip")
                .font(.headline)
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(accent, in: Capsule())
                // Near the top, because the dragged item covers whatever is under the finger.
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 44)
        }
        .padding(8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("attachment-drop-highlight")
    }
}

private struct AttachmentDropDelegate: DropDelegate {
    @Binding var target: DropTarget?
    let onAttachment: @MainActor (PendingAttachment) -> Void
    let onText: @MainActor (String) -> Void
    let onError: @MainActor (String) -> Void

    private func accepted(_ info: DropInfo) -> [(provider: NSItemProvider, target: DropTarget)] {
        info.itemProviders(for: [.item]).compactMap { provider in
            DroppedItem.target(of: provider).map { (provider, $0) }
        }
    }

    func validateDrop(info: DropInfo) -> Bool { !accepted(info).isEmpty }

    func dropEntered(info: DropInfo) {
        let targets = accepted(info).map(\.target)
        target = targets.contains(.attachment) ? .attachment : targets.first
    }

    func dropExited(info: DropInfo) { target = nil }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        target = nil
        // The system grants access to the data only during this call, so every load starts right here.
        let loads = accepted(info).map { item in
            item.target == .text ? DroppedLoad.text(DroppedItem.startLoadingText(item.provider)) : .item(DroppedItem.startLoading(item.provider))
        }
        guard !loads.isEmpty else { return false }
        Task { @MainActor in
            for (index, load) in loads.enumerated() {
                switch load {
                case .item(let items):
                    for await item in items {
                        switch await item.makeAttachment(index: index) {
                        case .success(let attachment): onAttachment(attachment)
                        case .failure(let problem): onError(problem.message)
                        }
                    }
                case .text(let texts):
                    for await text in texts {
                        if let text { onText(text) } else { onError("Could not read the dropped text") }
                    }
                }
            }
        }
        return true
    }
}

private enum DroppedLoad {
    case item(AsyncStream<DroppedItem>)
    case text(AsyncStream<String?>)
}

private struct DropProblem: Error {
    let message: String
}

/// One dragged item, copied out of the source app.
private struct DroppedItem {
    let suggestedName: String?
    let type: UTType?
    let data: Result<Data, DropProblem>

    /// Links and selected text belong in the message, everything else is a file. Folders are refused.
    static func target(of provider: NSItemProvider) -> DropTarget? {
        guard let type = contentType(of: provider), !type.conforms(to: .directory) else { return nil }
        if isLink(provider) { return .text }
        if type.conforms(to: .url) { return nil }
        if isText(type) {
            // A text file has a name, a dragged selection does not.
            return (provider.suggestedName ?? "").isEmpty ? .text : .attachment
        }
        return .attachment
    }

    private static func isText(_ type: UTType) -> Bool {
        type.conforms(to: .text) || type.conforms(to: .rtfd) || type.conforms(to: .webArchive)
    }

    /// A web address with nothing but its own text next to it. A link may carry the page title as its
    /// name, so the name says nothing here.
    private static func isLink(_ provider: NSItemProvider) -> Bool {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard types.contains(where: { $0.conforms(to: .url) }),
              !types.contains(where: { $0.conforms(to: .fileURL) }) else { return false }
        return types.allSatisfy { $0.conforms(to: .url) || isText($0) || !$0.conforms(to: .data) }
    }

    /// The address of a link, or the selected text. Nil when the source app gives neither.
    static func startLoadingText(_ provider: NSItemProvider) -> AsyncStream<String?> {
        let (stream, continuation) = AsyncStream.makeStream(of: String?.self)
        func finish(_ text: String?) {
            continuation.yield(text)
            continuation.finish()
        }
        if isLink(provider), provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in finish(url?.absoluteString) }
        } else if provider.canLoadObject(ofClass: String.self) {
            _ = provider.loadObject(ofClass: String.self) { text, _ in finish(text) }
        } else {
            finish(nil)
        }
        return stream
    }

    /// A picture or a video wins over anything else the source offers with it, such as the page link
    /// that Safari adds to an image. Otherwise the first type is the most faithful one.
    static func contentType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        return types.first { $0.conforms(to: .image) || $0.conforms(to: .audiovisualContent) }
            ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
            ?? types.first
    }

    static func startLoading(_ provider: NSItemProvider) -> AsyncStream<DroppedItem> {
        let (stream, continuation) = AsyncStream.makeStream(of: DroppedItem.self)
        let type = contentType(of: provider)
        let name = provider.suggestedName
        func finish(_ data: Result<Data, DropProblem>) {
            continuation.yield(DroppedItem(suggestedName: name, type: type, data: data))
            continuation.finish()
        }
        guard let type else {
            finish(.failure(DropProblem(message: "Could not read the dropped item")))
            return stream
        }
        // The copy is deleted as soon as this block returns, so it is read here.
        _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
            let label = name.map { "\"\($0)\"" } ?? "the dropped item"
            guard let url else {
                let reason = error.map { ": \($0.localizedDescription)" } ?? ""
                finish(.failure(DropProblem(message: "Could not load \(label)\(reason)")))
                return
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= attachmentByteLimit else {
                finish(.failure(DropProblem(message: "File \(label) exceeds 30 MB")))
                return
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                finish(.failure(DropProblem(message: "Could not read \(label)")))
                return
            }
            finish(.success(data))
        }
        return stream
    }

    /// Photos and videos take the same route as the photo picker, everything else is sent untouched.
    func makeAttachment(index: Int) async -> Result<PendingAttachment, DropProblem> {
        let bytes: Data
        switch data {
        case .success(let loaded): bytes = loaded
        case .failure(let problem): return .failure(problem)
        }

        if let type, type.conforms(to: .image) || type.conforms(to: .audiovisualContent) {
            let result = await prepareMediaAttachment(data: bytes, contentType: type, index: index, suggestedName: suggestedName ?? "")
            if let attachment = result.attachment { return .success(attachment) }
            return .failure(DropProblem(message: result.error ?? "Could not load the dropped item"))
        }

        let name = DroppedFileName.make(
            suggested: suggestedName,
            fileExtension: type?.preferredFilenameExtension ?? "",
            fallback: "file_\(Int(Date().timeIntervalSince1970))_\(index + 1)"
        )
        let thumbnail = await Task.detached(priority: .userInitiated) {
            makeDownsampledThumbnail(from: bytes, maxPixelSize: 180)
        }.value
        return .success(PendingAttachment(name: name, data: bytes, thumbnail: thumbnail))
    }
}
