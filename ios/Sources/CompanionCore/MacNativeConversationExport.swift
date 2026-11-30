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

        public init(id: String, name: String, threadId: String, createdAtMilliseconds: Double, tasks: [BotTask]) {
            self.id = id
            self.name = name
            self.threadId = threadId
            self.createdAtMilliseconds = createdAtMilliseconds
            self.tasks = tasks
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

    /// The file the harness would answer with, built from the native store.
    ///
    /// The harness creates new bots at the front of its roster, then walks
    /// each bot's task array in its own order (newest first).  The native
    /// record carries task order;  bot timestamps stand in for roster order,
    /// newest first, because the native table has no position column.  Loose
    /// SQLite thread rows not in a live bot's task list are not conversations
    /// the harness exports.
    /// The rooms are not here yet:  the native engine makes no room (BF-2732),
    /// so the count is zero rather than a guess.
    public static func file(
        bots: [(id: String, name: String, threadId: String?, createdAt: Double)],
        conversations: [(threadId: String, title: String, createdAt: Double, botId: String?)],
        messagesByThread: [String: [MessageRecord]],
        exportedAt: Date = Date()
    ) -> [String: Any] {
        var files: [Conversation] = []
        var seen = Set<String>()
        for bot in bots {
            let owned = conversations
                .filter { $0.botId == bot.id && !isRoutineThread($0.threadId) }
                .sorted { $0.createdAt == $1.createdAt ? $0.threadId < $1.threadId : $0.createdAt < $1.createdAt }
            if owned.isEmpty {
                // The harness's own rule for a bot with no other conversation:
                // its main one, under its name.  A bot whose main
                // conversation the store cannot name has none to export.
                guard let mainThread = bot.threadId else { continue }
                files.append(Conversation(
                    threadId: mainThread,
                    title: bot.name,
                    createdAt: bot.createdAt,
                    ownerKind: "bot",
                    ownerId: bot.id,
                    ownerName: bot.name,
                    messages: messages(messagesByThread[mainThread] ?? [])
                ))
                seen.insert(mainThread)
                continue
            }
            for conversation in owned {
                guard seen.insert(conversation.threadId).inserted else { continue }
                files.append(Conversation(
                    threadId: conversation.threadId,
                    title: conversation.title,
                    createdAt: conversation.createdAt,
                    ownerKind: "bot",
                    ownerId: bot.id,
                    ownerName: bot.name,
                    messages: messages(messagesByThread[conversation.threadId] ?? [])
                ))
            }
        }
        return [
            "exportedAt": iso8601(exportedAt),
            "botCount": bots.count,
            "channelCount": 0,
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
    /// the store marks none, which is the harness's own rule for a thread
    /// with no branches.
    public static func messages(_ records: [MessageRecord]) -> [Message] {
        // A stable sort on the timestamp alone:  the records arrive in the
        // store's row order (loadAllMessages pages by rowid), and messages
        // written in the same millisecond keep that order, so the message
        // the conversation appended last stays last.
        let ordered = records.sorted { $0.createdAt < $1.createdAt }
        let active = activePath(ordered)
        return ordered.map { record in
            Message(
                id: record.id,
                at: record.createdAt * 1000,
                role: record.role,
                kind: record.kind,
                text: record.content,
                onActivePath: active.contains(record.id),
                model: record.model,
                extra: extraJSON(record)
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
        guard let metadata = record.metadataJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any],
              let parent = object["parentId"] as? String, !parent.isEmpty else { return nil }
        return parent
    }

    /// The part of a message's JSON that the store keeps beside its columns.
    static func extraJSON(_ record: MessageRecord) -> [String: Any] {
        guard let metadata = record.metadataJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any] else { return [:] }
        var extra = object
        // The columns own these, and the file takes them from the columns.
        for key in ["id", "at", "role", "kind", "text", "model"] {
            extra.removeValue(forKey: key)
        }
        return extra
    }

    /// The stamp the harness writes, to the millisecond.
    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
#endif
