import SwiftUI
import UIKit

/// What the floating panel holds: a screenshot with marks, a note, and where both go.
@MainActor
final class QuickPanelModel: ObservableObject {
    struct Notice: Equatable {
        let text: String
        var isError = false
    }

    @Published private(set) var image: UIImage?
    @Published var markup = ShotMarkup(imageSize: .zero)
    @Published var tool = ShotTool.area
    @Published var note = ""
    @Published var destination = QuickDestination.from(json: UserDefaults.standard.string(forKey: QuickDestination.storageKey) ?? "") {
        didSet { UserDefaults.standard.set(destination?.json ?? "", forKey: QuickDestination.storageKey) }
    }
    @Published private(set) var notice: Notice?
    @Published private(set) var isLoading = false
    @Published private(set) var isSending = false
    @Published private(set) var isTranscribing = false

    let chrome = ChromeShotModel()
    let recorder = iOSVoiceRecorder()
    private let client = iOSBridgeClient.shared

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canSend: Bool {
        destination != nil && !isSending && !isLoading && !isTranscribing && (image != nil || !trimmedNote.isEmpty)
    }

    // MARK: Screenshot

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
            image = picture
            markup = ShotMarkup(imageSize: picture.size)
            tool = .area
        case .failure(let problem):
            notice = Notice(text: problem.message, isError: true)
        case nil:
            break
        }
    }

    /// A picture from the double tap. Drawing starts at once, an area can still be chosen.
    func receive(_ picture: UIImage) {
        chrome.clear()
        notice = nil
        image = picture
        markup = ShotMarkup(imageSize: picture.size)
        tool = .pen
    }

    func discardShot() {
        image = nil
        markup = ShotMarkup(imageSize: .zero)
        chrome.clear()
    }

    // MARK: Dictation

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

    /// Stops the microphone and adds the words to the note. False when they could not be written down.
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

    // MARK: Sending

    func send() async {
        guard canSend else { return }
        // Send ends the recording too. Without the words nothing goes out, a second tap sends the rest.
        guard await finishDictation() else { return }
        guard canSend, let destination else { return }
        isSending = true
        defer { isSending = false }
        notice = nil

        var attachments: [PendingAttachment] = []
        if let image {
            let prepared = await prepareMediaAttachment(
                data: ShotRenderer.jpeg(image, markup),
                contentType: .jpeg,
                index: 0,
                suggestedName: "screenshot_\(Int(Date().timeIntervalSince1970))"
            )
            guard let attachment = prepared.attachment else {
                notice = Notice(text: prepared.error ?? "Could not prepare the picture", isError: true)
                return
            }
            attachments = [attachment]
        }
        if let chatId = destination.chatId {
            await send(attachments, toChat: chatId, destination)
        } else {
            await startChat(attachments, in: destination)
        }
    }

    private func send(_ attachments: [PendingAttachment], toChat chatId: String, _ destination: QuickDestination) async {
        // The outbox keeps the message on disk, so the panel can be emptied right away.
        guard let id = client.enqueueOutboxMessage(
            chatId: chatId,
            projectId: destination.projectId,
            text: trimmedNote,
            attachments: attachments,
            keepsDraft: true
        ) else { return }
        reset()
        let sent = await client.sendOutboxMessage(id: id)
        notice = sent
            ? Notice(text: "Sent to \(destination.title)")
            : Notice(text: "Not sent. The message waits in \(destination.title), you can retry there.", isError: true)
    }

    private func startChat(_ attachments: [PendingAttachment], in destination: QuickDestination) async {
        let presets = ProjectLaunchPresets(json: UserDefaults.standard.string(forKey: ProjectLaunchPresets.storageKey) ?? "")
        let preset = presets[destination.projectId] ?? ProjectLaunchPreset(engine: client.selectedLaunchEngine)
        let model = preset.model.isEmpty ? nil : preset.model
        let result: (ok: Bool, chatId: String?, error: String?)
        if let attachment = attachments.first {
            result = await client.uploadFileToNewChat(
                projectId: destination.projectId,
                fileData: attachment.data,
                filename: attachment.name,
                caption: trimmedNote,
                model: model,
                engine: preset.engine
            )
        } else {
            result = await client.createChat(projectId: destination.projectId, text: trimmedNote, model: model, engine: preset.engine)
        }
        guard result.ok else {
            notice = Notice(text: result.error ?? "Could not start the chat", isError: true)
            return
        }
        if let model, let chatId = result.chatId { client.rememberModel(model, forChat: chatId) }
        reset()
        notice = Notice(text: "Started a new chat in \(destination.projectName)")
    }

    private func reset() {
        discardShot()
        note = ""
    }
}
