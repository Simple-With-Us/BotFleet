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

    /// Whether the bot still lists `threadId`: its active conversation or
    /// one of its others.  A conversation the roster no longer names is not
    /// shown, whatever the window picked before.
    public static func lists(_ threadId: String, of bot: Bot) -> Bool {
        threadId == bot.threadId || (bot.tasks ?? []).contains { $0.threadId == threadId }
    }

    /// The conversation a bot gained between two snapshots of it, in the
    /// order the newer one lists them; nil when it gained none.  What the
    /// window shows after File › New Thread… opens one.
    public static func addedThread(before old: Bot, after new: Bot) -> BotTask? {
        let known = Set((old.tasks ?? []).map(\.threadId) + [old.threadId])
        return new.tasks?.first { !known.contains($0.threadId) }
    }

    /// Whether the window must ask the store for the page of the
    /// conversation on screen.  A pin under this bot whose page is held, or
    /// is being read, needs nothing; any other state does, which is what
    /// makes choosing a conversation again retry a read that failed.
    public static func pageNeedsReading(pinnedHere: Bool, loaded: Bool, inFlight: Bool) -> Bool {
        !(pinnedHere && (loaded || inFlight))
    }

    /// Where a composer send goes while one of a bot's other conversations
    /// is on screen, which is the rule the web store applies too.
    public enum SendRoute: Equatable, Sendable {
        /// The harness queues the message on the conversation on screen, and
        /// the bot's active conversation keeps its turn.
        case perContext
        /// The conversation on screen becomes the bot's active one first,
        /// then the message goes as an ordinary send.
        case switchThenSend
        /// Nothing can be sent from here: the native engine answers only
        /// the bot's active conversation.
        case readOnly
    }

    public static func sendRoute(hasHarness: Bool, busy: Bool) -> SendRoute {
        guard hasHarness else { return .readOnly }
        return busy ? .perContext : .switchThenSend
    }

    /// The conversation Stop interrupts.  It is the one on screen while a
    /// turn runs there, since a message sent into a conversation the harness
    /// found idle starts its turn in that conversation; and otherwise the
    /// bot's active conversation while another one is being read, or the one
    /// on screen.
    public static func stopTarget(
        onScreen: String?,
        screenIsStreaming: Bool,
        otherThreadShown: Bool,
        activeThread: String?
    ) -> String? {
        if let onScreen, screenIsStreaming { return onScreen }
        return otherThreadShown ? activeThread : onScreen
    }
}
