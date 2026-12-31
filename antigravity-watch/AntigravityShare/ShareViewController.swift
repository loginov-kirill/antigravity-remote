import ImageIO
import UIKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Share Extension View Controller

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var hostingController: UIHostingController<ShareComposerView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        // The sheet is always dark. `preferredColorScheme` does not reach the system controls in here.
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1.0)

        let model = ShareComposerViewModel(extensionContext: extensionContext)
        let rootView = ShareComposerView(
            viewModel: model,
            onDismiss: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onOpenAppURL: { [weak self] url in
                self?.openContainerURL(url)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
                }
            }
        )

        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        host.didMove(toParent: self)
        self.hostingController = host

        Task {
            await model.loadAll()
        }
    }

    private func openContainerURL(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
    }
}

// MARK: - Share Composer ViewModel

/// What came out of one shared item.
private enum SharedLoad {
    case item(SharedAttachmentItem)
    /// Shown to the user, the item is left out.
    case problem(String)
    /// The source app offers nothing of this kind, so the next kind is tried.
    case nothing
}

private struct SharedAttachmentItem: Identifiable, Equatable {
    let id = UUID()
    let filename: String
    let data: Data
    let thumbnail: UIImage?
    let isImage: Bool

    static func == (lhs: SharedAttachmentItem, rhs: SharedAttachmentItem) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
private final class ShareComposerViewModel: ObservableObject {
    enum DestinationMode: String, CaseIterable, Identifiable {
        case newChat = "New Chat"
        case existingChat = "Existing Chat"
        var id: String { rawValue }
    }

    private weak var extensionContext: NSExtensionContext?

    @Published var isLoadingItems = true
    @Published var isConnected = false
    @Published var isConfigured = false
    @Published var isCloudFallback = false
    @Published var unavailableMacToolsSummary: String? = nil
    @Published var hostName = "Mac"
    @Published var destinationMode: DestinationMode = .newChat

    @Published var projects: [SharedProjectSummary] = []
    @Published var chats: [SharedChatSummary] = []
    @Published var selectedProjectId: String = "outside-of-project"
    @Published var selectedChatId: String = ""

    @Published var sharedURLs: [String] = []
    @Published var sharedTextSnippets: [String] = []
    @Published var attachments: [SharedAttachmentItem] = []
    @Published var userInstruction: String = ""

    @Published var isSending = false
    @Published var sendProgressText: String? = nil
    @Published var errorMessage: String? = nil
    @Published var sentChatId: String? = nil
    @Published var sentTargetLabel: String? = nil

    init(extensionContext: NSExtensionContext?) {
        self.extensionContext = extensionContext
        let creds = SharedBridgeStore.loadCredentials()
        self.isConfigured = creds.isConfigured
        if !creds.hostName.isEmpty {
            self.hostName = creds.hostName
        }
        if let snap = SharedBridgeStore.loadSnapshot() {
            applySnapshot(snap)
        }
    }

    var canSend: Bool {
        guard isConfigured, !isSending else { return false }
        if destinationMode == .existingChat && selectedChatId.isEmpty {
            return false
        }
        return !composedMessageText.isEmpty || !attachments.isEmpty
    }

