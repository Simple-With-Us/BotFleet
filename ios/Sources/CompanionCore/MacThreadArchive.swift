// Per-thread archive in the Mac window.
//
// The harness owns the archive: a thread carries `archivedAt` (epoch
// milliseconds, absent while the thread is live) and `PATCH
// /api/bots/:id/tasks/:tid` with `{"archived": true}` or `{"archived":
// false}` puts one conversation away or brings it back (BF-2769).
//
// Archiving hides ONE conversation from the active list and never stops
// it: the transcript stays, the bot keeps working it, and nothing
// unarchives a thread on its own.  A thread that is running right now
// refuses to be put away, and the harness says so in its own words.
//
// The rules live here rather than in a view, so `swift test` can hold
// them to the harness's answers.
import Foundation

/// Which conversations the Mac window shows, and where.
public enum MacThreadArchive {
    /// Whether the harness has put this conversation away.  The stamp says
    /// when it was put away, and it never expires on its own.
    public static func isArchived(_ task: BotTask) -> Bool {
        task.archivedAt != nil
    }

    public static func isArchived(threadId: String, of bot: Bot) -> Bool {
        bot.tasks?.contains { $0.threadId.utf8.elementsEqual(threadId.utf8) && isArchived($0) } == true
    }

    /// The conversations the window lists under Conversations: the bot's
    /// other conversations, newest first, less the archived ones.
    ///
    /// `keepInPlace` is the conversation on screen.  An archived
    /// conversation stays in the list while it is being read, so putting
    /// it away never moves it out from under the person reading it --
    /// the same rule the snooze order keeps for the conversation on
    /// screen (`ThreadSnooze.ordered`).
    public static func activeThreads(of bot: Bot, keepInPlace: String? = nil) -> [BotTask] {
        MacThreadList.otherThreads(of: bot).filter { task in
            !isArchived(task) || task.threadId == keepInPlace
        }
    }

    /// The conversations the window lists under Archived: the bot's other
    /// conversations that the harness has put away, newest first.
    ///
    /// The conversation on screen is not repeated there: it stays in
    /// Conversations while it is being read.
    public static func archivedThreads(of bot: Bot, keepInPlace: String? = nil) -> [BotTask] {
        MacThreadList.otherThreads(of: bot).filter { task in
            isArchived(task) && task.threadId != keepInPlace
        }
    }

    /// The bot's own conversation when the harness has put it away and the
    /// window is not reading it.  The Main Thread row names
    /// that conversation, so an archived one belongs under Archived rather
    /// than under Conversations -- unless it is the conversation on screen,
    /// which stays where it is for the same reason every other archived
    /// conversation does.
    public static func archivedMainThread(of bot: Bot, onScreen: Bool = false) -> BotTask? {
        guard let task = archivedMainThreadTask(of: bot), !onScreen else { return nil }
        return task
    }

    /// The bot's own conversation when the harness has put it away, wherever
    /// the window lists it.  What the Main Thread row's own
    /// action reads.
    public static func archivedMainThreadTask(of bot: Bot) -> BotTask? {
        guard let task = (bot.tasks ?? []).first(where: { $0.threadId == bot.threadId }),
              isArchived(task) else { return nil }
        return task
    }
}
