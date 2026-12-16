// The Live Activity's contract — compiled into both the app and the widget
// extension, so the two agree on what a bot's island says.
//
// One activity per bot that is doing something: needs you, working, or
// has an unread message. Quiet, already-read bots have no activity.
#if canImport(ActivityKit) && !os(macOS)
import ActivityKit
import AppIntents
import Foundation

struct BotActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// `BotState.rawValue` — the face to wear.
        var face: String
        /// "needsYou" | "working" | "toReview"
        var kind: String
        /// "Scout needs you", "Forge is working"
        var headline: String
        /// The question, or what it is doing.
        var line: String
        /// A pending card to answer, when kind == needsYou.
        var requestId: String?
        var options: [String]
        /// A permission card answers allow/deny; a question answers with text.
        var isPermission: Bool
        /// When this kind began — the island's timer and ring count from it.
        var since: Date
        /// Local prepared still; absent on legacy and push-to-start content.
        var avatar: BotActivityAvatar? = nil
        /// The current mascot color, which can change after the activity starts.
        var avatarColor: String? = nil
        var messageId: String? = nil
    }

    var botId: String
    var threadId: String
    var approvalPairingId: String? = nil
    var name: String
    /// BotPalette colour name.
    var color: String
}

/// Answer from the island or the lock screen. A `LiveActivityIntent` runs in
/// the app's own process, so the app wires `handler` at launch and the
/// widget copy of this type never performs anything itself.
struct AnswerApprovalIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Answer"
    static var isDiscoverable = false
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @Parameter(title: "Bot") var botId: String
    @Parameter(title: "Thread") var threadId: String
    @Parameter(title: "Request") var requestId: String
    @Parameter(title: "Choice") var choice: String
    @Parameter(title: "Permission") var isPermission: Bool
    @Parameter(title: "Pairing") var pairingId: String
    @Parameter(title: "Message") var messageId: String?

    init() {}
    init(botId: String, threadId: String, requestId: String, choice: String, isPermission: Bool,
         pairingId: String, messageId: String? = nil) {
        self.botId = botId
        self.threadId = threadId
        self.requestId = requestId
        self.choice = choice
        self.isPermission = isPermission
        self.pairingId = pairingId
        self.messageId = messageId
    }

    /// Set by the app at launch. Nil in the widget extension.
    @MainActor static var handler: ((_ botId: String, _ threadId: String, _ requestId: String,
                                     _ choice: String, _ isPermission: Bool, _ pairingId: String,
                                     _ messageId: String?) async throws -> Void)?

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handler = Self.handler else { throw AnswerUnavailable() }
        try await handler(botId, threadId, requestId, choice, isPermission, pairingId, messageId)
        return .result()
    }

    private struct AnswerUnavailable: LocalizedError {
        var errorDescription: String? { "BotFleet couldn’t deliver that answer." }
    }
}
#endif