    var composedMessageText: String {
        var parts: [String] = []
        let instr = userInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instr.isEmpty {
            parts.append(instr)
        }
        for url in sharedURLs {
            if !instr.contains(url) {
                parts.append(url)
            }
        }
        for snippet in sharedTextSnippets {
            let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !sharedURLs.contains(trimmed) && !instr.contains(trimmed) {
                parts.append(trimmed)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    var quickPromptChips: [String] {
        if !attachments.isEmpty && attachments.allSatisfy(\.isImage) {
            return ["Fix this UI issue", "Explain this screenshot", "Implement this design", "Extract text"]
        }
        if !sharedURLs.isEmpty {
            return ["Summarize this", "Use as reference", "Review this link"]
        }
        return ["Explain this", "Fix this", "Review & improve", "Summarize"]
    }

    func loadAll() async {
        async let extractTask: Void = extractSharedItems()
        async let refreshTask: Void = refreshFromMac()
        _ = await (extractTask, refreshTask)
    }

    private func refreshFromMac() async {
        let creds = SharedBridgeStore.loadCredentials()
        self.isConfigured = creds.isConfigured
        guard creds.isConfigured else { return }

        if let live = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() {
            applySnapshot(live)
            self.isConnected = true
        }
    }

    private func applySnapshot(_ snap: SharedWidgetSnapshot) {
        if !snap.hostName.isEmpty {
            self.hostName = snap.hostName
        }
        self.isConnected = snap.isConnected
        self.isCloudFallback = snap.isCloudFallback
        self.unavailableMacToolsSummary = snap.unavailableMacToolsSummary

        var projList: [SharedProjectSummary] = [
            SharedProjectSummary(id: "outside-of-project", name: "Global", projectId: "outside-of-project", activeCount: 0, totalCount: 0)
        ]
        var seenProj = Set(["outside-of-project", "Global", ""])
        for p in snap.projects {
            let pid = p.projectId.isEmpty ? p.name : p.projectId
            if seenProj.contains(pid) || p.name == "Global" { continue }
            seenProj.insert(pid)
            projList.append(p)
        }
        self.projects = projList

        var mergedChats: [SharedChatSummary] = []
        var seenChat = Set<String>()
        for c in snap.activeChats + snap.recentChats {
            if seenChat.insert(c.id).inserted {
                mergedChats.append(c)
            }
        }
        self.chats = mergedChats
        if self.selectedChatId.isEmpty, let first = mergedChats.first {
            self.selectedChatId = first.id
        }
    }

    // MARK: - Extract Shared Items from NSExtensionContext

    private func extractSharedItems() async {
        defer { self.isLoadingItems = false }
        guard let inputItems = extensionContext?.inputItems as? [NSExtensionItem] else { return }

        var urls: [String] = []
        var texts: [String] = []
        var files: [SharedAttachmentItem] = []
        var problems: [String] = []

        /// True when the item is dealt with, either attached or refused for a reason.
        func take(_ load: SharedLoad) -> Bool {
            switch load {
            case .item(let file): files.append(file)
            case .problem(let message): problems.append(message)
            case .nothing: return false
            }
            return true
        }

        for item in inputItems {
            if let attrText = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines),
               !attrText.isEmpty,
               !texts.contains(attrText) {
                texts.append(attrText)
            }

            let providers = item.attachments ?? []
            for (idx, provider) in providers.enumerated() {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                   take(await loadImageAttachment(from: provider, index: idx)) {
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   take(await loadFileAttachment(from: provider)) {
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    if let urlStr = await loadURLString(from: provider), !urls.contains(urlStr) {
                        urls.append(urlStr)
                        continue
                    }
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let txt = await loadPlainText(from: provider) {
                        let clean = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            if let parsed = URL(string: clean),
                               let scheme = parsed.scheme?.lowercased(),
                               (scheme == "http" || scheme == "https"),
                               !clean.contains(" ") {
                                if !urls.contains(clean) { urls.append(clean) }
                            } else if !texts.contains(clean) {
                                texts.append(clean)
                            }
                        }
                        continue
                    }
                }
                if !take(await loadGenericDataAttachment(from: provider, index: idx)) {
                    problems.append("Could not read \(Self.label(provider.suggestedName))")
                }
            }
        }

        // Remove duplicate text snippets that are identical to an extracted URL
        let cleanedTexts = texts.filter { !urls.contains($0) }
        self.sharedURLs = urls
        self.sharedTextSnippets = cleanedTexts
        self.attachments = files
        if !problems.isEmpty { self.errorMessage = problems.joined(separator: "\n") }
    }

    private nonisolated static func label(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "a shared item" }
        return "\"\(name)\""
    }

    private func loadURLString(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url.absoluteString)
                } else if let str = item as? String {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    continuation.resume(returning: str)
                } else if let attr = item as? NSAttributedString {
                    continuation.resume(returning: attr.string)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadImageAttachment(from provider: NSItemProvider, index: Int) async -> SharedLoad {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                let load: SharedLoad
                if let url = item as? URL {
                    load = Self.readFile(at: url) { data in
                        Self.imageItem(data, suggestedName: url.lastPathComponent, index: index)
                    }
                } else if let image = item as? UIImage, let png = image.pngData() {
                    load = .item(Self.imageItem(png, suggestedName: provider.suggestedName, index: index))
                } else if let data = item as? Data, !data.isEmpty {
                    load = .item(Self.imageItem(data, suggestedName: provider.suggestedName, index: index))
                } else {
                    load = .nothing
                }
                continuation.resume(returning: load)
            }
        }
    }

