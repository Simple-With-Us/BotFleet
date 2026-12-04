import Foundation

/// A stored record the window could not show, and why.  The subject says
/// whether the record is a bot or a room, so a room's id is never reported
/// as a missing bot.
public struct NativeDesktopFleetSkip: Equatable, Sendable {
    public enum Subject: Equatable, Sendable {
        case bot
        case room
    }

    public let botId: String
    public let subject: Subject
    public let reason: String

    public init(botId: String, subject: Subject = .bot, reason: String) {
        self.botId = botId
        self.subject = subject
        self.reason = reason
    }
}

/// What the native store gives the window: the fleet `CompanionState.hydrate`
/// takes, and the stored bots left out of it.
public struct NativeDesktopFleetSnapshot: Sendable {
    public let fleet: Fleet
    public let skipped: [NativeDesktopFleetSkip]
}

/// The Mac app's window contents when This Mac runs on the native engine
/// (`BF-2705`, slice 2b), read from the native store instead of the Node
/// harness's `GET /api/fleet` and event stream.
///
/// A stored bot's record is the harness's own bot JSON, so it decodes as the
/// same `Bot` the harness sends.  The snapshot attaches persisted conversation
/// summaries and the main thread's newest page of messages, with `hasMore`
/// saying whether older messages exist.  Messages are the
/// dispatcher's `MessageRecord`s in the shape the window folds: `assistant`
/// reads as the bot, times become milliseconds.
/// `settledFrames(threadId:)` is the `settled` hook
/// `NativeDesktopChatFrames.frames(from:threadId:settled:)` takes, so a
/// finished turn's stored reply lands before the live bubble clears.
///
/// Reads go one after another: `DatabaseService` is an actor over one
/// SQLite connection, so concurrent reads would queue on it anyway.
public struct NativeDesktopFleetSource: Sendable {
    /// How many of a thread's newest messages one read returns.
    public static let pageSize = 100

    private let database: DatabaseService

    public init(database: DatabaseService) {
        self.database = database
    }

