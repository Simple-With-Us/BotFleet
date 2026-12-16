import Foundation
import Testing
@testable import CompanionCore

@Suite("Standalone Mac reactions")
struct NativeDesktopReactionTests {
    private let emoji = "👍"

    @Test("A replay sets the same reaction and reopening preserves text, metadata and visible counts")
    func persistsDesiredStateAcrossRetryAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("reactions.sqlite").path
        let database = try await store(path)
        // A secondary conversation may exist only in SQLite, apart from the bot's raw task list.
        try await database.upsertThread(.init(id: "secondary", title: "Secondary", botId: "bot-a"))
        let record = MessageRecord(
            id: "local-message", threadId: "secondary", role: "assistant", content: "Keep the transcript", createdAt: 12,
            model: "fixture-engine", activeLeafId: "leaf",
            metadataJSON: #"{"parentId":"previous","future":{"value":9007199254740993},"reactions":[{"emoji":"👍","by":"bot-a","future":true}]}"#
        )
        try await database.insertMessage(record)
        let original = try #require(NativeDesktopFleetSource.message(from: record))
        let add = try #require(NativeDesktopReactionRequest(owner: .bot("bot-a"), threadId: record.threadId, message: original, emoji: emoji))
        let added = try await database.setNativeDesktopReaction(add)
        let replayed = try await database.setNativeDesktopReaction(add)
        #expect(added == replayed)
        #expect(MacConversationActionContext.reactionGroups(for: added.reactions) == [
            MacReactionGroup(emoji: emoji, count: 2, mine: true),
        ])

        let reopened = try DatabaseService(path: path)
        let afterReopen = try #require(try await reopened.loadMessage(id: record.id))
        #expect(afterReopen.content == record.content)
        #expect(afterReopen.createdAt == record.createdAt)
        #expect(afterReopen.activeLeafId == record.activeLeafId)
        #expect(afterReopen.model == record.model)
        #expect(afterReopen.metadataJSON?.contains("9007199254740993") == true)
        #expect(NativeDesktopFleetSource.message(from: afterReopen) == added)

        let remove = try #require(NativeDesktopReactionRequest(owner: .bot("bot-a"), threadId: record.threadId, message: added, emoji: emoji))
        let removed = try await reopened.setNativeDesktopReaction(remove)
        let removedRecord = try #require(try await reopened.loadMessage(id: record.id))
        #expect(removedRecord.metadataJSON?.contains(#""future":true"#) == true)
        #expect(removedRecord.metadataJSON?.contains("9007199254740993") == true)
        #expect(MacConversationActionContext.reactionGroups(for: removed.reactions) == [
            MacReactionGroup(emoji: emoji, count: 1, mine: false),
        ])
        #expect(try await reopened.setNativeDesktopReaction(remove) == removed)
    }

    @Test("The database refuses foreign ownership, another thread’s row, and a replaced message")
    func refusesForeignOrStaleRows() async throws {
        let database = try await store()
        let record = MessageRecord(id: "same-id", threadId: "thread-a", role: "user", content: "Original", createdAt: 2)
        try await database.insertMessage(record)
        let original = try #require(NativeDesktopFleetSource.message(from: record))
        for (owner, thread) in [(.bot("bot-b") as NativeDesktopReactionRequest.Owner, "thread-a"), (.bot("bot-b"), "thread-b")] {
            let request = try #require(NativeDesktopReactionRequest(owner: owner, threadId: thread, message: original, emoji: emoji))
            await #expect(throws: NativeDesktopReactionError.unavailable) {
                _ = try await database.setNativeDesktopReaction(request)
            }
        }
        #expect(try await database.loadMessage(id: record.id) == record)

        let stale = try #require(NativeDesktopReactionRequest(owner: .bot("bot-a"), threadId: "thread-a", message: original, emoji: emoji))
        let changed = MessageRecord(id: record.id, threadId: record.threadId, role: "user", content: "Replaced", createdAt: 2)
        try await database.insertMessage(changed)
        await #expect(throws: NativeDesktopReactionError.changed) { _ = try await database.setNativeDesktopReaction(stale) }
        #expect(try await database.loadMessage(id: record.id) == changed)
    }

    @Test("A legacy room envelope remains readable after removing duplicate local reactions")
    func patchesOnlyTheOwnedLegacyRoomEnvelope() async throws {
        let database = try await store()
        let room = Room(id: "room", threadId: "room-thread", name: "Fixture Room", memberIds: ["bot-a"],
                        defaultResponder: .init(kind: "agent", botId: "bot-a"), bulletin: "", unread: false, createdAt: 1)
        try await database.upsertThread(.init(id: room.threadId, title: room.name))
        try await database.upsertRoom(.init(id: room.id, name: room.name, threadId: room.threadId, createdAt: 1,
                                           rawJSON: String(decoding: try JSONEncoder().encode(room), as: UTF8.self)))
        let record = MessageRecord(
            id: "legacy-message", threadId: room.threadId, role: "assistant", content:
                #"{"id":"legacy-message","role":"bot","kind":"text","at":2,"text":"Keep the legacy text","future":"keep","reactions":[{"emoji":"👍","by":"user"},{"emoji":"👍","by":"user"},{"emoji":"❤️","by":"bot-a"}]}"#,
            createdAt: 2
        )
        try await database.insertMessage(record)
        let original = try #require(NativeDesktopFleetSource.message(from: record))
        let request = try #require(NativeDesktopReactionRequest(owner: .room(room.id), threadId: room.threadId, message: original, emoji: emoji))
        let result = try await database.setNativeDesktopReaction(request)
        #expect(result.text == "Keep the legacy text")
        #expect(MacConversationActionContext.reactionGroups(for: result.reactions) == [
            MacReactionGroup(emoji: "❤️", count: 1, mine: false),
        ])
        let patched = try #require(try await database.loadMessage(id: record.id))
        #expect(patched.metadataJSON == nil)
        #expect(patched.content.contains(#""future":"keep""#))

        var duplicate = room
        duplicate.id = "another-room"
        try await database.upsertRoom(.init(id: duplicate.id, name: duplicate.name, threadId: duplicate.threadId, createdAt: 1,
                                           rawJSON: String(decoding: try JSONEncoder().encode(duplicate), as: UTF8.self)))
        let ambiguous = try #require(NativeDesktopReactionRequest(owner: .room(room.id), threadId: room.threadId, message: result, emoji: emoji))
        await #expect(throws: NativeDesktopReactionError.unavailable) { _ = try await database.setNativeDesktopReaction(ambiguous) }
        #expect(try await database.loadMessage(id: record.id) == patched)
    }

    @Test("The local capability offers reactions without edit, regeneration or execution rights")
    func standaloneMenuOffersReactionsOnly() async throws {
        let database = try await store()
        let record = try #require(try await database.loadBot(id: "bot-a"))
        let bot = try JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8))
        var message = Message(id: "user-message", role: .user, kind: .text, at: 1)
        message.text = "Read this"
        let context = MacConversationActionContext(message: message, threadId: bot.threadId, transcript: [message], bot: bot,
                                                   canWrite: false, canWriteLocalReactions: true)
        #expect(context.canReact)
        #expect(context.availableActions.count == MacReactionChoice.allCases.count)
        #expect(!context.canEdit && !context.canRegenerate && !context.canRetry && !context.canSwitchVersion)
        message.queued = true
        #expect(NativeDesktopReactionRequest(owner: .bot(bot.id), threadId: bot.threadId, message: message, emoji: emoji) == nil)
    }

    @Test("A malformed reaction list cannot erase persisted metadata")
    func refusesMalformedMetadataWithoutWriting() async throws {
        let database = try await store()
        let record = MessageRecord(id: "malformed", threadId: "thread-a", role: "user", content: "Keep it", createdAt: 2,
                                   metadataJSON: #"{"reactions":["unexpected"],"other":{"keep":true}}"#)
        try await database.insertMessage(record)
        let row = try #require(NativeDesktopFleetSource.message(from: record))
        let request = try #require(NativeDesktopReactionRequest(owner: .bot("bot-a"), threadId: "thread-a", message: row, emoji: emoji))
        await #expect(throws: NativeDesktopReactionError.invalidMetadata) {
            _ = try await database.setNativeDesktopReaction(request)
        }
        #expect(try await database.loadMessage(id: record.id) == record)
    }

    private func store(_ path: String = ":memory:") async throws -> DatabaseService {
        let database = try DatabaseService(path: path)
        for suffix in ["a", "b"] {
            let bot = "bot-\(suffix)"
            let thread = "thread-\(suffix)"
            let raw = ##"{"id":"\##(bot)","threadId":"\##(thread)","name":"Fixture","title":"Assistant","description":"","notifications":false,"color":"#332255","unread":false,"modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}"##
            try await database.upsertBot(.init(id: bot, name: "Fixture", threadId: thread, createdAt: 1, rawJSON: raw))
            try await database.upsertThread(.init(id: thread, title: "Fixture", botId: bot))
        }
        return database
    }
}