    private func loadFileAttachment(from provider: NSItemProvider) async -> SharedLoad {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let url = item as? URL else {
                    continuation.resume(returning: .nothing)
                    return
                }
                continuation.resume(returning: Self.readFile(at: url) { data in
                    SharedAttachmentItem(
                        filename: url.lastPathComponent.isEmpty ? "shared_file.bin" : url.lastPathComponent,
                        data: data,
                        thumbnail: nil,
                        isImage: false
                    )
                })
            }
        }
    }

    private func loadGenericDataAttachment(from provider: NSItemProvider, index: Int) async -> SharedLoad {
        // The type says which extension the file gets, so the agent can tell what it is.
        guard let type = provider.registeredTypeIdentifiers.lazy.compactMap({ UTType($0) })
            .first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) }) else { return .nothing }
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: .nothing)
                    return
                }
                let name = DroppedFileName.make(
                    suggested: provider.suggestedName,
                    fileExtension: type.preferredFilenameExtension ?? "",
                    fallback: "shared_file_\(index + 1)"
                )
                continuation.resume(returning: Self.readFile(at: url, name: name) { data in
                    SharedAttachmentItem(filename: name, data: data, thumbnail: nil, isImage: false)
                })
            }
        }
    }

    /// The Mac refuses more than this, and an extension that loads much more is killed by the system.
    private nonisolated static let byteLimit = 30 * 1024 * 1024

    private nonisolated static func readFile(
        at url: URL,
        name: String? = nil,
        make: (Data) -> SharedAttachmentItem
    ) -> SharedLoad {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let shownName = label(name ?? url.lastPathComponent)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= byteLimit else { return .problem("\(shownName) exceeds 30 MB") }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return .problem("Could not read \(shownName)") }
        return .item(make(data))
    }

    /// The agents open png, jpg, gif and webp. Everything else, such as HEIC from the camera, becomes
    /// a JPEG, and so does a picture too large for a quick upload.
    private nonisolated static func imageItem(_ data: Data, suggestedName: String?, index: Int) -> SharedAttachmentItem {
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let type = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) }
        let isAccepted = [UTType.png, .jpeg, .gif, .webP].contains { type?.conforms(to: $0) == true }

        var bytes = data
        var ext = type?.preferredFilenameExtension ?? ""
        if !isAccepted || data.count > 2_500_000,
           let jpeg = source.flatMap({ downsampled($0, maxPixelSize: 2048) })?.jpegData(compressionQuality: 0.85) {
            bytes = jpeg
            ext = "jpg"
        }
        return SharedAttachmentItem(
            filename: DroppedFileName.make(suggested: suggestedName, fileExtension: ext, fallback: "shared_image_\(index + 1)"),
            data: bytes,
            thumbnail: source.flatMap { downsampled($0, maxPixelSize: 180) },
            isImage: true
        )
    }

    /// Never decodes the full picture, the memory limit of an extension is small.
    private nonisolated static func downsampled(_ source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    // MARK: - Send to Antigravity Mac Bridge

    func send() async {
        guard canSend else { return }
        isSending = true
        errorMessage = nil
        sendProgressText = attachments.isEmpty ? "Sending..." : "Uploading \(attachments.count) item(s)..."

        let messageText = composedMessageText

        switch destinationMode {
        case .newChat:
            let targetProjectId = selectedProjectId.isEmpty ? "outside-of-project" : selectedProjectId
            let targetName = projects.first(where: { $0.projectId == targetProjectId || $0.id == targetProjectId })?.name ?? "Global"

            if attachments.isEmpty {
                let res = await SharedBridgeAPI.createChat(projectId: targetProjectId, text: messageText)
                isSending = false
                sendProgressText = nil
                if res.ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    sentChatId = res.chatId
                    sentTargetLabel = targetName
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    errorMessage = res.error ?? "Failed to start new chat"
                }
            } else {
                var createdChatId: String? = nil
                for (idx, file) in attachments.enumerated() {
                    let isFirst = (idx == 0)
                    let isLast = (idx == attachments.count - 1)
                    sendProgressText = "Uploading \(idx + 1)/\(attachments.count)..."
                    let res = await SharedBridgeAPI.uploadFileToNewChat(
                        projectId: targetProjectId,
                        fileData: file.data,
                        filename: file.filename,
                        caption: isLast ? messageText : "",
                        autoSend: isLast,
                        resetNewChat: isFirst
                    )
                    if !res.ok {
                        isSending = false
                        sendProgressText = nil
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        errorMessage = res.error ?? "Failed to upload \(file.filename)"
                        return
                    }
                    if let cid = res.chatId, !cid.isEmpty {
                        createdChatId = cid
                    }
                }
                isSending = false
                sendProgressText = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                sentChatId = createdChatId
                sentTargetLabel = targetName
            }

        case .existingChat:
            guard let chat = chats.first(where: { $0.id == selectedChatId }) else {
                isSending = false
                sendProgressText = nil
                errorMessage = "Please select a chat"
                return
            }

            if attachments.isEmpty {
                let res = await SharedBridgeAPI.sendMessage(chatId: chat.id, projectId: chat.projectId, text: messageText)
                isSending = false
                sendProgressText = nil
                if res.ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    sentChatId = chat.id
                    sentTargetLabel = chat.title
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    errorMessage = res.error ?? "Failed to send message"
                }
            } else {
                for (idx, file) in attachments.enumerated() {
                    let isLast = (idx == attachments.count - 1)
                    sendProgressText = "Uploading \(idx + 1)/\(attachments.count)..."
                    let res = await SharedBridgeAPI.uploadFileToExistingChat(
                        chatId: chat.id,
                        projectId: chat.projectId,
                        fileData: file.data,
                        filename: file.filename,
                        caption: isLast ? messageText : "",
                        autoSend: isLast
                    )
                    if !res.ok {
                        isSending = false
                        sendProgressText = nil
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        errorMessage = res.error ?? "Failed to upload \(file.filename)"
                        return
                    }
                }
                isSending = false
                sendProgressText = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                sentChatId = chat.id
                sentTargetLabel = chat.title
            }
        }
    }
}

