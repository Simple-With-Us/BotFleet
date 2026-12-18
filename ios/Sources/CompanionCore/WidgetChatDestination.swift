import Foundation

/// A widget can request navigation, never an answer or a task switch.
/// The Home Screen extension knows only a constant URL. The selected
/// conversation stays in the app's private preferences.
public struct WidgetChatDestination: Equatable, Sendable {
    public let botID: String
    public let threadID: String
    private let origin: NotificationTarget.ApprovalPairing

    public init?(botID: String, threadID: String, localPairingID: String) {
        self.init(botID: botID, threadID: threadID, origin: .local(localPairingID))
    }

    private init?(botID: String, threadID: String, origin: NotificationTarget.ApprovalPairing) {
        guard Self.valid(botID), Self.valid(threadID) else { return nil }
        switch origin {
        case .local(let id):
            guard Self.valid(id), id.utf8.count <= 250 else { return nil }
        case .remote(let id):
            guard Self.valid(id) else { return nil }
        }
        self.botID = botID
        self.threadID = threadID
        self.origin = origin
    }

    public init?(saved: [String]?) {
        guard let saved, saved.count == 3 else { return nil }
        self.init(botID: saved[1], threadID: saved[2], localPairingID: saved[0])
    }

    public var saved: [String]? {
        guard case .local(let id) = origin else { return nil }
        return [id, botID, threadID]
    }

    public var needsDeviceIdentity: Bool {
        if case .remote = origin { return true }
        return false
    }

    public func matches(local: String, authenticatedDeviceID: String?) -> Bool {
        guard Self.valid(local) else { return false }
        switch origin {
        case .local(let id): return id.utf8.elementsEqual(local.utf8)
        case .remote(let id): return authenticatedDeviceID?.utf8.elementsEqual(id.utf8) == true
        }
    }

    public func owns(_ bot: Bot) -> Bool {
        guard bot.id.utf8.elementsEqual(botID.utf8), bot.hidden != true else { return false }
        let tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }
        return tasks.count <= 1 && tasks.first?.archivedAt == nil
            && (bot.threadId.utf8.elementsEqual(threadID.utf8) || tasks.count == 1)
    }

    public static func isWidgetURL(_ url: URL) -> Bool {
        guard CompanionURLScheme.accepts(url.scheme), let host = url.host?.lowercased() else { return false }
        return host == "home-chat" || host == "activity-chat"
    }

    public static func isHomeURL(_ url: URL) -> Bool {
        guard let parts = components(url, host: "home-chat") else { return false }
        return parts.query == nil
    }

    public static func activity(_ url: URL) -> Self? {
        guard let parts = components(url, host: "activity-chat"),
              let items = parts.queryItems, items.count == 3 else { return nil }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value, values[item.name] == nil else { return nil }
            values[item.name] = value
        }
        guard let bot = values["bot"], let thread = values["thread"], let stamp = values["pairing"] else { return nil }
        let origin: NotificationTarget.ApprovalPairing = stamp.hasPrefix("local:")
            ? .local(String(stamp.dropFirst("local:".count))) : .remote(stamp)
        return Self(botID: bot, threadID: thread, origin: origin)
    }

    private static func valid(_ value: String) -> Bool {
        value.utf8.count <= 256 && ConversationImage.isRouteID(value)
    }

    private static func components(_ url: URL, host: String) -> URLComponents? {
        guard url.absoluteString.utf8.count <= 3_072, CompanionURLScheme.accepts(url.scheme),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host?.lowercased() == host, parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty, parts.fragment == nil else { return nil }
        return parts
    }
}
