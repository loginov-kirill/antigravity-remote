import Foundation

/// A picture on its way from the share sheet to the app. iOS gives a share extension no microphone, so
/// the spoken part happens in the app, with the lines, the words and the chat already chosen.
struct ShareHandoff: Codable, Equatable {
    static let linkHost = "share-voice"
    static var link: URL? { URL(string: "antigravity-remote://\(linkHost)") }
    /// An older picture is a forgotten one and must not open by itself.
    static let lifetime: TimeInterval = 600

    let createdAt: Date
    /// JPEG with the same pixel size the lines were drawn on.
    let picture: Data
    let markup: ShotMarkup
    let note: String
    /// nil when nothing was picked, then the app chooses as usual.
    let destination: QuickTarget?

    struct QuickTarget: Codable, Equatable {
        let projectId: String
        let projectName: String
        var chatId: String?
        var chatTitle: String?
    }

    func isFresh(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age >= -60 && age < Self.lifetime
    }

    /// A property list keeps the picture as bytes, JSON would make it a third larger.
    var encoded: Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(self)
    }

    static func decode(_ data: Data) -> ShareHandoff? {
        try? PropertyListDecoder().decode(ShareHandoff.self, from: data)
    }
}

/// The text that goes with pictures sent straight from the share sheet.
enum ShareMessage {
    static let redInk = "Red lines on the attached picture mark the exact spots this is about."

    static func text(_ written: String, hasRedInk: Bool) -> String {
        guard hasRedInk else { return written }
        return written.isEmpty ? redInk : "\(written)\n\n\(redInk)"
    }
}