// MARK: - Share Composer SwiftUI View

private struct ShareComposerView: View {
    @ObservedObject var viewModel: ShareComposerViewModel
    let onDismiss: () -> Void
    let onOpenAppURL: (URL) -> Void

    @State private var chatQuery = ""
    @State private var showsAllChats = false
    private static let shortListCount = 8

    private let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surface = Color(red: 0.098, green: 0.106, blue: 0.128)
    private let surfaceElevated = Color(red: 0.132, green: 0.144, blue: 0.172)
    private let border = Color.white.opacity(0.09)
    private let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
    private let green = Color(red: 0.24, green: 0.84, blue: 0.54)

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()

            if let target = viewModel.sentTargetLabel {
                sentConfirmationView(target: target)
            } else {
                VStack(spacing: 0) {
                    topBar
                    Divider().overlay(border)

                    if !viewModel.isConfigured {
                        unconfiguredView
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                if viewModel.isCloudFallback {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "icloud.bolt.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(accent)
                                            .padding(.top, 1)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Cloud Fallback Active (Mac Offline)")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                            Text("Paused until Mac wakes: \(viewModel.unavailableMacToolsSummary ?? MacOnlyToolsCatalog.compactSummary)")
                                                .font(.caption2)
                                                .foregroundStyle(Color.white.opacity(0.66))
                                                .lineLimit(2)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(10)
                                    .background(accent.opacity(0.11))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.36), lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                sharedItemsSection
                                destinationSection
                                promptSection

                                if let err = viewModel.errorMessage {
                                    HStack(spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.orange)
                                        Text(err)
                                            .font(.footnote)
                                            .foregroundStyle(.white)
                                    }
                                    .padding(11)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.orange.opacity(0.16))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.4), lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                            .padding(14)
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var topBar: some View {
        HStack {
            Button("Cancel") {
                onDismiss()
            }
            .font(.subheadline)
            .foregroundStyle(Color.white.opacity(0.75))

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isConnected ? (viewModel.isCloudFallback ? accent : green) : Color.orange)
                    .frame(width: 7, height: 7)
                Text(viewModel.isCloudFallback ? "Send to Cloud · \(viewModel.hostName)" : "Send to \(viewModel.hostName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                Task { await viewModel.send() }
            } label: {
                if viewModel.isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(accent)
                        .clipShape(Capsule())
                } else {
                    Text("Send")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(viewModel.canSend ? .black : Color.white.opacity(0.35))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(viewModel.canSend ? accent : surfaceElevated)
                        .clipShape(Capsule())
                }
            }
            .disabled(!viewModel.canSend)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var sharedItemsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("SHARED CONTENT")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .tracking(0.6)
                Spacer()
                if viewModel.isLoadingItems {
                    ProgressView().controlSize(.mini)
                }
            }

