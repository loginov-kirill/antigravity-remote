import SwiftUI
import UIKit

/// What the floating panel and the Action Button screenshot editor hold: a screenshot (or full-page
/// capture) with red marks, a spoken or typed note, and where both go.
@MainActor
final class QuickPanelModel: ObservableObject {
    struct Notice: Equatable {
        let text: String
        var isError = false
    }

    struct SentChatOutcome {
        let chatId: String
        let hint: WatchChatItem
    }

    @Published private(set) var image: UIImage?
    @Published var markup = ShotMarkup(imageSize: .zero) {
        didSet { persistActiveMarkup() }
    }
    @Published var tool = ShotTool.area
    @Published var note = ""
    @Published var destination = QuickDestination.from(json: UserDefaults.standard.string(forKey: QuickDestination.storageKey) ?? "") {
        didSet { UserDefaults.standard.set(destination?.json ?? "", forKey: QuickDestination.storageKey) }
    }
    @Published private(set) var notice: Notice?
    @Published private(set) var isLoading = false
    @Published private(set) var isSending = false
    @Published private(set) var isTranscribing = false

    @Published private(set) var isShowingFullPage = false
    @Published private(set) var isCapturingFullPage = false
    @Published private(set) var fullPageProgress: String?
    @Published private(set) var detectedPageURL: URL?
    @Published private(set) var matchedProject: LaunchableProject?

    let chrome = ChromeShotModel()
    let recorder = iOSVoiceRecorder()
    private let client = iOSBridgeClient.shared

    private var screenShot: (image: UIImage, markup: ShotMarkup)?
    private var fullPageShot: (image: UIImage, markup: ShotMarkup)?
    private var fullPageCapturedURL: URL?
    private var userManuallyPickedDestination = false
    private var isSwappingBuffers = false
    private var addressBarTask: Task<Void, Never>?

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canSend: Bool {
        destination != nil
            && !isSending
            && !isLoading
            && !isCapturingFullPage
            && !isTranscribing
            && (image != nil || !trimmedNote.isEmpty)
    }

    var hasScreenCapture: Bool { screenShot != nil }

    var quickProjects: [LaunchableProject] {
        let all = LaunchableProject.list(from: client.projects)
        return SiteShotContext.quickProjectChips(
            matched: matchedProject,
            selected: destination,
            projects: all,
            limit: 6
        )
    }

    // MARK: - Screenshot Sources

    func grabScreen() async {
        await loadShot {
            switch await ScreenGrab.take() {
            case .image(let image): return .success(image)
            case .cancelled: return nil
            case .failed(let reason): return .failure(ChromeShotProblem(message: "Could not capture the screen: \(reason)"))
            }
        }
    }

    func usePhoto(_ load: @escaping () async -> Data?) async {
        await loadShot {
            guard let data = await load(), let image = await ShotRenderer.load(data) else {
                return .failure(ChromeShotProblem(message: "Could not load the picture"))
            }
            return .success(image)
        }
    }

    func captureChrome() async {
        await loadShot { await self.chrome.capture(client: self.client) }
    }

    func switchChrome(to window: ChromeWindow) async {
        guard window.id != chrome.selectedId else { return }
        await loadShot { await self.chrome.load(window, client: self.client) }
    }

    private func loadShot(_ load: () async -> Result<UIImage, ChromeShotProblem>?) async {
        guard !isLoading else { return }
        isLoading = true
        notice = nil
        let result = await load()
        isLoading = false
        switch result {
        case .success(let picture):
            let fresh = ShotMarkup(imageSize: picture.size)
            screenShot = (picture, fresh)
            fullPageShot = nil
            fullPageCapturedURL = nil
            isSwappingBuffers = true
            isShowingFullPage = false
            image = picture
            markup = fresh
            isSwappingBuffers = false
            tool = .area
        case .failure(let problem):
            notice = Notice(text: problem.message, isError: true)
        case nil:
            break
        }
    }

