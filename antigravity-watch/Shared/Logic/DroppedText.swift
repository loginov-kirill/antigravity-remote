import Foundation

/// Adds a link or a piece of text dragged from another app to an unsent message.
public enum DroppedText {
    /// One line continues the message, several lines start on a line of their own. What is already
    /// typed is never changed.
    public static func append(_ dropped: String, to draft: String) -> String {
        let addition = dropped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty else { return draft }
        guard let last = draft.unicodeScalars.last else { return addition }
        if CharacterSet.whitespacesAndNewlines.contains(last) { return draft + addition }
        let isOneLine = addition.rangeOfCharacter(from: .newlines) == nil
        return draft + (isOneLine ? " " : "\n") + addition
    }
}
