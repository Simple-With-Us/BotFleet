import Foundation

/// Where a message typed into a conversation that is not the bot's active
/// one goes (BF-2726).
///
/// The rule is the harness's, and it is the same on the Mac window, on the
/// web and on the phone:  while the bot works, the message is queued on the
/// conversation on screen and the bot's active conversation keeps its turn;
/// when the bot is idle, the conversation on screen becomes the active one
/// first and the message goes as an ordinary send.  The native engine, which
/// answers one conversation per bot, can send nothing from another
/// conversation at all.
public enum ConversationSendRoute: Equatable, Sendable {
    /// The harness queues the message on the conversation on screen.
    case perContext
    /// The conversation on screen becomes the active one first.
    case switchThenSend
    /// Nothing can be sent from here.
    case readOnly

    /// The route for a message typed into another conversation of a bot.
    ///
    /// `hasHarness` is false on the native engine, which has no per-context
    /// route and no second conversation to move.
    public static func route(hasHarness: Bool, busy: Bool) -> ConversationSendRoute {
        guard hasHarness else { return .readOnly }
        return busy ? .perContext : .switchThenSend
    }
}