    /// A picture from the hardware shortcut button or double tap. Red pen drawing starts right away,
    /// while address-bar URL recognition and project auto-matching run in the background.
    func receive(_ picture: UIImage, pageURL: URL? = nil) {
        addressBarTask?.cancel()
        chrome.clear()
        notice = nil

        let fresh = ShotMarkup(imageSize: picture.size)
        screenShot = (picture, fresh)
        fullPageShot = nil
        fullPageCapturedURL = nil
        userManuallyPickedDestination = false
        matchedProject = nil

        isSwappingBuffers = true
        isShowingFullPage = false
        image = picture
        markup = fresh
        isSwappingBuffers = false
        tool = .pen

        let explicitURL = pageURL.flatMap { SiteShotContext.sanitizeURL($0.absoluteString) }
        detectedPageURL = explicitURL
        ensureDefaultDestination()

        addressBarTask = Task { [weak self] in
            guard let self else { return }
            if self.client.projects.isEmpty {
                await self.client.refreshStatus()
            } else {
                Task { await self.client.refreshStatus() }
            }
            if self.client.localPorts.isEmpty {
                Task { await self.client.fetchLocalPorts(includeSystem: false) }
            }
            self.ensureDefaultDestination()

            if let explicitURL {
                self.applyDetectedURL(explicitURL)
                return
            }
            if let ocrURL = await SiteAddressBarDetector.detectURL(in: picture), !Task.isCancelled {
                self.applyDetectedURL(ocrURL)
            }
        }
    }

    /// A picture from the share sheet, with what was already drawn, typed and chosen there.
    func receive(_ picture: UIImage, from handoff: ShareHandoff) {
        receive(picture)
        if handoff.markup.imageSize == picture.size { markup = handoff.markup }
        if !handoff.note.isEmpty { note = handoff.note }
        if let target = handoff.destination { selectDestination(QuickDestination(target)) }
    }

    func selectDestination(_ picked: QuickDestination) {
        userManuallyPickedDestination = true
        destination = picked
    }

    func selectProjectChip(_ project: LaunchableProject) {
        userManuallyPickedDestination = true
        destination = QuickDestination(project: project)
    }

    func updatePageURL(_ raw: String) -> Bool {
        guard let clean = SiteShotContext.sanitizeURL(raw) else {
            notice = Notice(text: "Enter a valid website address (for example storefront.dev/pricing)", isError: true)
            return false
        }
        notice = nil
        applyDetectedURL(clean)
        return true
    }

    // MARK: - Screen <-> Full Page Switching

    func showScreenCapture() {
        guard let saved = screenShot else { return }
        persistActiveMarkup()
        isSwappingBuffers = true
        isShowingFullPage = false
        image = saved.image
        markup = saved.markup
        isSwappingBuffers = false
        if tool == .scroll {
            tool = .pen
        }
        notice = nil
    }

    /// Captures and stitches the entire scrollable mobile web page from top to bottom, or restores
    /// the cached full-page image when switching back.
    func showFullPageCapture(overrideURLString: String? = nil) async -> Bool {
        guard !isCapturingFullPage else { return false }
        if let overrideURLString, !overrideURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard updatePageURL(overrideURLString) else { return false }
        }
        guard let pageURL = detectedPageURL else {
            return false
        }

        persistActiveMarkup()

        if overrideURLString == nil,
           let cached = fullPageShot,
           fullPageCapturedURL == pageURL {
            isSwappingBuffers = true
            isShowingFullPage = true
            image = cached.image
            markup = cached.markup
            isSwappingBuffers = false
            tool = .scroll
            notice = nil
            return true
        }

        isCapturingFullPage = true
        fullPageProgress = "Loading full page…"
        notice = nil

        let routes = portRoutes()
        let fetchURL = SiteShotContext.resolveFetchableURL(
            pageURL,
            macHostAddress: client.hostAddress,
            localPorts: routes
        )
        let result = await FullPageWebSnapshotter.capture(url: fetchURL) { [weak self] progress in
            self?.fullPageProgress = progress
        }

        isCapturingFullPage = false
        fullPageProgress = nil

