import Foundation

/// Lock-screen Live Activity tap target, and any other in-app jump to a
/// specific bot thread. Pairing stays on `<scheme>://pair`; this host is
/// `<scheme>://chat`. New builds emit `botfleet-ios`; parsers still accept
/// the legacy `botfleet` scheme so older links keep working.
public enum ChatDeepLink: Sendable {
    public static let scheme = CompanionURLScheme.primary
    public static let legacyScheme = CompanionURLScheme.legacy
    public static let host = "chat"
    private static let approvalHost = "activity-approval"

    public static func url(botId: String, threadId: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [
            URLQueryItem(name: "bot", value: botId),
            URLQueryItem(name: "thread", value: threadId),
        ]
        return components.url
    }

    public static func parse(_ url: URL) -> (botId: String, threadId: String)? {
        guard CompanionURLScheme.accepts(url.scheme) else { return nil }
        guard url.host?.lowercased() == host else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let pathBot = url.path.split(separator: "/").map(String.init).first
        let botId = nonempty(value("bot") ?? value("botId") ?? pathBot)
        let threadId = nonempty(value("thread") ?? value("threadId"))
        guard let botId, let threadId else { return nil }
        return (botId, threadId)
    }

    public static func isActivityApproval(_ url: URL) -> Bool {
        CompanionURLScheme.accepts(url.scheme) && url.host?.lowercased() == approvalHost
    }

    /// Pending-card links always name the matching pairing. They have their
    /// own host so an invalid approval cannot fall through as a chat link.
    public static func parseActivityApproval(_ url: URL) -> NotificationTarget? {
        guard isActivityApproval(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty, components.fragment == nil,
              let items = components.queryItems, items.count == 5 else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            guard fields[item.name] == nil, let value = item.value else { return nil }
            fields[item.name] = value
        }
        guard let botID = fields["bot"], botID.utf8.count <= 256, ConversationImage.isRouteID(botID),
              let threadID = fields["thread"], threadID.utf8.count <= 256, ConversationImage.isRouteID(threadID),
              let requestID = fields["request"], !requestID.isEmpty, requestID.utf8.count <= 512,
              requestID.utf8.elementsEqual(requestID.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
              !requestID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let stamp = fields["pairing"], stamp.utf8.count <= 256,
              let kind = fields["kind"], kind == "approval" || kind == "question" else { return nil }
        let pairing: NotificationTarget.ApprovalPairing
        if stamp.hasPrefix("local:") {
            let slot = String(stamp.dropFirst("local:".count))
            guard ConversationImage.isRouteID(slot) else { return nil }
            pairing = .local(slot)
        } else {
            guard ConversationImage.isRouteID(stamp) else { return nil }
            pairing = .remote(stamp)
        }
        return NotificationTarget(
            botId: botID, threadId: threadID, requestId: requestID, kind: kind, approvalPairing: pairing
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    public struct Request: Sendable {
        public enum Destination: Sendable {
            case bot(Bot)
            case room(Room)
        }

        private let botId: String
        public let threadId: String
        private let pairingID: String

        public init(botId: String, threadId: String, pairingID: String) {
            self.botId = botId
            self.threadId = threadId
            self.pairingID = pairingID
        }

        public func resolve(in state: CompanionState, pairingID currentPairingID: String?) -> Destination? {
            guard currentPairingID == pairingID else { return nil }
            if let bot = state.bot(botId), bot.threadId == threadId
                || bot.tasks?.contains(where: { $0.threadId == threadId }) == true {
                return .bot(bot)
            }
            // Legacy room links can name the bot that produced the activity.
            if let room = state.room(forThread: threadId), room.id == botId || room.memberIds.contains(botId) {
                return .room(room)
            }
            return nil
        }

        /// Apply the read pin only after the caller has fetched the retained
        /// page. A changed pairing or vanished thread leaves the store alone.
        public func open(
            in state: inout CompanionState, pairingID currentPairingID: String?, retainedPage: ThreadPage?
        ) -> Destination? {
            guard let destination = resolve(in: state, pairingID: currentPairingID) else { return nil }
            if case .bot(let bot) = destination {
                guard bot.threadId == threadId || retainedPage != nil else { return nil }
                state.viewThread(botId: bot.id, threadId: threadId)
                if let retainedPage {
                    state.threadTranscriptLoaded(
                        threadId: threadId, messages: retainedPage.messages, hasMore: retainedPage.hasMore
                    )
                }
            }
            return destination
        }
    }
}
