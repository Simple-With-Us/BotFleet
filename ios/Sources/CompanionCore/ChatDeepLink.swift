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
    public static func parseActivityApproval(_ url: URL) -> ActivityApproval? {
        guard isActivityApproval(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty, components.fragment == nil,
              let items = components.queryItems, (5...6).contains(items.count) else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            guard fields[item.name] == nil, let value = item.value else { return nil }
            fields[item.name] = value
        }
        let messageID = fields["message"]
        guard items.count == (messageID == nil ? 5 : 6),
              messageID.map({ $0.utf8.count <= 256 && ConversationImage.isRouteID($0) }) != false,
              let botID = fields["bot"], botID.utf8.count <= 256, ConversationImage.isRouteID(botID),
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
        guard let target = NotificationTarget(
            botId: botID, threadId: threadID, requestId: requestID, kind: kind, approvalPairing: pairing
        ) else { return nil }
        return ActivityApproval(target: target, messageID: messageID)
    }

    public struct ActivityApproval: Sendable {
        public let target: NotificationTarget
        public let messageID: String?
    }

    public enum ApprovalTranscript: Sendable {
        case chronological
        case activeBranch(leafID: String?)
    }

    /// Resolve a pending card from the exact thread's freshly loaded page.
    /// The caller authenticates the pairing and verifies transcript ownership.
    public static func pendingApprovalMessageID(
        for target: NotificationTarget, expectedMessageID: String?,
        messages: [Message], transcript: ApprovalTranscript, requiresSender: Bool
    ) -> String? {
        guard let requestID = target.requestId, target.kind == "approval" || target.kind == "question"
        else { return nil }
        let matches = messages.filter { $0.card?.requestId?.utf8.elementsEqual(requestID.utf8) == true }
        guard matches.count == 1, let message = matches.first,
              expectedMessageID.map({ message.id.utf8.elementsEqual($0.utf8) }) != false,
              message.role == .bot, message.kind == .options,
              let card = message.card, card.isPending, card.isPermission == (target.kind == "approval")
        else { return nil }
        let senderMatches = message.from?.botId.utf8.elementsEqual(target.botId.utf8)
        guard senderMatches != false, !requiresSender || senderMatches == true else { return nil }

        let byID = Dictionary(grouping: messages, by: { Data($0.id.utf8) })
        let cardID = Data(message.id.utf8)
        guard byID[cardID]?.count == 1 else { return nil }
        switch transcript {
        case .chronological:
            return message.id
        case .activeBranch(let leafID):
            // A missing active leaf or missing link must never expose a sibling.
            guard let leafID else { return nil }
            var current = Data(leafID.utf8)
            var visited = Set<Data>()
            while visited.insert(current).inserted, let rows = byID[current], rows.count == 1, let row = rows.first {
                if current == cardID { return message.id }
                guard let parent = row.parentId else { return nil }
                current = Data(parent.utf8)
            }
            return nil
        }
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
