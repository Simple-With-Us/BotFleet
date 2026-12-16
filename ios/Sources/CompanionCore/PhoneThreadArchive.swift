import Foundation

/// Keep the conversation on screen in its usual place until the reader leaves.
/// The task sheet and the tab bar must agree on which conversations are visible.
public struct PhoneThreadArchive: Sendable {
    public let visible: [BotTask]
    public let archived: [BotTask]

    public init(bot: Bot, viewing: String?) {
        let open = viewing ?? bot.threadId
        let tasks = bot.tasks ?? []
        visible = ThreadSnooze.ordered(
            tasks.filter { $0.archivedAt == nil || $0.threadId == open },
            keepInPlace: [bot.threadId, open]
        )
        archived = tasks.filter { $0.archivedAt != nil && $0.threadId != open }
            .sorted { ($0.archivedAt ?? 0) > ($1.archivedAt ?? 0) }
    }
}

extension CompanionState {
    /// An intervening roster frame takes precedence over a delayed PATCH reply.
    /// Preserve all other task fields, including a rename or snooze in flight.
    @discardableResult
    public mutating func applyArchiveReply(
        _ reply: BotTask, botID: String, original: BotTask, archived: Bool
    ) -> Bool {
        guard reply.threadId == original.threadId, (reply.archivedAt != nil) == archived,
              let index = bots.firstIndex(where: { $0.id == botID }),
              var tasks = bots[index].tasks,
              let row = tasks.firstIndex(where: { $0.threadId == original.threadId }),
              tasks[row].archivedAt == original.archivedAt else { return false }
        tasks[row].archivedAt = reply.archivedAt
        bots[index].tasks = tasks
        return true
    }
}
