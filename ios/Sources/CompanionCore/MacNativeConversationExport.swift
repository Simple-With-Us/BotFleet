#if os(macOS)
import Foundation

/// Every conversation on this Mac, in the harness's own file shape
/// (BF-2730).
///
/// The harness answers `GET /api/transcripts/export` with
/// `{exportedAt, botCount, channelCount, conversationCount, conversations}`,
/// and every conversation is `{owner, threadId, title, createdAt,
/// messageCount, messages}`, with `onActivePath` on every message.  The file
/// the Mac saves has to be the same one, so one reader serves both routes
/// and a conversation does not change shape when the Mac stops running the
/// harness.
///
/// The native store keeps a message's own text in a column and the rest of
/// its JSON (its parent, its card, its tool payload) beside it, so a message
/// is rebuilt from the two:  the stored JSON first, then the columns that
/// hold its id, its time, its role, its kind and its text.
public enum MacNativeConversationExport {
    /// One live bot as the native store holds it, with the exact task order
    /// the harness exports (new tasks are at the front of `tasks`).
    public struct BotRecord {
        public let id: String
        public let name: String
        public let threadId: String
        /// The bot model and each `BotTask` carry this stamp in milliseconds,
        /// as the harness does.
        public let createdAtMilliseconds: Double
        public let tasks: [BotTask]
        fileprivate let includesImplicitMain: Bool

        public init(
            id: String, name: String, threadId: String, createdAtMilliseconds: Double,
            tasks: [BotTask], includesImplicitMain: Bool = true
        ) {
            self.id = id
            self.name = name
            self.threadId = threadId
            self.createdAtMilliseconds = createdAtMilliseconds
            self.tasks = tasks
            self.includesImplicitMain = includesImplicitMain
        }
    }

    /// One conversation, ready for the file.
    public struct Conversation {
        public let threadId: String
        public let title: String
        public let createdAtMilliseconds: Double
        public let ownerKind: String
        public let ownerId: String
        public let ownerName: String
        public let messages: [Message]

        /// The conversation as the harness's file holds it.
        public var json: [String: Any] {
            [
                "owner": ["kind": ownerKind, "id": ownerId, "name": ownerName],
                "threadId": threadId,
                "title": title,
                "createdAt": createdAtMilliseconds,
                "messageCount": messages.count,
                "messages": messages.map(\.json),
            ]
        }
    }

    /// One message, ready for the file.
    public struct Message {
        public let id: String
        public let at: Double
        public let role: String
        public let kind: String
        public let text: String
        public let onActivePath: Bool
        /// The model that wrote the message, when the store recorded one.
        public let model: String?
        /// The rest of the message's own JSON:  its parent, its card, its
        /// tool payload.
        public let extra: [String: Any]

        /// The message as the harness's file holds it.
        public var json: [String: Any] {
            var object = extra
            object["id"] = id
            object["at"] = at
            object["role"] = role
            object["kind"] = kind
            object["text"] = text
            object["onActivePath"] = onActivePath
            if let model { object["model"] = model }
            return object
        }
    }

