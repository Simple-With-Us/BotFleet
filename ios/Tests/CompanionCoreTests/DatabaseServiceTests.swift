import Foundation
import Testing
@testable import CompanionCore

@Suite("SQLite3 WAL and FTS5 persistence engine")
struct DatabaseServiceTests {

    @Test("threads can be upserted and retrieved in recency order")
    func threadUpsertAndRetrieval() async throws {
        let db = try DatabaseService(path: ":memory:")
        let thread = ThreadRecord(id: "thread-1", title: "General Engineering", botId: "bot-claude")
        try await db.upsertThread(thread)

        let threads = try await db.loadThreads()
        #expect(threads.count == 1)
        #expect(threads.first?.id == "thread-1")
        #expect(threads.first?.title == "General Engineering")
        #expect(threads.first?.botId == "bot-claude")

        // Update title
        let updated = ThreadRecord(id: "thread-1", title: "Core Architecture", botId: "bot-claude")
        try await db.upsertThread(updated)

        let reloaded = try await db.loadThreads()
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.title == "Core Architecture")
    }

    @Test("messages preserve insertion order and timestamps")
    func messageInsertionAndOrdering() async throws {
        let db = try DatabaseService(path: ":memory:")
        let thread = ThreadRecord(id: "t1", title: "Thread One")
        try await db.upsertThread(thread)

        let msg1 = MessageRecord(id: "m1", threadId: "t1", role: "user", content: "First message", createdAt: 100.0)
        let msg2 = MessageRecord(id: "m2", threadId: "t1", role: "assistant", content: "Second message", createdAt: 105.0)

        try await db.insertMessage(msg1)
        try await db.insertMessage(msg2)

        let messages = try await db.loadMessages(forThread: "t1")
        #expect(messages.count == 2)
        #expect(messages[0].id == "m1")
        #expect(messages[0].content == "First message")
        #expect(messages[1].id == "m2")
        #expect(messages[1].content == "Second message")
    }

    @Test("FTS5 full-text indexing finds exact keywords and prefix matches with snippet highlights")
    func fts5FullTextSearch() async throws {
        let db = try DatabaseService(path: ":memory:")
        let thread = ThreadRecord(id: "search-thread", title: "Searchable Thread")
        try await db.upsertThread(thread)

        let msg1 = MessageRecord(
            id: "msg-swift",
            threadId: "search-thread",
            role: "assistant",
            content: "We are migrating to a 100% native macOS application written in Swift and Metal."
        )
        let msg2 = MessageRecord(
            id: "msg-electron",
            threadId: "search-thread",
            role: "user",
            content: "Electron consumed too much RAM and idle CPU in the previous build."
        )

        try await db.insertMessage(msg1)
        try await db.insertMessage(msg2)

        // Query for "Swift"
        let swiftResults = try await db.search(query: "Swift")
        #expect(swiftResults.count == 1)
        #expect(swiftResults.first?.id == "msg-swift")
        #expect(swiftResults.first?.snippet.contains("<b>Swift</b>") == true)

        // Query for "RAM"
        let ramResults = try await db.search(query: "RAM")
        #expect(ramResults.count == 1)
        #expect(ramResults.first?.id == "msg-electron")
        #expect(ramResults.first?.snippet.contains("<b>RAM</b>") == true)

        // Prefix matching for "migrat*"
        let prefixResults = try await db.search(query: "migrat")
        #expect(prefixResults.count == 1)
        #expect(prefixResults.first?.id == "msg-swift")
    }

    @Test("cascading delete removes child messages and automatically cleans FTS index")
    func cascadeDeleteRemovesMessagesAndFTS() async throws {
        let db = try DatabaseService(path: ":memory:")
        let thread = ThreadRecord(id: "del-thread", title: "Delete Me")
        try await db.upsertThread(thread)

        let msg = MessageRecord(id: "del-msg", threadId: "del-thread", role: "user", content: "Ephemeral secret data")
        try await db.insertMessage(msg)

        let beforeSearch = try await db.search(query: "Ephemeral")
        #expect(beforeSearch.count == 1)

        // Delete thread
        try await db.deleteThread(id: "del-thread")

        let afterMessages = try await db.loadMessages(forThread: "del-thread")
        #expect(afterMessages.isEmpty)

        let afterSearch = try await db.search(query: "Ephemeral")
        #expect(afterSearch.isEmpty)
    }

    @Test("Companion search returns safe owner fields and only readable transcript matches")
    func companionSearchProjectsOwnedVisibleMessages() async throws {
        let db = try DatabaseService(path: ":memory:")
        for (botID, threadID) in [
            ("bot-main", "thread-main"), ("bot-ambiguous", "thread-ambiguous"),
            ("bot-duplicate", "thread-ambiguous"), ("bot-wrong", "thread-mismatched")
        ] {
            let json = """
            {"id":"\(botID)","threadId":"\(threadID)","name":"Ava","title":"Assistant","description":"",
             "notifications":false,"color":"#3366ff","unread":false,
             "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
            """
            try await db.upsertBot(.init(id: botID, name: "Ava", threadId: threadID, createdAt: 1, rawJSON: json))
        }
        let room = Room(
            id: "room-typed", threadId: "thread-room", name: "Engineering",
            memberIds: ["bot-main"], defaultResponder: .init(kind: "mentions"),
            bulletin: "", unread: false, createdAt: 1
        )
        try await db.insertNativeRoom(room)
        var legacy = room
        legacy.id = "room-legacy"
        legacy.threadId = "thread-legacy"
        legacy.name = "Archive"
        try await db.upsertRoom(.init(
            id: legacy.id, name: legacy.name, threadId: legacy.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        ))
        for (threadID, botID) in [
            ("thread-main", "bot-main"), ("thread-detached", "bot-main"),
            ("thread-ambiguous", "bot-ambiguous"), ("thread-mismatched", "bot-main"),
            ("thread-orphan", nil), (legacy.threadId, nil)
        ] {
            try await db.upsertThread(.init(id: threadID, title: threadID, botId: botID))
        }
        for (id, threadID) in [
            ("main", "thread-main"), ("typed", room.threadId), ("legacy", legacy.threadId),
            ("detached", "thread-detached"), ("ambiguous", "thread-ambiguous"),
            ("different-owner", "thread-mismatched"), ("orphan", "thread-orphan")
        ] {
            try await db.insertMessage(.init(
                id: id, threadId: threadID, role: "assistant", content: "📌 zirconium", createdAt: 12,
                metadataJSON: ##"{"from":{"botId":"bot-main","name":"Ava","color":"#3366ff"}}"##
            ))
        }
        try await db.insertMessage(.init(
            id: "visible-envelope", threadId: "thread-main", role: "assistant",
            content: #"{"id":"visible-envelope","at":12,"role":"bot","kind":"text","text":"Visible zirconium","debug":"zirconium concealed"}"#,
            createdAt: 12
        ))
        try await db.insertMessage(.init(
            id: "hidden-envelope", threadId: "thread-main", role: "assistant",
            content: #"{"id":"hidden-envelope","at":12,"role":"bot","kind":"text","text":"Visible only","debug":"zirconium"}"#,
            createdAt: 12
        ))

        let start = "\u{E000}"
        let end = "\u{E001}"
        let search = try await db.companionSearch(
            query: "zirconium", inThread: nil, limit: 50, snippetStart: start, snippetEnd: end
        )
        let ranked = try await db.search(query: "zirconium")
        #expect(search.results.map(\.id) == ranked.map(\.id).filter { $0 != "hidden-envelope" })
        #expect(search.results.first(where: { $0.id == "visible-envelope" })?.content == "Visible zirconium")
        let expected: Set<String> = ["main", "typed", "legacy", "visible-envelope", "detached"]
        #expect(search.hits.map(\.message.id) == ranked.map(\.id).filter(expected.contains))
        #expect(Set(search.hits.map(\.message.id)) == expected)

        let bot = try #require(search.hits.first { $0.message.id == "main" })
        #expect(bot.owner.botId == "bot-main" && bot.owner.groupId == nil && bot.owner.name == "Ava")
        #expect(bot.threadId == "thread-main" && bot.message.role == .bot && bot.message.kind == .text)
        #expect(bot.message.at == 12_000 && bot.snippet == "📌 \(start)zirconium\(end)")
        let wrapped = try #require(search.hits.first { $0.message.id == "visible-envelope" })
        #expect(wrapped.message.text == "Visible zirconium")
        #expect(wrapped.snippet == "Visible \(start)zirconium\(end)")

        let scoped = try await db.companionSearch(
            query: "zirconium", inThread: room.threadId, limit: 50, snippetStart: start, snippetEnd: end
        )
        #expect(scoped.results == (try await db.search(query: "zirconium", inThread: room.threadId)))
        #expect(scoped.hits.count == 1)
        let roomHit = try #require(scoped.hits.first)
        #expect(roomHit.message.id == "typed" && roomHit.threadId == room.threadId)
        #expect(roomHit.owner.groupId == room.id && roomHit.owner.botId == nil && roomHit.owner.name == room.name)
        #expect(roomHit.message.from?.name == "Ava")
        let legacyHit = try #require(search.hits.first { $0.message.id == "legacy" })
        #expect(legacyHit.owner.groupId == legacy.id && legacyHit.owner.name == "Archive")
    }

    @Test("Companion search fills its result limit across tied invisible rows and preserves the legacy ranked page")
    func companionSearchLooksPastUnopenableRankedRows() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await db.upsertThread(.init(id: "thread-orphan", title: "Unowned"))
        let room = Room(
            id: "room-later", threadId: "thread-later", name: "Later",
            memberIds: ["bot-a"], defaultResponder: .init(kind: "mentions"),
            bulletin: "", unread: false, createdAt: 1
        )
        try await db.insertNativeRoom(room)
        for index in 0..<34 {
            try await db.insertMessage(.init(
                id: "unopenable-\(index)", threadId: "thread-orphan", role: "user",
                content: "titanite titanite titanite", createdAt: 1
            ))
        }
        try await db.insertMessage(.init(
            id: "room-match", threadId: room.threadId, role: "user",
            content: "The range marker is titanite and will appear after other matches.", createdAt: 1
        ))

        let start = "\u{E000}"
        let end = "\u{E001}"
        let search = try await db.companionSearch(
            query: "titanite", inThread: nil, limit: 1, snippetStart: start, snippetEnd: end
        )
        let ranked = try await db.search(query: "titanite", limit: 1)
        #expect(search.results == ranked && ranked.first?.threadId == "thread-orphan")
        #expect(search.hits.map(\.message.id) == ["room-match"])
        #expect(search.hits.first?.owner.groupId == room.id)
        let unowned = try await db.companionSearch(
            query: "titanite", inThread: "thread-orphan", limit: 1, snippetStart: start, snippetEnd: end
        )
        #expect(unowned.results.count == 1 && unowned.hits.isEmpty)
    }

    @Test("routine run logs and webhook deliveries can be recorded and queried")
    func routineRunAndWebhookLogging() async throws {
        let db = try DatabaseService(path: ":memory:")
        let run = RoutineRunRecord(
            id: "run-101",
            routineId: "nightly-cleanup",
            botId: "bot-housekeeper",
            status: "success",
            completedAt: Date().timeIntervalSince1970
        )
        try await db.recordRoutineRun(run)

        let runs = try await db.loadRoutineRuns(forRoutine: "nightly-cleanup")
        #expect(runs.count == 1)
        #expect(runs.first?.id == "run-101")
        #expect(runs.first?.status == "success")

        let webhook = WebhookDeliveryRecord(
            id: "wh-202",
            webhookId: "github-webhook",
            botId: "bot-builder",
            statusCode: 200,
            payload: "{\"event\": \"push\"}"
        )
        try await db.recordWebhookDelivery(webhook)

        let deliveries = try await db.loadWebhookDeliveries(forWebhook: "github-webhook")
        #expect(deliveries.count == 1)
        #expect(deliveries.first?.statusCode == 200)
        #expect(deliveries.first?.payload == "{\"event\": \"push\"}")
    }
}
