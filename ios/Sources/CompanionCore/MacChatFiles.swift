import Foundation

public struct MacChatFileConnection: Hashable, Sendable {
    public let generation: UUID
    public let host: MacComposerHost

    public init(generation: UUID, host: MacComposerHost) {
        self.generation = generation
        self.host = host
    }

    public func owns(_ target: MacComposerTarget) -> Bool {
        generation == target.generation && host == target.address.host
    }
}

public struct MacChatFileConversation: Identifiable, Sendable {
    public let target: MacComposerTarget
    public let botID: String
    public let botName: String
    public let title: String
    public let activity: Double
    public var id: MacComposerTarget { target }

    /// The roster names the authorization for each stored bot conversation.
    /// A thread claimed by different owners cannot identify a library row.
    public static func authorized(
        bots: [Bot], rooms: [Room], connection: MacChatFileConnection
    ) -> [Self] {
        let botCounts = Dictionary(grouping: bots, by: \.id).mapValues(\.count)
        let roomThreads = Set(rooms.flatMap { [$0.threadId] + ($0.tasks ?? []).map(\.threadId) })
        let threadClaims = bots.flatMap { Array(Set([$0.threadId] + ($0.tasks ?? []).map(\.threadId))) }
        let threadCounts = Dictionary(grouping: threadClaims, by: { $0 }).mapValues(\.count)
        let candidates = bots.flatMap { bot -> [Self] in
            guard botCounts[bot.id] == 1, ConversationImage.isRouteID(bot.id) else { return [] }
            let tasks = Dictionary(grouping: bot.tasks ?? [], by: \.threadId)
            return Set(tasks.keys).union([bot.threadId]).compactMap { threadID in
                guard ConversationImage.isRouteID(threadID), !roomThreads.contains(threadID),
                      threadCounts[threadID] == 1, (tasks[threadID]?.count ?? 0) <= 1 else { return nil }
                let task = tasks[threadID]?.first
                let address = MacComposerDraftAddress(host: connection.host, destination: .bot(bot.id), threadId: threadID)
                return Self(
                    target: .init(generation: connection.generation, address: address), botID: bot.id, botName: bot.name,
                    title: task?.title ?? "Main Conversation",
                    activity: task?.lastActivity ?? task?.lastMessage?.at ?? task?.createdAt ?? bot.createdAt
                )
            }
        }
        return candidates.sorted {
            $0.activity == $1.activity ? $0.target.threadId < $1.target.threadId : $0.activity > $1.activity
        }
    }
}

/// A metadata-only reference to a file in a stored user message. The path
/// contributes to identity and never becomes a URL or a filesystem input.
public struct MacChatFileItem: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public let target: MacComposerTarget
        public let messageID: String
        fileprivate let path: Data
        fileprivate let image: Bool
    }

    public let id: ID
    public let filename: String
    public let excerpt: String
    public let date: Date
    public var isImage: Bool { id.image }

    public static func referenced(in message: Message, conversation: MacChatFileConversation) -> [Self] {
        guard message.role == .user, message.kind == .text, message.queued != true, message.queueId != message.id,
              ConversationImage.isRouteID(message.id), let text = message.text,
              text.utf8.count <= 256 * 1_024, text.contains("<attached-") else { return [] }
        let parts = ChatAttachments.split(text)
        let excerpt = String(parts.display.prefix(200))
        var seen = Set<ID>()
        let paths = parts.files.map { ($0, false) } + parts.images.map { ($0, true) }
        return paths.compactMap { path, image in
            guard let name = storedName(path) else { return nil }
            let id = ID(target: conversation.target, messageID: message.id, path: Data(path.utf8), image: image)
            guard seen.insert(id).inserted else { return nil }
            return Self(id: id, filename: name, excerpt: excerpt, date: message.date)
        }
    }

    public func isStillReferenced(in messages: [Message], conversation: MacChatFileConversation) -> Bool {
        guard conversation.target == id.target else { return false }
        let exactRows = messages.filter { $0.id.utf8.elementsEqual(id.messageID.utf8) }
        guard exactRows.count == 1, let row = exactRows.first else { return false }
        return Self.referenced(in: row, conversation: conversation).contains { $0.id == id }
    }

    public func matches(query: String, conversation: MacChatFileConversation) -> Bool {
        guard conversation.target == id.target else { return false }
        let words = query.prefix(512).split(whereSeparator: \.isWhitespace)
        let fields = [filename, excerpt, conversation.botName, conversation.title]
        return words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(String(word)) } }
    }

    private static func storedName(_ path: String) -> String? {
        guard path.utf8.count <= 4_096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let normalized: String
        if path.hasPrefix("/"), !path.contains("\\") {
            normalized = path
        } else {
            let drive = Array(path.utf8.prefix(3))
            guard drive.count == 3, (65...90).contains(drive[0]) || (97...122).contains(drive[0]),
                  drive[1] == 58, drive[2] == 47 || drive[2] == 92 else { return nil }
            normalized = path.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        }
        let segments = normalized.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2, segments.dropLast().last == "attachments",
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), let name = segments.last else { return nil }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              id.uuidString.lowercased() == parts[0].lowercased(),
              (1...8).contains(parts[1].utf8.count),
              parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return String(name)
    }
}
