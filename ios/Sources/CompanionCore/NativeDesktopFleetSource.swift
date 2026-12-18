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
    private let includeMainTask: Bool

    public init(database: DatabaseService, includeMainTask: Bool = false) {
        self.database = database
        self.includeMainTask = includeMainTask
    }

    /// Every stored bot whose record decodes as a `Bot`, each with its main
    /// thread's newest stored messages and its owned conversation summaries.
    /// Invalid records and records whose conversations cannot be read are
    /// named in `skipped`.
    public func snapshot(messageLimit: Int = Self.pageSize) async throws -> NativeDesktopFleetSnapshot {
        let records = try await database.loadBots()
        let roomRecords = try await database.loadRooms()
        var nativeRooms = try await database.loadNativeRooms()
        // One batched query reads every transcript page this snapshot
        // embeds, instead of one page query per bot and room.
        let transcriptPages = (try? await database.loadRecentMessages(
            forThreads: records.compactMap(\.threadId) + roomRecords.map(\.threadId) + nativeRooms.map(\.threadId),
            limit: messageLimit
        )) ?? [:]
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
            guard bot.id.utf8.elementsEqual(record.id.utf8) else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, reason: "the stored record names another bot id"
                ))
                continue
            }
            do {
                let main = try await database.loadThread(id: bot.threadId)
                if let main, main.botId?.utf8.elementsEqual(bot.id.utf8) != true {
                    skipped.append(NativeDesktopFleetSkip(
                        botId: record.id, reason: "the stored main conversation does not belong to this bot"
                    ))
                    continue
                }
                bot.supportsScopedMessagePins = Self.ownsBotMessagePinScope(bot, record: record, thread: main) ? true : nil
                let page = try await transcriptPage(threadId: bot.threadId, limit: messageLimit, prefetched: transcriptPages)
                bot.messages = page.messages
                bot.hasMore = page.hasMore

                bot = try await withOwnedTasks(bot)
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
        let nativeRoomIDs = Set(nativeRooms.map { Data($0.id.utf8) })
        let nativeThreadIDs = Set(nativeRooms.map { Data($0.threadId.utf8) })
        for record in roomRecords {
            guard !nativeRoomIDs.contains(Data(record.id.utf8)), !nativeThreadIDs.contains(Data(record.threadId.utf8))
            else { continue }
            guard let data = record.rawJSON.data(using: .utf8),
                  var room = try? decoder.decode(Room.self, from: data) else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, subject: .room, reason: "the stored record does not decode as a room"
                ))
                continue
            }
            guard Self.matchesStoredRoomIdentity(room, record: record) else {
                skipped.append(NativeDesktopFleetSkip(
                    botId: record.id, subject: .room, reason: "the stored room and conversation identifiers do not match"
                ))
                continue
            }
            room.supportsScopedMessagePins = nil
            do {
                let page = try await transcriptPage(threadId: room.threadId, limit: messageLimit, prefetched: transcriptPages)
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
        for index in nativeRooms.indices {
            let page = try await transcriptPage(threadId: nativeRooms[index].threadId, limit: messageLimit, prefetched: transcriptPages)
            nativeRooms[index].messages = page.messages
            nativeRooms[index].hasMore = page.hasMore
        }
        return NativeDesktopFleetSnapshot(
            fleet: Fleet(bots: bots, groups: rooms + nativeRooms, usesChronologicalTranscript: true), skipped: skipped
        )
    }

    static func matchesStoredRoomIdentity(_ room: Room, record: StoredRoomRecord) -> Bool {
        room.id.utf8.elementsEqual(record.id.utf8) && room.threadId.utf8.elementsEqual(record.threadId.utf8)
    }

    static func supportsBotMessagePins(_ bot: Bot) -> Bool {
        guard DatabaseService.isNativeBotMessagePinID(bot.id), DatabaseService.isNativeBotMessagePinID(bot.threadId),
              bot.hidden != true else { return false }
        let mainTasks = (bot.tasks ?? []).filter { $0.threadId == bot.threadId }
        return mainTasks.count <= 1 && mainTasks.allSatisfy {
            $0.threadId.utf8.elementsEqual(bot.threadId.utf8) && $0.archivedAt == nil
        }
    }

    static func ownsBotMessagePinScope(_ bot: Bot, record: StoredBotRecord, thread: ThreadRecord?) -> Bool {
        supportsBotMessagePins(bot) && bot.id.utf8.elementsEqual(record.id.utf8)
            && record.threadId?.utf8.elementsEqual(bot.threadId.utf8) != false
            && thread?.id.utf8.elementsEqual(bot.threadId.utf8) == true
            && thread?.botId?.utf8.elementsEqual(bot.id.utf8) == true
    }

    /// One roster row for an event update, without querying any transcript.
    func botSummary(id: String) async throws -> Bot? {
        guard let record = try await database.loadBot(id: id),
              var bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              bot.id.utf8.elementsEqual(record.id.utf8) else { return nil }
        let main = try await database.loadThread(id: bot.threadId)
        if let main, main.botId?.utf8.elementsEqual(bot.id.utf8) != true { return nil }
        bot.supportsScopedMessagePins = Self.ownsBotMessagePinScope(bot, record: record, thread: main) ? true : nil
        bot.messages = nil
        bot.hasMore = nil
        return try await withOwnedTasks(bot)
    }

    private func withOwnedTasks(_ stored: Bot) async throws -> Bot {
        var bot = stored
        // SQLite's unlimited window keeps a bot's older conversations visible.
        let ownedThreads = try await database.loadThreads(forBot: bot.id, limit: -1)
        let persistedTasks = Dictionary(
            (bot.tasks ?? []).map { (Data($0.threadId.utf8), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let tasks = ownedThreads.compactMap { thread -> BotTask? in
            let existing = persistedTasks[Data(thread.id.utf8)]
            guard includeMainTask || !thread.id.utf8.elementsEqual(bot.threadId.utf8) || existing != nil else { return nil }
            return Self.task(from: thread, metadata: existing)
        }
        if bot.tasks != nil || !tasks.isEmpty {
            bot.tasks = tasks
        }
        return bot
    }

    static func task(from thread: ThreadRecord, metadata: BotTask? = nil) -> BotTask {
        var task = metadata ?? BotTask(
            threadId: thread.id, title: thread.title, createdAt: thread.createdAt * 1000
        )
        // The native window has its own local operation.  Never advertise a
        // Node PATCH capability through an imported record or paired roster.
        task.supportsThreadArchive = nil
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

    /// A snapshot transcript page: the batched page when the snapshot
    /// prefetched one for this thread, otherwise a direct page read.
    private func transcriptPage(
        threadId: String, limit: Int,
        prefetched: [String: (messages: [MessageRecord], hasMore: Bool)]
    ) async throws -> (messages: [Message], hasMore: Bool) {
        if let page = prefetched[threadId] {
            return (page.messages.compactMap(Self.message(from:)), page.hasMore)
        }
        return try await recentTranscript(threadId: threadId, limit: limit)
    }

    func recentTranscript(threadId: String, limit: Int = Self.pageSize) async throws -> (messages: [Message], hasMore: Bool) {
        let page = try await database.loadRecentMessages(forThread: threadId, limit: limit)
        return (page.messages.compactMap(Self.message(from:)), page.hasMore)
    }

    func olderTranscript(threadId: String, before messageId: String) async throws -> ThreadPage {
        let page = try await database.loadOlderMessages(forThread: threadId, before: messageId, limit: Self.pageSize)
        return ThreadPage(messages: page.messages.compactMap(Self.message(from:)), hasMore: page.hasMore)
    }

    func transcript(threadId: String, around messageId: String, limit: Int) async throws -> ThreadPage {
        let page = try await database.loadMessages(forThread: threadId, around: messageId, limit: limit)
        return ThreadPage(messages: page.messages.compactMap(Self.message(from:)), hasMore: page.hasMore)
    }

    public func searchFleet(_ query: String, limit: Int = 40) async throws -> [SearchHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= CompanionFieldLimits.searchQuery else { return [] }
        return try await fleetSearchPage(query, threadId: nil, limit: min(max(limit, 1), 100)).hits
    }

    func fleetSearchPage(
        _ query: String, threadId: String?, limit: Int
    ) async throws -> (results: [DatabaseSearchResult], hits: [SearchHit]) {
        let marker = UUID().uuidString
        let startMarker = "\u{E000}\(marker)"
        let endMarker = "\u{E001}\(marker)"
        let page = try await database.companionSearch(
            query: query, inThread: threadId, limit: limit, snippetStart: startMarker, snippetEnd: endMarker
        )
        try Task.checkCancellation()
        let hits = page.hits.map { message, threadID, highlighted, owner in
            let snippet = Self.searchSnippet(highlighted, startMarker: startMarker, endMarker: endMarker)
            return SearchHit(
                threadId: threadID, messageId: message.id, at: message.at, role: message.role, kind: message.kind,
                snippet: snippet.text, matchStart: snippet.match.location, matchLength: snippet.match.length,
                botId: owner.botId, groupId: owner.groupId, name: owner.name,
                from: message.from?.name ?? (message.role == .system ? "Scheduled Run" : nil),
                task: owner.taskTitle, onActivePath: true
            )
        }
        return (page.results, hits)
    }

    private static func searchSnippet(
        _ highlighted: String, startMarker: String, endMarker: String
    ) -> (text: String, match: NSRange) {
        var match = NSRange(location: 0, length: 0)
        if let start = highlighted.range(of: startMarker),
           let end = highlighted.range(of: endMarker, range: start.upperBound..<highlighted.endIndex) {
            match = NSRange(
                location: highlighted[..<start.lowerBound].utf16.count,
                length: highlighted[start.upperBound..<end.lowerBound].utf16.count
            )
        }
        let text = highlighted.replacingOccurrences(of: startMarker, with: "")
            .replacingOccurrences(of: endMarker, with: "")
        return (text, match)
    }

    func search(_ query: String, inThread threadId: String, limit: Int) async throws -> [SearchHit] {
        let resultLimit = min(limit, 100)
        guard resultLimit > 0 else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = UUID().uuidString
        let startMarker = "\u{E000}\(marker)"
        let endMarker = "\u{E001}\(marker)"
        var cursor: DatabaseService.TranscriptSearchCursor?
        var matches: [(message: Message, highlighted: String)] = []
        var seen: Set<String> = []
        repeat {
            try Task.checkCancellation()
            let page = try await database.searchTranscript(
                query: needle, inThread: threadId, limit: max(32, resultLimit), after: cursor,
                snippetStart: startMarker, snippetEnd: endMarker
            )
            try Task.checkCancellation()
            let candidates = page.matches.compactMap { record, highlighted -> (message: Message, indexedSnippet: String?)? in
                guard let message = Self.message(from: record) else { return nil }
                return (message, message.text == record.content ? highlighted : nil)
            }
            let legacyText = candidates.enumerated().compactMap { index, candidate -> (index: Int, text: String)? in
                guard candidate.indexedSnippet == nil, let text = candidate.message.text else { return nil }
                return (index, text)
            }
            let visibleSnippets = legacyText.isEmpty ? [:] : try await database.visibleTranscriptSnippets(
                query: needle, candidates: legacyText, snippetStart: startMarker, snippetEnd: endMarker
            )
            try Task.checkCancellation()
            for (index, candidate) in candidates.enumerated() {
                if let highlighted = candidate.indexedSnippet ?? visibleSnippets[index],
                   seen.insert(candidate.message.id).inserted {
                    matches.append((candidate.message, highlighted))
                    if matches.count == resultLimit { break }
                }
            }
            cursor = page.next
            if cursor != nil && matches.count < resultLimit { await Task.yield() }
        } while cursor != nil && matches.count < resultLimit

        guard !matches.isEmpty else { return [] }
        let thread = try await database.loadThread(id: threadId)
        try Task.checkCancellation()
        return matches.map { message, highlighted in
            let snippet = Self.searchSnippet(highlighted, startMarker: startMarker, endMarker: endMarker)
            return SearchHit(
                threadId: threadId, messageId: message.id, at: message.at, role: message.role, kind: message.kind,
                snippet: snippet.text, matchStart: snippet.match.location, matchLength: snippet.match.length,
                botId: thread?.botId, name: thread?.title ?? "", from: message.from?.name, onActivePath: true
            )
        }
    }

    /// One stored message in the window's shape, or nil when it cannot be
    /// read as one.  A stored kind left empty reads as text, the kind every
    /// dispatcher-written message has.
    static func message(from record: MessageRecord) -> Message? {
        let payload = StoredTranscriptMessage(record)
        let kind = record.kind.trimmingCharacters(in: .whitespacesAndNewlines)
        var columns: [String: Any] = [
            "id": record.id,
            "at": record.createdAt * 1000,
            "role": role(fromStored: record.role),
            "kind": kind.isEmpty ? "text" : kind,
        ]
        columns["text"] = payload.text
        let decoder = JSONDecoder()
        func decode(_ fields: [String: Any]) -> Message? {
            let json = columns.merging(fields) { column, _ in column }
            guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
            guard var message = try? decoder.decode(Message.self, from: data) else { return nil }
            if payload.isLegacyEnvelope, message.kind == .activity,
               message.text?.isEmpty != false, let tool = message.tool {
                message.text = tool.detail ?? tool.spoken ?? tool.name
            }
            return message
        }
        if let message = decode(payload.metadata) { return message }

        // A legacy field may have a shape this window does not accept.
        // Keep the row and any other fields that still decode.
        let readable = payload.metadata.filter { key, value in decode([key: value]) != nil }
        return decode(readable)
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