            if !viewModel.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(viewModel.attachments) { item in
                            ZStack(alignment: .topTrailing) {
                                if let thumb = item.thumbnail {
                                    Image(uiImage: thumb)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 72, height: 72)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                                } else {
                                    VStack(spacing: 4) {
                                        Image(systemName: "doc.fill")
                                            .font(.title3)
                                            .foregroundStyle(accent)
                                        Text(item.filename)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                    }
                                    .padding(6)
                                    .frame(width: 78, height: 72)
                                    .background(surface)
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }

                                Button {
                                    viewModel.attachments.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 16))
                                        .foregroundStyle(.white, Color.black.opacity(0.75))
                                }
                                .offset(x: 5, y: -5)
                            }
                            .padding(.top, 5)
                            .padding(.trailing, 5)
                        }
                    }
                }
            }

            ForEach(viewModel.sharedURLs, id: \.self) { urlStr in
                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                    Text(urlStr)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(10)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            ForEach(viewModel.sharedTextSnippets, id: \.self) { snippet in
                Text(snippet)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(surface)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Destination", selection: $viewModel.destinationMode) {
                ForEach(ShareComposerViewModel.DestinationMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if viewModel.destinationMode == .newChat {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(viewModel.projects) { proj in
                            let pid = proj.projectId.isEmpty ? proj.id : proj.projectId
                            let isSelected = viewModel.selectedProjectId == pid
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                viewModel.selectedProjectId = pid
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: pid == "outside-of-project" ? "globe" : "folder.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(proj.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(isSelected ? .black : .white.opacity(0.88))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(isSelected ? accent : surface)
                                .overlay(
                                    Capsule().stroke(isSelected ? accent : border, lineWidth: 1)
                                )
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                if viewModel.chats.isEmpty {
                    Text("No recent chats available")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.5))
                        .padding(.vertical, 6)
                } else {
                    existingChatPicker
                }
            }
        }
    }

    /// Typing searches all chats the app knows, without a query the list stays short.
    private var shownChats: [SharedChatSummary] {
        let query = chatQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty else {
            return viewModel.chats.filter {
                $0.title.localizedStandardContains(query) || $0.projectName.localizedStandardContains(query)
            }
        }
        guard !showsAllChats else { return viewModel.chats }
        // A chat picked from the search stays in sight after the query is cleared.
        return viewModel.chats.enumerated()
            .filter { $0.offset < Self.shortListCount || $0.element.id == viewModel.selectedChatId }
            .map(\.element)
    }

    private var existingChatPicker: some View {
        VStack(spacing: 6) {
            if viewModel.chats.count > Self.shortListCount {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.5))
                    TextField("Search chats", text: $chatQuery)
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8.5)
                .background(surfaceElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            ForEach(shownChats) { chat in
                chatRow(chat)
            }

            // The search can hide the picked chat, and Send would still go there.
            if let picked = viewModel.chats.first(where: { $0.id == viewModel.selectedChatId }),
               !shownChats.contains(where: { $0.id == picked.id }) {
                Text("Sends to \(picked.title)")
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            }

            if shownChats.isEmpty {
                Text("No chat matches the search")
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.5))
                    .padding(.vertical, 6)
            } else if chatQuery.isEmpty, !showsAllChats, viewModel.chats.count > shownChats.count {
                Button("Show all \(viewModel.chats.count) chats") { showsAllChats = true }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .padding(.vertical, 6)
            }
        }
    }

    private func chatRow(_ chat: SharedChatSummary) -> some View {
        let isSelected = viewModel.selectedChatId == chat.id
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            viewModel.selectedChatId = chat.id
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(chat.isWaiting ? Color.orange : (chat.isRunning ? accent : Color.gray))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(chat.projectName)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(isSelected ? accent.opacity(0.14) : surface)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? accent.opacity(0.6) : border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("INSTRUCTIONS (OPTIONAL)")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.45))
                .tracking(0.6)

            TextField("Tell the agent what to do with this...", text: $viewModel.userInstruction, axis: .vertical)
                .lineLimit(2...5)
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(11)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 12))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(viewModel.quickPromptChips, id: \.self) { chip in
                        Button {
                            viewModel.userInstruction = chip
                        } label: {
                            Text(chip)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(surfaceElevated)
                                .overlay(Capsule().stroke(border, lineWidth: 0.8))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let status = viewModel.sendProgressText {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(accent)
                    Text(status)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .padding(.top, 2)
            }
        }
    }

    private var unconfiguredView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 40))
                .foregroundStyle(accent)
            Text("Connect \(ProductName.display) First")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Open the \(ProductName.display) app and scan your Mac's QR code so sharing works from any app.")
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button {
                if let url = URL(string: "antigravity-remote://home") {
                    onOpenAppURL(url)
                }
            } label: {
                Text("Open \(ProductName.display)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(accent)
                    .clipShape(Capsule())
            }
            Spacer()
        }
    }

    private func sentConfirmationView(target: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            ZStack {
                Circle()
                    .fill(green.opacity(0.18))
                    .frame(width: 64, height: 64)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(green)
            }
            Text("Sent to your agent")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
            Text(target)
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.65))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            HStack(spacing: 10) {
                Button("Done") {
                    onDismiss()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(surfaceElevated)
                .clipShape(Capsule())

                if let chatId = viewModel.sentChatId, !chatId.isEmpty,
                   let url = URL(string: "antigravity-remote://chat/\(chatId)") {
                    Button("Open Chat") {
                        onOpenAppURL(url)
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(accent)
                    .clipShape(Capsule())
                }
            }
            .padding(.top, 4)
            Spacer()
        }
        .onAppear {
            if viewModel.sentChatId == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    onDismiss()
                }
            }
        }
    }
}
