import Combine
import UIKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Share Extension View Controller

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var hostingController: UIHostingController<ShareComposerView>?
    private var sendingWatch: AnyCancellable?

    override func viewDidLoad() {
        super.viewDidLoad()
        // The colors are made for dark, system controls have to follow when the phone is light.
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1.0)

        let model = ShareComposerViewModel(extensionContext: extensionContext)
        let rootView = ShareComposerView(
            viewModel: model,
            onDismiss: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onOpenAppURL: { [weak self] url in
                self?.openContainerURL(url) { _ in self?.finishAfterOpening() }
            },
            onSpeak: { [weak self] in
                guard let self else { return }
                Task {
                    guard await model.handOverToApp(), let link = ShareHandoff.link else { return }
                    self.openContainerURL(link) { opened in
                        if opened {
                            self.finishAfterOpening()
                        } else {
                            model.appDidNotOpen()
                        }
                    }
                }
            }
        )
        // A swipe down during the upload would end this process and lose the message.
        sendingWatch = model.$isSending.sink { [weak self] in self?.isModalInPresentation = $0 }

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

    private func finishAfterOpening() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    private func openContainerURL(_ url: URL, completion: @escaping (Bool) -> Void) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: completion)
                return
            }
            responder = current.next
        }
        completion(false)
    }
}

// MARK: - Share Composer ViewModel

private struct SharedAttachmentItem: Identifiable {
    let id = UUID()
    let filename: String
    let data: Data
    var thumbnail: UIImage?
    let isImage: Bool
    /// What was drawn on the picture. The lines go into the file only when it is sent.
    var markup: ShotMarkup?

    var hasRedInk: Bool { markup?.strokes.isEmpty == false }

    /// The file to send, or nil when the marked picture could not be read again.
    func fileToSend() async -> (name: String, data: Data)? {
        guard let markup, !markup.isUntouched else { return (filename, data) }
        guard let picture = await ShotRenderer.load(data) else { return nil }
        let drawn = await Task.detached(priority: .userInitiated) { ShotRenderer.jpeg(picture, markup) }.value
        return ((filename as NSString).deletingPathExtension + "_marked.jpg", drawn)
    }
}