    /// Collects the full transcripts of live bots and native rooms.
    public static func conversations(database: DatabaseService) async throws -> MacFileExports.Conversations {
        let storedBots = try await database.loadBots()
        let rooms = try await database.loadNativeRooms()
            + (try await database.loadRooms()).compactMap { record -> Room? in
                guard let data = record.rawJSON.data(using: .utf8),
                      let room = try? JSONDecoder().decode(Room.self, from: data),
                      NativeDesktopFleetSource.matchesStoredRoomIdentity(room, record: record) else { return nil }
                return room
            }
        let decoder = JSONDecoder()
        var bots: [BotRecord] = []
        var messagesByThread: [Data: [MessageRecord]] = [:]
        var skippedBots: [String] = []
        for record in storedBots {
            guard let bot = try? decoder.decode(Bot.self, from: Data(record.rawJSON.utf8)),
                  bot.id == record.id else {
                skippedBots.append(record.name)
                continue
            }

            let ownedThreads = try await database.loadThreads(forBot: bot.id, limit: -1)
            let tasks = exportTasks(for: bot, ownedThreads: ownedThreads)
            // A legacy bot can declare its main conversation before any message
            // creates a thread row. Require both stored identities to agree and
            // never substitute a row that exists under a different owner.
            var includesImplicitMain = false
            if tasks.isEmpty, let storedThreadId = record.threadId,
               !bot.threadId.isEmpty, !bot.threadId.utf8.contains(0), !isRoutineThread(bot.threadId),
               storedThreadId.utf8.elementsEqual(bot.threadId.utf8) {
                includesImplicitMain = try await database.loadThread(id: bot.threadId) == nil
            }
            bots.append(BotRecord(
                id: bot.id, name: bot.name, threadId: bot.threadId,
                createdAtMilliseconds: bot.createdAt, tasks: tasks, includesImplicitMain: includesImplicitMain
            ))
            for task in tasks {
                messagesByThread[Data(task.threadId.utf8)] = try await database.loadAllMessages(forThread: task.threadId)
            }
        }

        for room in rooms {
            let threadKey = Data(room.threadId.utf8)
            if messagesByThread[threadKey] == nil {
                messagesByThread[threadKey] = try await database.loadAllMessages(forThread: room.threadId)
            }
        }

        // Existing transcripts require an owned thread row. The implicit main
        // entries carry metadata only, even if another reader found that ID.
        let file = Self.file(bots: bots, rooms: rooms, exportedAt: Date(), includeImplicitMainMessages: false) { threadId in
            messagesByThread[Data(threadId.utf8)] ?? []
        }
        guard let data = try? JSONSerialization.data(withJSONObject: file) else {
            throw MacFileExportError.unreadableAnswer
        }
        return try MacFileExports.Conversations(answer: data).withSkippedBots(skippedBots)
    }

    /// Keep the eligible saved task order and labels.  Append conversations
    /// created directly in SQLite, including a main thread with no saved task.
    private static func exportTasks(for bot: Bot, ownedThreads: [ThreadRecord]) -> [BotTask] {
        let conversations = ownedThreads.filter { !isRoutineThread($0.id) }
        // Match the SQLite primary keys by bytes, which also keeps a
        // differently normalized Unicode name from claiming another row.
        var unlisted = Set(conversations.map { Data($0.id.utf8) })
        var tasks = (bot.tasks ?? []).filter { unlisted.remove(Data($0.threadId.utf8)) != nil }
        if unlisted.remove(Data(bot.threadId.utf8)) != nil {
            tasks.append(BotTask(threadId: bot.threadId, title: bot.name, createdAt: bot.createdAt))
        }
        tasks += conversations.compactMap { thread in
            unlisted.contains(Data(thread.id.utf8)) ? NativeDesktopFleetSource.task(from: thread) : nil
        }
        return tasks
    }

    /// The file the harness would answer with, built from the native store.
    ///
    /// The harness creates new bots at the front of its roster, then walks
    /// each bot's task array in its own order (newest first).  The native
    /// record carries task order;  bot timestamps stand in for roster order,
    /// newest first, because the native table has no position column.  Loose
    /// SQLite rows without a live owner are excluded by the collector.
    /// Room conversations follow bot conversations in roster order.
    public static func file(
        bots: [BotRecord],
        rooms: [Room] = [],
        messagesByThread: [String: [MessageRecord]],
        exportedAt: Date = Date()
    ) -> [String: Any] {
        file(bots: bots, rooms: rooms, exportedAt: exportedAt) { messagesByThread[$0] ?? [] }
    }

