import Foundation

/// Picks the chats for a widget that has room for more than the active ones.
public enum DashboardChatOrder {
    /// Chats that wait for an answer come first, then the ones at work, then the other active ones.
    /// Recent chats only fill the space that is left. Inside each group the server's order stays.
    public static func pick<Chat: Identifiable>(
        active: [Chat],
        recent: [Chat],
        limit: Int,
        isWaiting: (Chat) -> Bool,
        isWorking: (Chat) -> Bool
    ) -> [Chat] {
        let waiting = active.filter(isWaiting)
        let working = active.filter { !isWaiting($0) && isWorking($0) }
        let rest = active.filter { !isWaiting($0) && !isWorking($0) }
        var seen = Set<Chat.ID>()
        let ordered = (waiting + working + rest + recent).filter { seen.insert($0.id).inserted }
        return Array(ordered.prefix(max(0, limit)))
    }
}