/// Keeps the process awake for the upload when the person leaves for another app.
private final class SendActivity: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)

    init() {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending to your agent") { [done] expired in
            if expired { done.signal() } else { done.wait() }
        }
    }

    func end() { done.signal() }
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
    @Published var drawingItem: SharedAttachmentItem? = nil
    @Published var isHandingOver = false

    init(extensionContext: NSExtensionContext?) {
        self.extensionContext = extensionContext
        let creds = SharedBridgeStore.loadCredentials()
        self.isConfigured = creds.isConfigured
        if !creds.hostName.isEmpty {
            self.hostName = creds.hostName
        }
        if let snap = SharedBridgeStore.loadSnapshot() {
            applySnapshot(snap, isLive: false)
        }
    }

    var canSend: Bool {
        guard isConfigured, !isSending, !isLoadingItems, !isHandingOver else { return false }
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
            applySnapshot(live, isLive: true)
        }
    }

    /// A saved snapshot fills the lists at once, but only a live answer may light the green dot.
    private func applySnapshot(_ snap: SharedWidgetSnapshot, isLive: Bool) {
        if !snap.hostName.isEmpty {
            self.hostName = snap.hostName
        }
        self.isConnected = isLive && snap.isConnected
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

        for item in inputItems {
            if let attrText = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines),
               !attrText.isEmpty,
               !texts.contains(attrText) {
                texts.append(attrText)
            }

            let providers = item.attachments ?? []
            for (idx, provider) in providers.enumerated() {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let imgItem = await loadImageAttachment(from: provider, index: idx) {
                        files.append(imgItem)
                        continue
                    }
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let fileItem = await loadFileAttachment(from: provider) {
                        files.append(fileItem)
                        continue
                    }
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
                if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) || provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                    if let genericFile = await loadGenericDataAttachment(from: provider, index: idx) {
                        files.append(genericFile)
                    }
                }
            }
        }

        // Remove duplicate text snippets that are identical to an extracted URL
        let cleanedTexts = texts.filter { !urls.contains($0) }
        self.sharedURLs = urls
        self.sharedTextSnippets = cleanedTexts
        self.attachments = files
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

    private func loadImageAttachment(from provider: NSItemProvider, index: Int) async -> SharedAttachmentItem? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                var rawData: Data? = nil
                var filename = "shared_image_\(index + 1).jpg"

                if let url = item as? URL {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    rawData = try? Data(contentsOf: url)
                    let base = url.lastPathComponent
                    if !base.isEmpty { filename = base }
                } else if let image = item as? UIImage {
                    rawData = Self.compressImage(image)
                } else if let data = item as? Data {
                    rawData = data
                }

                guard let data = rawData, !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }

                // Downscale huge photos for fast mobile upload
                let finalData: Data
                let thumb: UIImage?
                if let uiImage = UIImage(data: data) {
                    thumb = Self.makeThumbnail(uiImage, maxDimension: 480)
                    if data.count > 2_500_000 {
                        finalData = Self.compressImage(uiImage) ?? data
                        if !filename.lowercased().hasSuffix(".jpg") && !filename.lowercased().hasSuffix(".jpeg") {
                            filename = ((filename as NSString).deletingPathExtension) + ".jpg"
                        }
                    } else {
                        finalData = data
                    }
                } else {
                    finalData = data
                    thumb = nil
                }

                continuation.resume(returning: SharedAttachmentItem(
                    filename: filename,
                    data: finalData,
                    thumbnail: thumb,
                    isImage: true
                ))
            }
        }
    }

    private func loadFileAttachment(from provider: NSItemProvider) async -> SharedAttachmentItem? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let url = item as? URL else {
                    continuation.resume(returning: nil)
                    return
                }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let filename = url.lastPathComponent.isEmpty ? "shared_file.bin" : url.lastPathComponent
                let isImg = ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(url.pathExtension.lowercased())
                let thumb = isImg ? UIImage(data: data).flatMap { Self.makeThumbnail($0, maxDimension: 480) } : nil
                continuation.resume(returning: SharedAttachmentItem(
                    filename: filename,
                    data: data,
                    thumbnail: thumb,
                    isImage: isImg
                ))
            }
        }
    }

    private func loadGenericDataAttachment(from provider: NSItemProvider, index: Int) async -> SharedAttachmentItem? {
        let typeId = provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
            ? UTType.pdf.identifier
            : UTType.data.identifier
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeId) { data, _ in
                guard let data, !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = (typeId == UTType.pdf.identifier) ? "pdf" : "bin"
                let suggested = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 }
                let filename = suggested ?? "shared_file_\(index + 1).\(ext)"
                continuation.resume(returning: SharedAttachmentItem(
                    filename: filename,
                    data: data,
                    thumbnail: nil,
                    isImage: false
                ))
            }
        }
    }

    private nonisolated static func compressImage(_ image: UIImage) -> Data? {
        let maxDim: CGFloat = 2048
        let size = image.size
        let scale = min(1.0, maxDim / max(size.width, size.height, 1))
        if scale < 1.0 {
            let targetSize = CGSize(width: round(size.width * scale), height: round(size.height * scale))
            let renderer = UIGraphicsImageRenderer(size: targetSize)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            return resized.jpegData(compressionQuality: 0.85)
        }
        return image.jpegData(compressionQuality: 0.85)
    }

    private nonisolated static func makeThumbnail(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let scale = min(1.0, maxDimension / max(size.width, size.height, 1))
        let targetSize = CGSize(width: max(1, round(size.width * scale)), height: max(1, round(size.height * scale)))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    // MARK: - Drawing and voice

    /// The app shows one picture at a time.
    var canSpeak: Bool { attachments.count == 1 && attachments[0].isImage && !isSending && !isHandingOver }

    func finishDrawing(_ id: UUID, markup: ShotMarkup, preview: UIImage) {
        drawingItem = nil
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[index].markup = markup
        attachments[index].thumbnail = preview
    }

    /// Leaves the picture where the app finds it. iOS gives the microphone to the app only.
    func handOverToApp() async -> Bool {
        guard canSpeak, let item = attachments.first else { return false }
        isHandingOver = true
        defer { isHandingOver = false }
        errorMessage = nil

        var target: ShareHandoff.QuickTarget?
        if destinationMode == .existingChat, let chat = chats.first(where: { $0.id == selectedChatId }) {
            target = .init(projectId: chat.projectId, projectName: chat.projectName, chatId: chat.id, chatTitle: chat.title)
        } else if destinationMode == .newChat, selectedProjectId != "outside-of-project",
                  let project = projects.first(where: { $0.projectId == selectedProjectId || $0.id == selectedProjectId }) {
            target = .init(projectId: selectedProjectId, projectName: project.name)
        }

        guard let picture = await ShotRenderer.load(item.data),
              let jpeg = picture.jpegData(compressionQuality: 0.85),
              let package = ShareHandoff(
                  createdAt: Date(),
                  picture: jpeg,
                  markup: item.markup ?? ShotMarkup(imageSize: picture.size),
                  note: composedMessageText,
                  destination: target
              ).encoded,
              SharedBridgeStore.saveShareHandoff(package) else {
            errorMessage = "Could not pass the picture to \(ProductName.display)"
            return false
        }
        return true
    }

    private static func place(_ name: String, isCloud: Bool) -> String {
        isCloud ? "\(name), in the cloud because your Mac did not answer" : name
    }

    func appDidNotOpen() {
        errorMessage = "Open \(ProductName.display) yourself, the picture is waiting there and recording starts right away."
    }

    // MARK: - Send to Antigravity Mac Bridge

    func send() async {
        guard canSend else { return }
        isSending = true
        let activity = SendActivity()
        defer { activity.end() }
        errorMessage = nil
        sendProgressText = attachments.isEmpty ? "Sending..." : "Uploading \(attachments.count) item(s)..."

        let messageText = ShareMessage.text(composedMessageText, hasRedInk: attachments.contains(where: \.hasRedInk))
        var files: [(name: String, data: Data)] = []
        for item in attachments {
            guard let file = await item.fileToSend() else {
                isSending = false
                sendProgressText = nil
                errorMessage = "Could not add your lines to \(item.filename)"
                return
            }
            files.append(file)
        }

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
                    sentTargetLabel = Self.place(targetName, isCloud: res.isCloud)
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    errorMessage = res.error ?? "Failed to start new chat"
                }
            } else {
                var createdChatId: String? = nil
                var wentToCloud = false
                for (idx, file) in files.enumerated() {
                    let isFirst = (idx == 0)
                    let isLast = (idx == attachments.count - 1)
                    sendProgressText = "Uploading \(idx + 1)/\(attachments.count)..."
                    let res = await SharedBridgeAPI.uploadFileToNewChat(
                        projectId: targetProjectId,
                        fileData: file.data,
                        filename: file.name,
                        caption: isLast ? messageText : "",
                        autoSend: isLast,
                        resetNewChat: isFirst
                    )
                    if !res.ok {
                        isSending = false
                        sendProgressText = nil
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        errorMessage = res.error ?? "Failed to upload \(file.name)"
                        return
                    }
                    if let cid = res.chatId, !cid.isEmpty {
                        createdChatId = cid
                    }
                    wentToCloud = res.isCloud
                }
                isSending = false
                sendProgressText = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                sentChatId = createdChatId
                sentTargetLabel = Self.place(targetName, isCloud: wentToCloud)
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
                for (idx, file) in files.enumerated() {
                    let isLast = (idx == attachments.count - 1)
                    sendProgressText = "Uploading \(idx + 1)/\(attachments.count)..."
                    let res = await SharedBridgeAPI.uploadFileToExistingChat(
                        chatId: chat.id,
                        projectId: chat.projectId,
                        fileData: file.data,
                        filename: file.name,
                        caption: isLast ? messageText : "",
                        autoSend: isLast
                    )
                    if !res.ok {
                        isSending = false
                        sendProgressText = nil
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        errorMessage = res.error ?? "Failed to upload \(file.name)"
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

// MARK: - Drawing on a shared picture

private struct ShareDrawingView: View {
    let item: SharedAttachmentItem
    let onCancel: () -> Void
    let onDone: (ShotMarkup, UIImage) -> Void

    @State private var picture: UIImage?
    @State private var markup = ShotMarkup(imageSize: .zero)
    @State private var tool = ShotTool.pen
    @State private var couldNotLoad = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Cancel", action: onCancel)
                    .foregroundStyle(AGYTheme.textSecondary)
                    .frame(minHeight: 44)
                Spacer()
                Button(action: finish) {
                    Text("Done")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .frame(height: 36)
                        .background(AGYTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(picture == nil)
            }
            if let picture {
                ShotEditor(image: picture, markup: $markup, tool: $tool, showsDiscard: false, onDiscard: onCancel)
            } else {
                Spacer()
                if couldNotLoad {
                    Text("Could not open this picture").foregroundStyle(AGYTheme.textSecondary)
                } else {
                    ProgressView()
                }
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AGYTheme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            guard let loaded = await ShotRenderer.load(item.data) else {
                couldNotLoad = true
                return
            }
            markup = item.markup ?? ShotMarkup(imageSize: loaded.size)
            picture = loaded
        }
    }

    private func finish() {
        guard let picture else { return }
        let preview = makeDownsampledThumbnail(from: ShotRenderer.jpeg(picture, markup), maxPixelSize: 480)
        onDone(markup, preview ?? picture)
    }
}

// MARK: - Share Composer SwiftUI View

private struct ShareComposerView: View {
    @ObservedObject var viewModel: ShareComposerViewModel
    let onDismiss: () -> Void
    let onOpenAppURL: (URL) -> Void
    let onSpeak: () -> Void

    @FocusState private var isWriting: Bool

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
                        statusBanner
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
                            }
                            .padding(14)
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $viewModel.drawingItem) { item in
            ShareDrawingView(
                item: item,
                onCancel: { viewModel.drawingItem = nil },
                onDone: { viewModel.finishDrawing(item.id, markup: $0, preview: $1) }
            )
        }
    }

    /// Sits above the scrolling part, so the keyboard never covers it.
    @ViewBuilder
    private var statusBanner: some View {
        if let err = viewModel.errorMessage {
            banner(err, tint: .orange) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        } else if let status = viewModel.sendProgressText {
            banner("\(status) Keep this window open.", tint: accent) { ProgressView().controlSize(.small).tint(accent) }
        }
    }

    private func banner(_ text: String, tint: Color, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 8) {
            icon()
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    private func draw(_ item: SharedAttachmentItem) {
        isWriting = false
        viewModel.drawingItem = item
    }

    private var pictureActions: some View {
        HStack(spacing: 8) {
            if let first = viewModel.attachments.first(where: \.isImage) {
                pictureAction("Draw", "pencil.tip.crop.circle") { draw(first) }
            }
            if viewModel.canSpeak {
                pictureAction("Speak", "mic.fill") {
                    isWriting = false
                    onSpeak()
                }
                .accessibilityHint("Opens \(ProductName.display) with this picture and starts recording")
            }
        }
        .disabled(viewModel.isSending || viewModel.isHandingOver)
    }

    private func pictureAction(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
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
                isWriting = false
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
                                    Button { draw(item) } label: {
                                        Image(uiImage: thumb)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(maxWidth: 220)
                                            .frame(height: 132)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!item.isImage || viewModel.isSending)
                                    .accessibilityLabel("Draw on the picture")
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

            if viewModel.attachments.contains(where: \.isImage) { pictureActions }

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
                    VStack(spacing: 6) {
                        ForEach(viewModel.chats.prefix(8)) { chat in
                            let isSelected = viewModel.selectedChatId == chat.id
                            Button {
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
                    }
                }
            }
        }
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("INSTRUCTIONS (OPTIONAL)")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.45))
                .tracking(0.6)

            TextField("Tell the agent what to do with this...", text: $viewModel.userInstruction, axis: .vertical)
                .lineLimit(2...5)
                .focused($isWriting)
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