        switch result {
        case .success(let tallPicture):
            let freshMarkup = ShotMarkup(imageSize: tallPicture.size)
            fullPageShot = (tallPicture, freshMarkup)
            fullPageCapturedURL = pageURL
            isSwappingBuffers = true
            isShowingFullPage = true
            image = tallPicture
            markup = freshMarkup
            isSwappingBuffers = false
            // Start in scroll mode on tall pages so 1-finger scrolling works immediately; Red is 1 tap away.
            tool = tallPicture.size.height > tallPicture.size.width * 2.2 ? .scroll : .pen
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return true
        case .failure(let problem):
            notice = Notice(text: problem.message, isError: true)
            return false
        }
    }

    func discardShot() {
        addressBarTask?.cancel()
        screenShot = nil
        fullPageShot = nil
        fullPageCapturedURL = nil
        detectedPageURL = nil
        matchedProject = nil
        isSwappingBuffers = true
        isShowingFullPage = false
        image = nil
        markup = ShotMarkup(imageSize: .zero)
        isSwappingBuffers = false
        chrome.clear()
    }

    private func persistActiveMarkup() {
        guard !isSwappingBuffers, let image else { return }
        if isShowingFullPage {
            fullPageShot = (image, markup)
        } else if screenShot != nil {
            screenShot = (image, markup)
        }
    }

    private func applyDetectedURL(_ url: URL) {
        detectedPageURL = url
        let allProjects = LaunchableProject.list(from: client.projects)
        let matched = SiteShotContext.matchProject(for: url, projects: allProjects, localPorts: portRoutes())
        matchedProject = matched
        if let matched, !userManuallyPickedDestination {
            destination = QuickDestination(project: matched)
        } else {
            ensureDefaultDestination()
        }
    }

    private func ensureDefaultDestination() {
        guard destination == nil else { return }
        let allProjects = LaunchableProject.list(from: client.projects)
        if let matchedProject {
            destination = QuickDestination(project: matchedProject)
        } else if let firstProject = allProjects.first(where: { $0.id != LaunchableProject.globalId }) ?? allProjects.first {
            destination = QuickDestination(project: firstProject)
        }
    }

    private func portRoutes() -> [SiteShotContext.PortRoute] {
        client.localPorts.map {
            SiteShotContext.PortRoute(port: $0.port, projectName: $0.projectName, tunnelURL: $0.tunnelURL)
        }
    }

    // MARK: - Parakeet Dictation

    func toggleDictation() async {
        guard recorder.isRecording else {
            notice = nil
            if await !recorder.startRecording() {
                notice = Notice(text: recorder.errorMessage ?? "Cannot start recording", isError: true)
            }
            return
        }
        await finishDictation()
    }

    /// Stops the microphone and transcribes speech via Parakeet on Mac / Cloud.
    @discardableResult
    func finishDictation() async -> Bool {
        guard recorder.isRecording else { return true }
        guard let audio = recorder.stopAndReadData(), !audio.isEmpty else {
            notice = Notice(text: "Recording is empty", isError: true)
            return false
        }
        isTranscribing = true
        let result = await client.transcribeVoiceForNewChat(
            projectId: destination?.projectId ?? LaunchableProject.globalId,
            audioData: audio,
            lang: dictationLanguage(near: note)
        )
        isTranscribing = false
        guard result.ok, let spoken = result.text else {
            notice = Notice(text: result.error ?? "Speech not recognized", isError: true)
            return false
        }
        note = trimmedNote.isEmpty ? spoken : "\(trimmedNote) \(spoken)"
        return true
    }

    // MARK: - Sending & Chat Resolution

    @discardableResult
    func send() async -> SentChatOutcome? {
        guard canSend else { return nil }
        // Send ends active Parakeet voice recording first. If transcription fails, keep the shot open.
        guard await finishDictation() else { return nil }
        guard canSend, let destination else { return nil }
        isSending = true
        defer { isSending = false }
        notice = nil

        var attachments: [PendingAttachment] = []
        var includesCloseup = false
        if let image {
            let exported = ShotRenderer.exportAttachments(image, markup, isFullPage: isShowingFullPage)
            includesCloseup = exported.count > 1
            for (index, item) in exported.enumerated() {
                let prepared = await prepareMediaAttachment(
                    data: item.data,
                    contentType: .jpeg,
                    index: index,
                    suggestedName: item.nameStem
                )
                guard let attachment = prepared.attachment else {
                    notice = Notice(text: prepared.error ?? "Could not prepare the picture", isError: true)
                    return nil
                }
                attachments.append(attachment)
            }
        }

        let prompt = SiteShotContext.composePrompt(
            note: trimmedNote,
            pageURL: detectedPageURL,
            isFullPage: isShowingFullPage,
            hasRedMarkup: !markup.strokes.isEmpty,
            includesCloseupCrop: includesCloseup
        )

        if let chatId = destination.chatId {
            return await send(attachments, prompt: prompt, toChat: chatId, destination)
        } else {
            return await startChat(attachments, prompt: prompt, in: destination)
        }
    }

    private func send(
        _ attachments: [PendingAttachment],
        prompt: String,
        toChat chatId: String,
        _ destination: QuickDestination
    ) async -> SentChatOutcome? {
        guard let id = client.enqueueOutboxMessage(
            chatId: chatId,
            projectId: destination.projectId,
            text: prompt,
            attachments: attachments,
            keepsDraft: true
        ) else { return nil }
        reset()
        let sent = await client.sendOutboxMessage(id: id)
        if sent {
            notice = Notice(text: "Sent to \(destination.title)")
            let hint = client.chat(byId: chatId) ?? makeChatHint(
                chatId: chatId,
                title: destination.chatTitle ?? firstHeadline(from: prompt),
                destination: destination,
                engine: client.selectedLaunchEngine
            )
            return SentChatOutcome(chatId: chatId, hint: hint)
        } else {
            notice = Notice(text: "Not sent. The message waits in \(destination.title), you can retry there.", isError: true)
            return nil
        }
    }

    private func startChat(
        _ attachments: [PendingAttachment],
        prompt: String,
        in destination: QuickDestination
    ) async -> SentChatOutcome? {
        let existingIds = Set((client.activeChats + client.recentChats).map(\.id))
        let presets = ProjectLaunchPresets(json: UserDefaults.standard.string(forKey: ProjectLaunchPresets.storageKey) ?? "")
        let preset = presets[destination.projectId] ?? ProjectLaunchPreset(engine: client.selectedLaunchEngine)
        let model = preset.model.isEmpty ? nil : preset.model

        var resolvedChatId: String?
        if !attachments.isEmpty {
            for (index, attachment) in attachments.enumerated() {
                let isFirst = (index == 0)
                let isLast = (index == attachments.count - 1)
                let result = await client.uploadFileToNewChat(
                    projectId: destination.projectId,
                    fileData: attachment.data,
                    filename: attachment.name,
                    caption: isLast ? prompt : "",
                    autoSend: isLast,
                    resetNewChat: isFirst,
                    model: model,
                    engine: preset.engine
                )
                guard result.ok else {
                    notice = Notice(text: result.error ?? "Could not start the chat", isError: true)
                    return nil
                }
                if let cid = result.chatId, !cid.isEmpty {
                    resolvedChatId = cid
                }
            }
        } else {
            let result = await client.createChat(
                projectId: destination.projectId,
                text: prompt,
                model: model,
                engine: preset.engine
            )
            guard result.ok else {
                notice = Notice(text: result.error ?? "Could not start the chat", isError: true)
                return nil
            }
            if let cid = result.chatId, !cid.isEmpty {
                resolvedChatId = cid
            }
        }

        if resolvedChatId == nil || resolvedChatId?.isEmpty == true {
            resolvedChatId = await discoverNewlyCreatedChatId(
                in: destination.projectId,
                excluding: existingIds
            )
        }

        if let model, let chatId = resolvedChatId, !chatId.isEmpty {
            client.rememberModel(model, forChat: chatId)
        }

        let headline = firstHeadline(from: prompt)
        reset()
        notice = Notice(text: "Started a new chat in \(destination.projectName)")

        guard let chatId = resolvedChatId, !chatId.isEmpty else { return nil }
        let hint = client.chat(byId: chatId) ?? makeChatHint(
            chatId: chatId,
            title: headline,
            destination: destination,
            engine: preset.engine
        )
        return SentChatOutcome(chatId: chatId, hint: hint)
    }

    private func discoverNewlyCreatedChatId(in projectId: String, excluding existingIds: Set<String>) async -> String? {
        for _ in 0..<3 {
            await client.refreshStatus()
            let candidates = client.activeChats + client.recentChats
            if let match = candidates.first(where: { !existingIds.contains($0.id) && ($0.projectId == projectId || projectId == LaunchableProject.globalId) }) {
                return match.id
            }
            if let anyNew = candidates.first(where: { !existingIds.contains($0.id) }) {
                return anyNew.id
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return nil
    }

    private func firstHeadline(from prompt: String) -> String {
        let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Website update"
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Website update" : String(trimmed.prefix(90))
    }

    private func makeChatHint(
        chatId: String,
        title: String,
        destination: QuickDestination,
        engine: AgentEngine
    ) -> WatchChatItem {
        let nowISO = ISO8601DateFormatter().string(from: Date())
        return WatchChatItem(
            id: chatId,
            title: title,
            projectName: destination.projectName,
            projectId: destination.projectId,
            stepCount: 1,
            activeSubagents: 0,
            currentAction: "Thinking",
            actionIcon: "sparkles",
            phase: "running",
            startedAt: nowISO,
            lastModifiedAt: nowISO,
            pendingQuestionText: nil,
            engine: engine.rawValue
        )
    }

    private func reset() {
        discardShot()
        note = ""
    }
}
