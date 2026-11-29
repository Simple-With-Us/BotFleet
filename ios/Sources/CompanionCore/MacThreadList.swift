import Foundation

/// The conversations the Mac window lists for a bot beside its active one
/// (BF-2727).
///
/// A bot keeps one active conversation and may hold others that were opened
/// on the phone or the web.  The window lists those others under its Main
/// Thread row.  Reading one is passive: the bot's active conversation, its
/// turn and its routing are never moved by what the window shows, and the
/// page is kept live by the same message frames every thread gets.
public enum MacThreadList {
    /// A bot's other conversations, newest first.  A conversation no
    /// harness has stamped with activity is placed by when it was opened,
    /// and two with the same moment keep their id order, so the list is the
    /// same on every read.
    public static func otherThreads(of bot: Bot) -> [BotTask] {
        (bot.tasks ?? [])
            .filter { $0.threadId != bot.threadId }
            .sorted { lhs, rhs in
                let left = activity(lhs), right = activity(rhs)
                return left != right ? left > right : lhs.threadId < rhs.threadId
            }
    }

    /// The moment a conversation was last touched.
    private static func activity(_ task: BotTask) -> Double {
        task.lastActivity ?? task.createdAt
    }

    /// A conversation's name for the window.  An unnamed one still reads as
    /// a conversation rather than as an empty row.
    public static func title(_ task: BotTask) -> String {
        let trimmed = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Thread" : trimmed
    }

    /// Whether `threadId` is one of `bot`'s conversations other than its
    /// active one.  The active conversation, a room's thread, a conversation
    /// of another bot and no thread at all are all false.
    public static func isOtherThread(_ threadId: String?, of bot: Bot?) -> Bool {
        guard let threadId, let bot, threadId != bot.threadId else { return false }
        return (bot.tasks ?? []).contains { $0.threadId == threadId }
    }
}
