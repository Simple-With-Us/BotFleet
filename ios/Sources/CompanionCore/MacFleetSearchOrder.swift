import Foundation

public enum MacFleetSearchOrder {
    public struct Chat: Identifiable, Equatable, Sendable {
        public let id: MacComposerDestination
        public let name: String
    }

    public struct MessageKey: Hashable, Sendable {
        private let threadID: Data
        private let messageID: Data

        public init(_ hit: SearchHit) {
            threadID = Data(hit.threadId.utf8)
            messageID = Data(hit.messageId.utf8)
        }
    }

    public enum Direction: Equatable { case previous, next }

    public static func chats(in state: CompanionState, matching query: String) -> [Chat] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.utf8.count <= 512 else { return [] }

        func activity(_ threadID: String, createdAt: Double, tasks: [BotTask]?) -> Double {
            let tasks = tasks ?? []
            let threads = [threadID] + tasks.map(\.threadId)
            return ChatListOrder.activity(
                createdAt: createdAt,
                taskActivities: tasks.map { $0.lastActivity ?? $0.lastMessage?.at ?? $0.createdAt },
                loadedMessageAt: threads.compactMap { state.transcript(forThread: $0).last?.at }.max()
            )
        }

        let botCounts = Dictionary(grouping: state.bots, by: \.id).mapValues(\.count)
        let roomCounts = Dictionary(grouping: state.rooms, by: \.id).mapValues(\.count)
        let bots = ChatListOrder.stableOrder(state.bots.filter { $0.hidden != true && botCounts[$0.id] == 1 }) {
            ($0.pinned == true, activity($0.threadId, createdAt: $0.createdAt, tasks: $0.tasks))
        }
        let rooms = ChatListOrder.stableOrder(state.rooms.filter { roomCounts[$0.id] == 1 }) {
            (false, activity($0.threadId, createdAt: $0.createdAt, tasks: $0.tasks))
        }
        let roster = bots.map { Chat(id: .bot($0.id), name: $0.name) }
            + rooms.filter { !$0.isBotToBot }.map { Chat(id: .room($0.id), name: $0.name) }
            + rooms.filter(\.isBotToBot).map { Chat(id: .room($0.id), name: $0.name) }
        guard !query.isEmpty else { return roster }

        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        var exact: [Chat] = []
        var prefix: [Chat] = []
        var substring: [Chat] = []
        for chat in roster {
            if chat.name.compare(query, options: options, locale: .current) == .orderedSame {
                exact.append(chat)
            } else if chat.name.range(of: query, options: options.union(.anchored), locale: .current) != nil {
                prefix.append(chat)
            } else if chat.name.range(of: query, options: options, locale: .current) != nil {
                substring.append(chat)
            }
        }
        return Array((exact + prefix + substring).prefix(30))
    }

    /// Keep the host's relevance order. More than one receipt for one exact
    /// thread and row cannot show a single unambiguous selection.
    public static func uniqueMessages(_ hits: [SearchHit]) -> [SearchHit] {
        let counts = Dictionary(grouping: hits, by: MessageKey.init).mapValues(\.count)
        return hits.filter { counts[MessageKey($0)] == 1 }
    }

    public static func selection<ID: Equatable>(_ selected: ID?, in rows: [ID]) -> ID? {
        guard let selected, rows.contains(selected) else { return rows.first }
        return selected
    }

    public static func move<ID: Equatable>(_ selected: ID?, in rows: [ID], toward direction: Direction) -> ID? {
        guard let selected = selection(selected, in: rows), let index = rows.firstIndex(of: selected) else { return nil }
        let offset = direction == .next ? 1 : rows.count - 1
        return rows[(index + offset) % rows.count]
    }
}
