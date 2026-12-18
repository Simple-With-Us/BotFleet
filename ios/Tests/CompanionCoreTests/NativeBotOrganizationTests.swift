import Foundation
import SQLite3
import Testing
@testable import CompanionCore

struct NativeBotOrganizationTests {
    @Test("Native organization edits compare only their field and preserve concurrent changes")
    func disjointAndStaleChanges() async throws {
        let database = try DatabaseService()
        let original = try await seedBot(database)
        try await database.insertMessage(.init(
            id: "pinned-message", threadId: original.threadId, role: "assistant", kind: "text",
            content: "Remember this", createdAt: 1
        ))
        try await database.setNativeBotMessagePin(
            botId: original.id, threadId: original.threadId,
            pinnedMessageId: "pinned-message", expectedPinnedMessageId: nil
        )
        try await database.updateDesktopBotProfile(id: original.id, patch: .init(name: "New name"))

        let pinned = try await database.changeNativeBotOrganization(original, patch: .pin(true))
        #expect(pinned.pinned == true)
        await #expect(throws: NativeBotOrganizationError.changed) {
            try await database.changeNativeBotOrganization(original, patch: .pin(false))
        }
        let moved = try await database.changeNativeBotOrganization(original, patch: .moveToSection("  Research  "))
        #expect(moved.section == "Research")
        #expect(moved.pinned == true)
        #expect(moved.pinnedMessageId == "pinned-message")
        #expect(moved.name == "New name")
        let unread = try await database.changeNativeBotOrganization(original, patch: .markUnread)
        #expect(unread.unread)
        await #expect(throws: NativeBotOrganizationError.changed) {
            try await database.changeNativeBotOrganization(original, patch: .init(unread: false))
        }

        let read = try await database.changeNativeBotOrganization(unread, patch: .init(unread: false))
        let cleared = try await database.changeNativeBotOrganization(read, patch: .moveToSection(nil))
        let unpinned = try await database.changeNativeBotOrganization(cleared, patch: .pin(false))
        #expect(!unpinned.unread)
        #expect(unpinned.section == nil)
        #expect(unpinned.pinned == false)
        #expect(unpinned.pinnedMessageId == "pinned-message")
        let stored = try #require(try await database.loadBot(id: original.id))
        let raw = try #require(StoredTranscriptMessage.object(stored.rawJSON))
        #expect(raw["section"] == nil)
        #expect(raw["futureSetting"] as? String == "retained")
        #expect(raw["activity"] as? String == "fixture activity")
        #expect(try await database.loadMessage(id: "pinned-message")?.content == "Remember this")
    }

    @Test("Native archive and restore preserve the bot and publish scoped pin availability", .timeLimit(.minutes(1)))
    func archiveAndRestore() async throws {
        let path = try temporaryDatabasePath()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let database = try DatabaseService(path: path.path)
        let original = try await seedBot(database, settings: #", "pinned":true, "section":"Research""#)
        _ = try await seedBot(database, id: "archived-bot", settings: #", "hidden":true"#)
        _ = try await seedBot(database, id: "invalid-bot")
        try await database.upsertThread(.init(id: "thread-invalid-bot", title: "Main", botId: "different-owner"))
        var profiles = await database.nativeBotProfileChanges().makeAsyncIterator()
        await #expect(throws: NativeBotOrganizationError.archiveLastActiveBot) {
            try await database.changeNativeBotOrganization(original, patch: .archive)
        }
        let chief = try await seedBot(database, id: "chief-bot", settings: #", "chiefOfStaff":true"#)
        await #expect(throws: NativeBotOrganizationError.archiveChief) {
            try await database.changeNativeBotOrganization(chief, patch: .archive)
        }

        let archived = try await database.changeNativeBotOrganization(original, patch: .archive)
        #expect(archived.hidden == true)
        #expect(archived.pinned == true)
        #expect(archived.section == "Research")
        #expect(archived.supportsScopedMessagePins == nil)
        let archiveProfile = try #require(await profiles.next())
        #expect(archiveProfile.id == original.id)
        #expect(archiveProfile.organization?.hidden == true)
        #expect(archiveProfile.organization?.supportsScopedMessagePins == false)
        #expect(archiveProfile.includesMessagePin == nil)

        let reopened = try DatabaseService(path: path.path)
        let reread = try #require(try await NativeDesktopFleetSource(database: reopened).botSummary(id: original.id))
        #expect(reread.hidden == true)
        #expect(reread.section == "Research")
        await #expect(throws: NativeBotOrganizationError.changed) {
            try await database.changeNativeBotOrganization(original, patch: .restore)
        }
        let restored = try await database.changeNativeBotOrganization(archived, patch: .restore)
        #expect(restored.hidden == false)
        #expect(restored.supportsScopedMessagePins == true)
        #expect(try await NativeDesktopFleetSource(database: reopened).botSummary(id: original.id)?.hidden == false)
        let restoreProfile = try #require(await profiles.next())
        #expect(restoreProfile.organization?.hidden == false)
        #expect(restoreProfile.organization?.supportsScopedMessagePins == true)
    }

    @Test("Native chief moves cannot take a section with an incumbent")
    func chiefMoves() async throws {
        let database = try DatabaseService()
        let chief = try await seedBot(database, settings: #", "chiefOfStaff":true, "section":"Research""#)
        let incumbent = try await seedBot(database, id: "incumbent", settings: #", "chiefOfStaff":true, "section":"  Operations  ""#)
        _ = try await seedBot(database, id: "unsectioned", settings: #", "chiefOfStaff":true"#)
        _ = try await seedBot(database, id: "accent", settings: #", "chiefOfStaff":true, "section":"Café""#)
        for patch in [BotOrganizePatch.moveToSection("Operations"), .moveToSection(nil), .moveToSection("Cafe\u{301}")] {
            await #expect(throws: NativeBotOrganizationError.chiefConflict) {
                try await database.changeNativeBotOrganization(chief, patch: patch)
            }
        }
        let moved = try await database.changeNativeBotOrganization(chief, patch: .moveToSection("Engineering"))
        #expect(moved.section == "Engineering")
        #expect(moved.chiefOfStaff == true)
        #expect(try await NativeDesktopFleetSource(database: database).botSummary(id: incumbent.id)?.chiefOfStaff == true)
    }

    @Test("Native archive preserves queued work and event waits")
    func unfinishedWork() async throws {
        let database = try DatabaseService()
        let original = try await seedBot(database)
        _ = try await seedBot(database, id: "second")
        let taskId = "task-thread"
        try await database.upsertThread(.init(id: taskId, title: "Task", botId: original.id))
        let queued = try await database.enqueueNativeMacSend(
            submissionID: UUID(), botId: original.id, threadId: taskId,
            text: "Queued", prompt: "Queued", attachmentCount: 0, digest: "fixture"
        )
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            try await database.changeNativeBotOrganization(original, patch: .archive)
        }
        #expect(try await database.pendingNativeMacQueue().first?.entry.id == queued.row.entry.id)
        _ = try await database.cancelNativeMacSend(botId: original.id, threadId: taskId, id: queued.row.entry.id)

        var wait = NativeEventWait(botId: original.id, threadId: taskId, predicate: .botIdle, createdAt: 1, deadlineAt: 2)
        try await database.saveNativeEventWait(wait)
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            try await database.changeNativeBotOrganization(original, patch: .archive)
        }
        wait.status = .completed
        try await database.saveNativeEventWait(wait)
        #expect(try await database.changeNativeBotOrganization(original, patch: .archive).hidden == true)
    }

    @Test("Native organization rejects malformed patches and mismatched byte identities")
    func malformedAndWrongScope() async throws {
        let database = try DatabaseService()
        let original = try await seedBot(database, threadId: "thread-\u{00e9}")
        for patch in [
            BotOrganizePatch(), .init(pinned: true, unread: true), .chiefOfStaff(true), .pinMessage("message")
        ] {
            await #expect(throws: NativeBotOrganizationError.unsupportedChange) {
                try await database.changeNativeBotOrganization(original, patch: patch)
            }
        }
        for name in [" ", "Bad\0Name", String(repeating: "🙂", count: 31)] {
            await #expect(throws: NativeBotOrganizationError.invalidSection) {
                try await database.changeNativeBotOrganization(original, patch: .init(section: .set(name)))
            }
        }
        let composed = try await database.changeNativeBotOrganization(original, patch: .moveToSection("Caf\u{00e9}"))
        let decomposed = try await database.changeNativeBotOrganization(composed, patch: .moveToSection("Cafe\u{0301}"))
        #expect(composed.section == decomposed.section)
        await #expect(throws: NativeBotOrganizationError.changed) {
            try await database.changeNativeBotOrganization(composed, patch: .moveToSection(nil))
        }

        let alias = {
            var bot = original
            bot.threadId = "thread-e\u{0301}"
            return bot
        }()
        #expect(alias.threadId == original.threadId)
        #expect(!alias.threadId.utf8.elementsEqual(original.threadId.utf8))
        await #expect(throws: NativeBotOrganizationError.unavailable) {
            try await database.changeNativeBotOrganization(alias, patch: .pin(true))
        }
        let stored = try #require(try await database.loadBot(id: original.id))
        try await database.upsertBot(.init(
            id: stored.id, name: stored.name, threadId: alias.threadId,
            createdAt: stored.createdAt, rawJSON: stored.rawJSON
        ))
        try await database.upsertThread(.init(id: alias.threadId, title: "Alias", botId: original.id))
        await #expect(throws: NativeBotOrganizationError.unavailable) {
            try await database.changeNativeBotOrganization(original, patch: .pin(true))
        }

        let duplicate = try await seedBot(database, settings: #", "threadId":"thread-bot-a""#)
        await #expect(throws: NativeBotOrganizationError.unavailable) {
            try await database.changeNativeBotOrganization(duplicate, patch: .pin(true))
        }
        try await database.upsertBot(stored)
        try await database.upsertThread(.init(id: original.threadId, title: "Elsewhere", botId: "foreign"))
        await #expect(throws: NativeBotOrganizationError.unavailable) {
            try await database.changeNativeBotOrganization(original, patch: .pin(true))
        }
    }

    @Test("A failed or cancelled native organization write rolls back without publishing", .timeLimit(.minutes(1)))
    func rollbackAndCancellation() async throws {
        let path = try temporaryDatabasePath()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let database = try DatabaseService(path: path.path)
        let original = try await seedBot(database)
        var profiles = await database.nativeBotProfileChanges().makeAsyncIterator()
        try executeSQL("""
            CREATE TRIGGER reject_pinned AFTER UPDATE OF raw_json ON bots
            WHEN json_extract(NEW.raw_json, '$.pinned') = 1
            BEGIN SELECT RAISE(FAIL, 'fixture write failure'); END;
            """, path: path)
        await #expect(throws: DatabaseError.self) {
            try await database.changeNativeBotOrganization(original, patch: .pin(true))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await database.changeNativeBotOrganization(original, patch: .moveToSection("Cancelled"))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let read = try #require(try await NativeDesktopFleetSource(database: database).botSummary(id: original.id))
        #expect(read.pinned == nil)
        #expect(read.section == nil)
        _ = try await database.changeNativeBotOrganization(original, patch: .markUnread)
        let first = try #require(await profiles.next())
        #expect(first.organization?.unread == true)
        #expect(first.organization?.section == nil)
        #expect(first.organization?.pinned == false)
    }

    private func seedBot(
        _ database: DatabaseService, id: String = "bot-a", threadId: String? = nil, settings: String = ""
    ) async throws -> Bot {
        let threadId = threadId ?? "thread-\(id)"
        let rawJSON = #"""
        {"id":"\#(id)","threadId":"\#(threadId)","name":"Ava","title":"","description":"",
         "notifications":false,"color":"#3366ff","unread":false,
         "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1,
         "futureSetting":"retained","activity":"fixture activity"\#(settings)}
        """#
        try await database.upsertBot(.init(id: id, name: "Ava", threadId: threadId, createdAt: 1, rawJSON: rawJSON))
        try await database.upsertThread(.init(id: threadId, title: "Main", botId: id))
        return try JSONDecoder().decode(Bot.self, from: Data(rawJSON.utf8))
    }

    private func temporaryDatabasePath() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent("bots.sqlite")
    }

    private func executeSQL(_ sql: String, path: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open_v2(path.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }
}
