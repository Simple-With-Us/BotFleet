import Foundation
import SQLite3
import Testing
@testable import CompanionCore

struct NativeBotMessagePinTests {
    @Test("Native bot pins persist and publish an explicit removal", .timeLimit(.minutes(1)))
    func persistenceAndProfiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("bot-pins.sqlite").path
        let database = try DatabaseService(path: path)
        try await seedBot(database)
        try await database.insertMessage(message("first", at: 1))
        try await database.insertMessage(message("second", at: 2))
        var profiles = await database.nativeBotProfileChanges().makeAsyncIterator()

        let revoked = NativeBotProfileAuthorization()
        revoked.invalidate()
        await #expect(throws: NativeBotProfileAuthorization.Revoked.self) {
            try await database.setNativeBotMessagePin(
                botId: "bot-a", threadId: "thread-a", pinnedMessageId: "second", expectedPinnedMessageId: nil,
                authorization: revoked
            )
        }
        let afterRevocation = try await NativeDesktopFleetSource(database: database).botSummary(id: "bot-a")
        #expect(afterRevocation?.pinnedMessageId == nil)

        // Two unlinked dispatcher rows form a linear native conversation.
        try await pin(database, "first", expecting: nil)
        let pinned = try #require(await profiles.next())
        #expect(pinned.includesMessagePin == true)
        #expect(pinned.pinnedMessageId == "first")
        let reopened = try DatabaseService(path: path)
        let snapshot = try await NativeDesktopFleetSource(database: reopened).snapshot()
        let bot = try #require(snapshot.fleet.bots.first)
        #expect(bot.supportsScopedMessagePins == true)
        #expect(bot.pinnedMessageId == "first")
        try await reopened.requireNativeBotMessagePin(botId: "bot-a", threadId: "thread-a", messageId: "first")
        let stored = try #require(try await reopened.loadBot(id: "bot-a"))
        #expect(StoredTranscriptMessage.object(stored.rawJSON)?["futureSetting"] as? String == "retained")

        let legacy = try JSONDecoder().decode(NativeBotProfile.self, from: Data(#"""
        {"id":"bot-a","threadId":"thread-a","name":"Renamed","title":"","description":"","notifications":false}
        """#.utf8))
        #expect(legacy.applying(to: bot).name == "Renamed")
        #expect(legacy.applying(to: bot).pinnedMessageId == "first")

        await #expect(throws: NativeBotMessagePinError.pinChanged) { try await pin(database, "second", expecting: nil) }
        try await pin(database, nil, expecting: "first")
        let cleared = try #require(await profiles.next())
        let decoded = try JSONDecoder().decode(NativeBotProfile.self, from: JSONEncoder().encode(cleared))
        #expect(decoded.includesMessagePin == true)
        #expect(decoded.applying(to: bot).pinnedMessageId == nil)
        #expect(try await NativeDesktopFleetSource(database: reopened).botSummary(id: "bot-a")?.pinnedMessageId == nil)
        await #expect(throws: NativeBotMessagePinError.pinChanged) {
            try await database.requireNativeBotMessagePin(botId: "bot-a", threadId: "thread-a", messageId: "first")
        }
    }

    @Test("Native bot pin eligibility follows saved ancestry and native appends")
    func ancestryAndEligibleRows() async throws {
        let database = try DatabaseService()
        try await seedBot(database)
        try await database.upsertThread(.init(id: "thread-other", title: "Other", botId: "bot-other"))
        try await database.insertMessage(message("start", at: 1, metadata: #"{"parentId":null}"#))
        // The older import stores its full envelope in the content column.
        try await database.insertMessage(message(
            "middle", at: 2, text: #"{"id":"middle","at":2,"role":"bot","kind":"text","text":"Midpoint","parentId":"start"}"#
        ))
        try await database.insertMessage(message("active", at: 3, leaf: "active", metadata: #"{"parentId":"middle"}"#))
        try await database.insertMessage(message("sibling", at: 4, metadata: #"{"parentId":"start"}"#))
        try await database.insertMessage(message("native-reply", at: 5))
        try await database.insertMessage(message("blank", at: 6, text: " \n "))
        try await database.insertMessage(message("pending", at: 7, metadata: #"{"queueId":"pending"}"#))
        try await database.insertMessage(message("activity", at: 8, kind: "activity"))
        try await database.insertMessage(message("foreign", threadId: "thread-other", at: 9))
        try await database.insertMessage(message("queued", at: 10, metadata: #"{"queued":true,"queueId":"another-id"}"#))

        let eligible = try await database.nativeBotMessagePinCandidates(
            botId: "bot-a", threadId: "thread-a",
            messageIds: ["start", "active", "middle", "native-reply", "sibling", "blank", "pending", "activity", "foreign", "queued"]
        )
        #expect(eligible == Set(["start", "active", "middle", "native-reply"].map { Data($0.utf8) }))

        for id in ["sibling", "blank", "pending", "activity", "foreign", "queued", "missing"] {
            await #expect(throws: NativeBotMessagePinError.messageMissing) { try await pin(database, id, expecting: nil) }
        }
        try await pin(database, "active", expecting: nil)
        // A newer explicit leaf replaces the previously selected branch.
        try await database.insertMessage(message("sibling", at: 4, leaf: "sibling", metadata: #"{"parentId":"start"}"#))
        await #expect(throws: NativeBotMessagePinError.messageMissing) { try await pin(database, nil, expecting: "active") }
        await #expect(throws: NativeBotMessagePinError.messageMissing) {
            try await database.requireNativeBotMessagePin(botId: "bot-a", threadId: "thread-a", messageId: "active")
        }
        try await pin(database, "native-reply", expecting: "active")
        try await pin(database, nil, expecting: "native-reply")
    }

    @Test("Native bot pins reject mismatched, archived and malformed scopes")
    func scope() async throws {
        let database = try DatabaseService()
        try await seedBot(database)
        try await database.upsertThread(.init(id: "thread-task", title: "Task", botId: "bot-a"))
        try await database.insertMessage(message("first", at: 1))
        try await database.insertMessage(message("task-row", threadId: "thread-task", at: 2))

        await #expect(throws: NativeBotMessagePinError.wrongThread) {
            try await pin(database, "task-row", expecting: nil, threadId: "thread-task")
        }
        await #expect(throws: NativeBotMessagePinError.botMissing) {
            try await pin(database, "first", expecting: nil, botId: "missing-bot")
        }
        await #expect(throws: NativeBotMessagePinError.invalidIDs) {
            try await pin(database, "first\0alias", expecting: nil)
        }
        await #expect(throws: NativeBotMessagePinError.invalidIDs) {
            try await pin(database, String(repeating: "a", count: CompanionFieldLimits.waitIdentifier + 1), expecting: nil)
        }
        await #expect(throws: NativeBotMessagePinError.invalidIDs) {
            try await pin(database, nil, expecting: nil)
        }

        try await seedBot(database, settings: #", "tasks":[{"threadId":"thread-a","title":"Main","createdAt":1,"archivedAt":2}]"#)
        #expect(try await NativeDesktopFleetSource(database: database).botSummary(id: "bot-a")?.supportsScopedMessagePins == nil)
        await #expect(throws: NativeBotMessagePinError.wrongThread) { try await pin(database, "first", expecting: nil) }
        try await seedBot(database, settings: #", "hidden":true"#)
        await #expect(throws: NativeBotMessagePinError.wrongThread) { try await pin(database, "first", expecting: nil) }

        try await seedBot(database, recordedThreadId: "thread-task")
        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()
        #expect(snapshot.fleet.bots.first?.supportsScopedMessagePins == nil)
        await #expect(throws: NativeBotMessagePinError.wrongThread) { try await pin(database, "first", expecting: nil) }
        try await seedBot(database)
        try await database.upsertThread(.init(id: "thread-a", title: "Elsewhere", botId: "bot-other"))
        await #expect(throws: NativeBotMessagePinError.wrongThread) { try await pin(database, "first", expecting: nil) }
    }

    @Test("Native bot pins work after migrating a database without message metadata")
    func legacySchemaMigration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path
        do {
            var raw: OpaquePointer?
            let result = sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
            defer { sqlite3_close(raw) }
            try #require(result == SQLITE_OK)
            try #require(sqlite3_exec(raw, """
                CREATE TABLE threads (
                    id TEXT PRIMARY KEY, title TEXT NOT NULL, bot_id TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL
                );
                CREATE TABLE messages (
                    id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, role TEXT NOT NULL, kind TEXT NOT NULL,
                    content TEXT NOT NULL, created_at REAL NOT NULL, model TEXT, active_leaf_id TEXT,
                    FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
                );
                INSERT INTO threads VALUES ('thread-a', 'Main', 'bot-a', 1, 1);
                INSERT INTO messages VALUES ('legacy-row', 'thread-a', 'user', 'text', 'Legacy message', 1, NULL, NULL);
                """, nil, nil, nil) == SQLITE_OK)
        }
        let database = try DatabaseService(path: path)
        try await seedBot(database)
        try await pin(database, "legacy-row", expecting: nil)
        #expect(try await NativeDesktopFleetSource(database: database).botSummary(id: "bot-a")?.pinnedMessageId == "legacy-row")
    }

    private func seedBot(
        _ database: DatabaseService, recordedThreadId: String = "thread-a", settings: String = ""
    ) async throws {
        let rawJSON = #"""
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"","description":"",
         "notifications":false,"color":"#3366ff","unread":false,
         "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1,
         "futureSetting":"retained"\#(settings)}
        """#
        try await database.upsertBot(.init(id: "bot-a", name: "Ava", threadId: recordedThreadId, createdAt: 1, rawJSON: rawJSON))
        try await database.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
    }

    private func message(
        _ id: String, threadId: String = "thread-a", at: Double, kind: String = "text", text: String = "Fixture text",
        leaf: String? = nil, metadata: String? = nil
    ) -> MessageRecord {
        MessageRecord(
            id: id, threadId: threadId, role: "assistant", kind: kind, content: text, createdAt: at,
            activeLeafId: leaf, metadataJSON: metadata
        )
    }

    private func pin(
        _ database: DatabaseService, _ next: String?, expecting previous: String?,
        botId: String = "bot-a", threadId: String = "thread-a"
    ) async throws {
        try await database.setNativeBotMessagePin(
            botId: botId, threadId: threadId, pinnedMessageId: next, expectedPinnedMessageId: previous
        )
    }
}