    /// Every stored bot whose record decodes as a `Bot`, each with its main
    /// thread's newest stored messages and its owned conversation summaries.
    /// Invalid records and records whose conversations cannot be read are
    /// named in `skipped`.
    public func snapshot() async throws -> NativeDesktopFleetSnapshot {
        let records = try await database.loadBots()
        let decoder = JSONDecoder()
        var bots: [Bot] = []
        var skipped: [NativeDesktopFleetSkip] = []
        for record in records {
            guard let data = record.rawJSON.data(using: .utf8),
                  var bot = try? decoder.decode(Bot.self, from: data) else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, reason: "the stored record does not decode as a bot"
                ))
                continue
            }
            guard bot.id == record.id else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, reason: "the stored record names another bot id"
                ))
                continue
            }
            do {
                if let main = try await database.loadThread(id: bot.threadId), main.botId != bot.id {
                    skipped.append(NativeDesktopFleetSkip(
                        botId: record.id, reason: "the stored main conversation does not belong to this bot"
                    ))
                    continue
                }
                let page = try await recentTranscript(threadId: bot.threadId)
                bot.messages = page.messages
                bot.hasMore = page.hasMore

                // SQLite's unlimited window keeps a bot's older conversations visible.
                let ownedThreads = try await database.loadThreads(forBot: bot.id, limit: -1)
                let persistedTasks = Dictionary(
                    (bot.tasks ?? []).map { ($0.threadId, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let tasks = ownedThreads.compactMap { thread -> BotTask? in
                    let existing = persistedTasks[thread.id]
                    guard thread.id != bot.threadId || existing != nil else { return nil }
                    return Self.task(from: thread, metadata: existing)
                }
                if bot.tasks != nil || !tasks.isEmpty {
                    bot.tasks = tasks
                }
            } catch {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, reason: "the stored transcript cannot be read"
                ))
                continue
            }
            bots.append(bot)
        }
        // A room is several bots sharing one conversation, so its
        // transcript is the room thread's, read the same way a bot's is.
        var rooms: [Room] = []
        for record in try await database.loadRooms() {
            guard let data = record.rawJSON.data(using: .utf8),
                  var room = try? decoder.decode(Room.self, from: data) else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, subject: .room, reason: "the stored record does not decode as a room"
                ))
                continue
            }
            guard room.id == record.id else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, subject: .room, reason: "the stored record names another room id"
                ))
                continue
            }
            do {
                let page = try await recentTranscript(threadId: record.threadId)
                room.messages = page.messages
                room.hasMore = page.hasMore
            } catch {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, subject: .room, reason: "the stored transcript cannot be read"
                ))
                continue
            }
            rooms.append(room)
        }
        var nativeRooms = try await database.loadNativeRooms()
        for index in nativeRooms.indices {
            let page = try await recentTranscript(threadId: nativeRooms[index].threadId)
            nativeRooms[index].messages = page.messages
            nativeRooms[index].hasMore = page.hasMore
        }
        return NativeDesktopFleetSnapshot(fleet: Fleet(bots: bots, groups: rooms + nativeRooms), skipped: skipped)
    }

    static func task(from thread: ThreadRecord, metadata: BotTask? = nil) -> BotTask {
        var task = metadata ?? BotTask(
            threadId: thread.id, title: thread.title, createdAt: thread.createdAt * 1000
        )
        let storedActivity = thread.updatedAt * 1000
        if thread.updatedAt > thread.createdAt, storedActivity > (task.lastActivity ?? task.createdAt) {
            task.lastActivity = storedActivity
        }
        return task
    }

    /// The thread's newest stored messages as `.message` frames, oldest
    /// first, so the reply a turn just stored is always among them.  A store
    /// that cannot be read gives no frames: the turn still ends, and the
    /// next snapshot reconciles the transcript.
    public func settledFrames(threadId: String) async -> [Frame] {
        guard let page = try? await recentTranscript(threadId: threadId) else { return [] }
        return page.messages.map { Frame.message(threadId: threadId, message: $0) }
    }

    func recentTranscript(threadId: String) async throws -> (messages: [Message], hasMore: Bool) {
        let page = try await database.loadRecentMessages(forThread: threadId, limit: Self.pageSize)
        let messages = page.messages
            .compactMap(Self.message(from:))
            .sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
        return (messages, page.hasMore)
    }

    /// One stored message in the window's shape, or nil when it cannot be
    /// read as one.  A stored kind left empty reads as text, the kind every
    /// dispatcher-written message has.
    static func message(from record: MessageRecord) -> Message? {
        // A message the legacy store kept as one JSON object carries the
        // harness's own message shape, so it is read as that: the window
        // then shows the text and the tool the row holds instead of the JSON
        // itself.  The id has to be the row's own, or the content is only
        // text that happens to parse.
        if let frame = try? JSONDecoder().decode(Message.self, from: Data(record.content.utf8)),
           frame.id == record.id {
            var shown = frame
            // A tool row carries no text of its own, so the window shows the
            // line the tool reported instead of an empty bubble.
            if (shown.text ?? "").isEmpty, let tool = frame.tool {
                shown.text = tool.detail ?? tool.spoken ?? tool.name
            }
            return shown
        }
        let kind = record.kind.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: [String: Any] = [
            "id": record.id,
            "at": record.createdAt * 1000,
            "role": role(fromStored: record.role),
            "kind": kind.isEmpty ? "text" : kind,
            "text": record.content
        ]
        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        let decoder = JSONDecoder()
        guard var message = try? decoder.decode(Message.self, from: data) else { return nil }
        if let metadata = record.metadataJSON {
            message.from = (try? decoder.decode(SenderMetadata.self, from: Data(metadata.utf8)))?.from
        }
        return message
    }

    /// The dispatcher stores `user` and `assistant`; the window says `user`
    /// and `bot`.  Anything else that is not `system` reads as the bot,
    /// never as the person, for the reason `Message.Role` gives.
    private static func role(fromStored stored: String) -> String {
        switch stored {
        case "user": return "user"
        case "system": return "system"
        default: return "bot"
        }
    }
}

private struct SenderMetadata: Decodable {
    var from: Sender?
}