    private static func file(
        bots: [BotRecord],
        rooms: [Room],
        exportedAt: Date,
        includeImplicitMainMessages: Bool = true,
        messagesForThread: (String) -> [MessageRecord]
    ) -> [String: Any] {
        var files: [Conversation] = []
        // The room's persisted thread assignment takes precedence over a
        // stale task reference in a bot's JSON.
        var seen = Set(rooms.map { Data($0.threadId.utf8) })
        // New harness bots are inserted at the front of the roster.  The
        // native table has no explicit position, so creation time is the
        // stable proxy;  bots made in the same millisecond keep the store's
        // order, as the roster keeps theirs.
        let orderedBots = bots.enumerated().sorted { lhs, rhs in
            lhs.element.createdAtMilliseconds == rhs.element.createdAtMilliseconds
                ? lhs.offset < rhs.offset
                : lhs.element.createdAtMilliseconds > rhs.element.createdAtMilliseconds
        }.map(\.element)
        for bot in orderedBots {
            if bot.tasks.isEmpty {
                // The harness's own rule for a bot with no tasks: its main
                // conversation, under its name.
                guard bot.includesImplicitMain, !isRoutineThread(bot.threadId),
                      seen.insert(Data(bot.threadId.utf8)).inserted else { continue }
                files.append(Conversation(
                    threadId: bot.threadId,
                    title: bot.name,
                    createdAtMilliseconds: bot.createdAtMilliseconds,
                    ownerKind: "bot",
                    ownerId: bot.id,
                    ownerName: bot.name,
                    messages: includeImplicitMainMessages ? messages(messagesForThread(bot.threadId)) : []
                ))
                continue
            }
            for task in bot.tasks where !isRoutineThread(task.threadId) {
                guard seen.insert(Data(task.threadId.utf8)).inserted else { continue }
                files.append(Conversation(
                    threadId: task.threadId,
                    title: task.title,
                    createdAtMilliseconds: task.createdAt,
                    ownerKind: "bot",
                    ownerId: bot.id,
                    ownerName: bot.name,
                    messages: messages(messagesForThread(task.threadId))
                ))
            }
        }
        for room in rooms {
            files.append(Conversation(
                threadId: room.threadId,
                title: room.name,
                createdAtMilliseconds: room.createdAt,
                ownerKind: "channel",
                ownerId: room.id,
                ownerName: room.name,
                messages: messages(messagesForThread(room.threadId), isRoom: true)
            ))
        }
        return [
            "exportedAt": iso8601(exportedAt),
            "botCount": bots.count,
            "channelCount": rooms.count,
            "conversationCount": files.count,
            "conversations": files.map(\.json),
        ]
    }

    /// A routine's or a webhook's thread is the scheduler's, not a
    /// conversation anyone reads, and the harness does not list them either.
    public static func isRoutineThread(_ threadId: String) -> Bool {
        threadId.hasPrefix("routine:") || threadId.hasPrefix("webhook:")
    }

    /// The messages of one conversation, in the harness's shape.
    ///
    /// A message's own JSON comes first and the columns that hold its id,
    /// time, role, kind and text are written over it, so the file carries
    /// the store's own values and the rest of the message is not lost.  The
    /// active path is the branch the conversation ended on:  the message the
    /// store marked as the leaf, and its parents, or the newest message when
    /// the store marks none.  A native room is a linear transcript, so
    /// every room message is on its active path.
    public static func messages(_ records: [MessageRecord], isRoom: Bool = false) -> [Message] {
        // A stable sort on the timestamp alone:  the records arrive in the
        // store's row order (loadAllMessages pages by rowid), and messages
        // written in the same millisecond keep that order, so the message
        // the conversation appended last stays last.
        let ordered = records.sorted { $0.createdAt < $1.createdAt }
        let active = isRoom ? [] : activePath(ordered)
        return ordered.map { record in
            let payload = StoredTranscriptMessage(record)
            return Message(
                id: record.id,
                at: record.createdAt * 1000,
                role: isRoom && record.role == "assistant" ? "bot" : record.role,
                kind: record.kind,
                text: payload.text ?? "",
                onActivePath: isRoom || active.contains(record.id),
                model: record.model,
                extra: payload.metadata
            )
        }
    }

    /// The ids on the conversation's active branch.
    static func activePath(_ records: [MessageRecord]) -> Set<String> {
        guard !records.isEmpty else { return [] }
        let byId = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let leaf = records.last(where: { $0.activeLeafId != nil }) ?? records.last!
        var path: Set<String> = [leaf.id]
        var current = leaf
        // The parent is in the message's own JSON;  a message without one is
        // the root of its branch.
        while let parent = parentId(of: current), path.insert(parent).inserted, let next = byId[parent] {
            current = next
        }
        return path
    }

    /// The parent of a message, from the part of its JSON the store keeps.
    static func parentId(of record: MessageRecord) -> String? {
        guard let parent = StoredTranscriptMessage(record).metadata["parentId"] as? String, !parent.isEmpty else { return nil }
        return parent
    }

    /// The stamp the harness writes, to the millisecond.
    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
#endif
