import Foundation
import SafariServices

/// Answers the page editor in Safari. The extension's scripts never see the key to the Mac: they hand
/// a request to this process, which signs it and sends it over the same routes as the share extension.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        Task {
            let reply = await Self.answer(message)
            let response = NSExtensionItem()
            response.userInfo = [SFExtensionMessageKey: reply]
            context.completeRequest(returningItems: [response], completionHandler: nil)
        }
    }

    private static func answer(_ message: [String: Any]) async -> [String: Any] {
        guard SharedBridgeStore.loadCredentials().isConfigured else {
            return failure("Open \(ProductName.display) and connect it to your Mac first")
        }
        switch message["kind"] as? String {
        case "edit":
            return await SharedBridgeAPI.editPage(payload: message["payload"] as? [String: Any] ?? [:])
        case "projects":
            return await projects()
        case "voice":
            guard let encoded = message["audio"] as? String, let audio = Data(base64Encoded: encoded), !audio.isEmpty else {
                return failure("The recording is empty")
            }
            return await SharedBridgeAPI.transcribe(audio: audio, lang: message["lang"] as? String ?? "en-US")
        case "code":
            guard let projectId = message["projectId"] as? String, !projectId.isEmpty,
                  let text = message["text"] as? String, !text.isEmpty else {
                return failure("Pick a project first")
            }
            let created = await SharedBridgeAPI.createChat(projectId: projectId, text: text)
            guard created.ok else { return failure(created.error ?? "Could not start the chat") }
            return ["ok": true, "chatId": created.chatId ?? ""]
        case "chats":
            return await chats()
        case "send":
            guard let chatId = message["chatId"] as? String, !chatId.isEmpty,
                  let text = message["text"] as? String, !text.isEmpty else {
                return failure("Pick a chat first")
            }
            let sent = await SharedBridgeAPI.sendMessage(
                chatId: chatId,
                projectId: message["projectId"] as? String ?? "",
                text: text
            )
            guard sent.ok else { return failure(sent.error ?? "Could not send") }
            return ["ok": true, "chatId": chatId]
        default:
            return failure("Update \(ProductName.display)")
        }
    }

    private static func projects() async -> [String: Any] {
        guard let found = await SharedBridgeAPI.fetchProjects() else { return failure("Cannot reach Mac") }
        return ["ok": true, "projects": found.map { ["id": $0.id, "name": $0.name] }]
    }

    /// The chats a selection can go to: the ones at work first, then the latest.
    private static func chats() async -> [String: Any] {
        guard let snapshot = await SharedBridgeAPI.fetchStatusAndSaveSnapshot() else { return failure("Cannot reach Mac") }
        var seen = Set<String>()
        let found = (snapshot.activeChats + snapshot.recentChats).filter { seen.insert($0.id).inserted }.prefix(12)
        return ["ok": true, "chats": found.map {
            ["id": $0.id, "title": $0.title, "projectId": $0.projectId, "projectName": $0.projectName]
        }]
    }

    private static func failure(_ text: String) -> [String: Any] {
        ["ok": false, "error": text]
    }
}
