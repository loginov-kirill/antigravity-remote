import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension View {
    /// Accepts photos and files dragged in from other apps, iPad only. Items arrive one by one, in
    /// the order they were dragged.
    @ViewBuilder
    func acceptsAttachmentDrop(
        accent: Color,
        onAttachment: @escaping @MainActor (PendingAttachment) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            modifier(AttachmentDropModifier(accent: accent, onAttachment: onAttachment, onError: onError))
        } else {
            self
        }
    }
}

private struct AttachmentDropModifier: ViewModifier {
    let accent: Color
    let onAttachment: @MainActor (PendingAttachment) -> Void
    let onError: @MainActor (String) -> Void

    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isTargeted {
                    // It has to take the hit: a text field underneath would swallow a dropped text file
                    // and paste its contents. The tap is a way out should the system miss an exit.
                    AttachmentDropHighlight(accent: accent)
                        .contentShape(Rectangle())
                        .onTapGesture { isTargeted = false }
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isTargeted)
            // Outside the overlay, so the highlight counts as part of the drop area.
            .onDrop(of: [.item], delegate: AttachmentDropDelegate(
                isTargeted: $isTargeted,
                onAttachment: onAttachment,
                onError: onError
            ))
    }
}

private struct AttachmentDropHighlight: View {
    let accent: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(accent.opacity(0.10))
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent, style: StrokeStyle(lineWidth: 2.5, dash: [9, 6]))
            Label("Drop to attach", systemImage: "paperclip")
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
    @Binding var isTargeted: Bool
    let onAttachment: @MainActor (PendingAttachment) -> Void
    let onError: @MainActor (String) -> Void

    private func attachable(_ info: DropInfo) -> [NSItemProvider] {
        info.itemProviders(for: [.item]).filter(DroppedItem.isAttachable)
    }

    func validateDrop(info: DropInfo) -> Bool { !attachable(info).isEmpty }

    func dropEntered(info: DropInfo) { isTargeted = true }

    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        // The system grants access to the data only during this call, so every load starts right here.
        let loads = attachable(info).map(DroppedItem.startLoading)
        guard !loads.isEmpty else { return false }
        Task { @MainActor in
            for (index, load) in loads.enumerated() {
                for await item in load {
                    switch await item.makeAttachment(index: index) {
                    case .success(let attachment): onAttachment(attachment)
                    case .failure(let problem): onError(problem.message)
                    }
                }
            }
        }
        return true
    }
}

private struct DropProblem: Error {
    let message: String
}

/// One dragged item, copied out of the source app.
private struct DroppedItem {
    let suggestedName: String?
    let type: UTType?
    let data: Result<Data, DropProblem>

    /// Links and selected text are not files. A text file has a name, a dragged selection does not.
    static func isAttachable(_ provider: NSItemProvider) -> Bool {
        guard let type = contentType(of: provider), !type.conforms(to: .directory) else { return false }
        if type.conforms(to: .url) { return false }
        if type.conforms(to: .text) || type.conforms(to: .rtfd) || type.conforms(to: .webArchive) {
            return !(provider.suggestedName ?? "").isEmpty
        }
        return true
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
