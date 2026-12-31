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
        default:
            return failure("Update \(ProductName.display)")
        }
    }

    private static func projects() async -> [String: Any] {
        let live = await SharedBridgeAPI.fetchStatusAndSaveSnapshot()
        guard let snapshot = live ?? SharedBridgeStore.loadSnapshot() else { return failure("Cannot reach Mac") }
        var seen = Set<String>()
        let rows = snapshot.projects.compactMap { project -> [String: Any]? in
            let id = project.projectId.isEmpty ? project.name : project.projectId
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return ["id": id, "name": project.name]
        }
        return ["ok": true, "projects": rows]
    }

    private static func failure(_ text: String) -> [String: Any] {
        ["ok": false, "error": text]
    }
}
