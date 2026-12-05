import Foundation

/// Where a message typed into a conversation that is not the bot's active
/// one goes (BF-2726).
///
/// The rule is the harness's, and it is the same on the Mac window, on the
/// web and on the phone:  while the bot works, the message is queued on the
/// conversation on screen and the bot's active conversation keeps its turn;
/// when the bot is idle, the conversation on screen becomes the active one
/// first and the message goes as an ordinary send. A companion that
/// advertises direct conversation sends accepts the on-screen thread without
/// an active-task switch.
public enum ConversationSendRoute: Equatable, Sendable {
    /// Send directly to the conversation on screen.
    case perContext
    /// The conversation on screen becomes the active one first.
    case switchThenSend
    /// Nothing can be sent from here.
    case readOnly

    /// The route for a message typed into another conversation of a bot.
    ///
    /// When the send needs the active endpoint, it can switch only if the
    /// bot is idle. The detached endpoint already queues when the bot is busy.
    public static func route(
        hasHarness: Bool, busy: Bool, supportsDirectConversationSend: Bool = false,
        requiresActiveConversation: Bool = false
    ) -> ConversationSendRoute {
        guard hasHarness else { return .readOnly }
        if requiresActiveConversation { return busy ? .readOnly : .switchThenSend }
        return busy || supportsDirectConversationSend ? .perContext : .switchThenSend
    }
}
