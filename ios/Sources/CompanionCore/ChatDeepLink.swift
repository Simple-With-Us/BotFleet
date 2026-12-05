import Foundation

/// Lock-screen Live Activity tap target, and any other in-app jump to a
/// specific bot thread. Pairing stays on `<scheme>://pair`; this host is
/// `<scheme>://chat`. New builds emit `botfleet-ios`; parsers still accept
/// the legacy `botfleet` scheme so older links keep working.
/// The link carries bot and thread IDs without a host identity. The phone
/// resolves it against the selected authenticated host and declines known
/// cross-host cache collisions.
public enum ChatDeepLink: Sendable {
    public enum Conversation: Equatable, Sendable {
        case bot(Bot)
        case room(Room)

        public func hasSameOwner(as other: Conversation) -> Bool {
            switch (self, other) {
            case let (.bot(left), .bot(right)): return left.id.utf8.elementsEqual(right.id.utf8)
            case let (.room(left), .room(right)): return left.id.utf8.elementsEqual(right.id.utf8)
            default: return false
            }
        }
    }

    public static let scheme = CompanionURLScheme.primary
    public static let legacyScheme = CompanionURLScheme.legacy
    public static let host = "chat"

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

    public static func recognizes(_ url: URL) -> Bool {
        CompanionURLScheme.accepts(url.scheme) && url.host?.lowercased() == host
    }

    public static func parse(_ url: URL) -> (botId: String, threadId: String)? {
        guard recognizes(url) else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func values(_ short: String, _ alias: String) -> [String] {
            items.filter { $0.name == short || $0.name == alias }
                .compactMap { nonempty($0.value?.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let pathBot = url.path.split(separator: "/").map(String.init).first
        let botValues = values("bot", "botId")
        let botId = botValues.isEmpty ? nonempty(pathBot) : matchingIdentifier(botValues)
        let threadId = matchingIdentifier(values("thread", "threadId"))
        guard let botId, let threadId else { return nil }
        return (botId, threadId)
    }

    /// Resolve against the authenticated host's roster.  An active Room
    /// transcript link may name the Room itself or the bot from its activity card.
    public static func conversation(botId: String, threadId: String, in fleet: Fleet) -> Conversation? {
        let bots = fleet.bots.filter { bot in
            bot.threadId == threadId || bot.tasks?.contains { $0.threadId == threadId } == true
        }
        let rooms = fleet.groups.filter { $0.threadId == threadId }
        if bots.count == 1, rooms.isEmpty, let bot = bots.first {
            let matchingThreads = ([bot.threadId] + (bot.tasks ?? []).map(\.threadId)).filter { $0 == threadId }
            if bot.id.utf8.elementsEqual(botId.utf8),
               matchingThreads.allSatisfy({ $0.utf8.elementsEqual(threadId.utf8) }),
               fleet.bots.filter({ $0.id == bot.id }).count == 1 {
                return .bot(bot)
            }
        }
        if rooms.count == 1, bots.isEmpty, let room = rooms.first,
           room.threadId.utf8.elementsEqual(threadId.utf8),
           room.id.utf8.elementsEqual(botId.utf8)
                || room.memberIds.contains(where: { $0.utf8.elementsEqual(botId.utf8) }),
           fleet.groups.filter({ $0.id == room.id }).count == 1 {
            return .room(room)
        }
        return nil
    }

    private static func matchingIdentifier(_ values: [String]) -> String? {
        guard let first = values.first, values.allSatisfy({ $0.utf8.elementsEqual(first.utf8) }) else { return nil }
        return first
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
