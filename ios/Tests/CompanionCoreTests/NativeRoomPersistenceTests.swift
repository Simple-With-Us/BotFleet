import Foundation
import SQLite3
import Testing
@testable import CompanionCore

@Suite("Native room storage")
struct NativeRoomPersistenceTests {
    @Test("Room setup and attributed transcript survive reopening the SQLite file")
    func roomSurvivesReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("rooms.sqlite").path
        var room = makeRoom()
        room.unread = true
        room.working = true
        room.busyBotId = "bot-b"
        room.messages = []
        room.hasMore = true

        do {
            let database = try DatabaseService(path: path)
            try await database.insertNativeRoom(room)
            try await database.saveNativeRoomMessage(userMessage(threadId: room.threadId), roomId: room.id)
            let response = botMessage(threadId: room.threadId)
            try await database.saveNativeRoomMessage(response, roomId: room.id)
            try await database.saveNativeRoomMessage(response, roomId: room.id)
        }

        let database = try DatabaseService(path: path)
        let reloaded = try #require(try await database.loadNativeRoom(id: room.id))
        #expect(reloaded.id == room.id)
        #expect(reloaded.threadId == room.threadId)
        #expect(reloaded.name == room.name)
        #expect(reloaded.memberIds == ["bot-b", "bot-a"])
        #expect(reloaded.defaultResponder == room.defaultResponder)
        #expect(reloaded.bulletin == room.bulletin)
        #expect(reloaded.cwd == room.cwd)
        #expect(reloaded.createdAt == room.createdAt)
        #expect(!reloaded.unread)
        #expect(!reloaded.isWorking)
        #expect(reloaded.busyBotId == nil)
        #expect(reloaded.messages == nil)
        #expect(reloaded.hasMore == nil)

        let thread = try #require(try await database.loadThread(id: room.threadId))
        #expect(thread.botId == nil)
        #expect(thread.title == room.name)
        #expect(thread.createdAt == room.createdAt / 1000)
        #expect(thread.updatedAt == 1_700_000_200.125)

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()
        let hydrated = try #require(snapshot.fleet.groups.first)
        #expect(hydrated.id == room.id)
        #expect(hydrated.hasMore == false)
        let messages = try #require(hydrated.messages)
        #expect(messages.map(\.text) == ["Are we ready?", "Build is green."])
        #expect(messages.map(\.role) == [.user, .bot])
        #expect(messages.first?.from == nil)
        #expect(messages.last?.at == 1_700_000_200_125)
        #expect(messages.last?.from == Sender(botId: "bot-b", name: "Mina", color: "#2468AC"))

        let settled = await NativeDesktopFleetSource(database: database).settledFrames(threadId: room.threadId)
        if case let .message(threadId, message)? = settled.last {
            #expect(threadId == room.threadId)
            #expect(message.from == messages.last?.from)
        } else {
            Issue.record("Expected the stored room reply")
        }
    }

    @Test("Room creation cannot repurpose an existing transcript or leave an orphan after a duplicate")
    func roomCreationPreservesExistingOwnership() async throws {
        let database = try DatabaseService()
        let botThread = ThreadRecord(id: "bot-thread", title: "Bot Chat", botId: "bot-a", createdAt: 10, updatedAt: 10)
        let looseThread = ThreadRecord(id: "loose-thread", title: "Old Chat", createdAt: 20, updatedAt: 20)
        try await database.upsertThread(botThread)
        try await database.upsertThread(looseThread)
        try await database.upsertBot(StoredBotRecord(
            id: "bot-b", name: "Mina", threadId: "reserved-main", createdAt: 10, rawJSON: "{}"
        ))
        for threadId in [botThread.id, looseThread.id, "reserved-main"] {
            await #expect(throws: DatabaseError.self) {
                try await database.insertNativeRoom(makeRoom(id: "invalid-\(threadId)", threadId: threadId))
            }
        }
        #expect(try await database.loadNativeRooms().isEmpty)
        #expect(try await database.loadThread(id: botThread.id) == botThread)
        #expect(try await database.loadThread(id: looseThread.id) == looseThread)
        #expect(try await database.loadThread(id: "reserved-main") == nil)

        let room = makeRoom()
        try await database.insertNativeRoom(room)
        await #expect(throws: DatabaseError.self) {
            try await database.insertNativeRoom(makeRoom(id: room.id, threadId: "would-be-orphan"))
        }
        await #expect(throws: DatabaseError.self) {
            try await database.insertNativeRoom(makeRoom(id: "another-room", threadId: room.threadId))
        }
        #expect(try await database.loadThread(id: "would-be-orphan") == nil)
        #expect(try await database.loadNativeRooms().map(\.id) == [room.id])

        await #expect(throws: DatabaseError.self) {
            try await database.upsertThread(ThreadRecord(id: room.threadId, title: "Wrong Owner", botId: "bot-a"))
        }
        await #expect(throws: DatabaseError.self) {
            try await database.upsertBot(StoredBotRecord(
                id: "bot-b", name: "Mina", threadId: room.threadId, createdAt: 10, rawJSON: "{}"
            ))
        }
        #expect(try await database.loadThread(id: room.threadId)?.botId == nil)
        #expect(try await database.loadBots().first?.threadId == "reserved-main")
    }

    @Test("A room message can target only its own transcript and cannot take another thread's message ID")
    func roomMessageAdmission() async throws {
        let database = try DatabaseService()
        let room = makeRoom()
        let other = makeRoom(id: "other", threadId: "other-thread")
        try await database.insertNativeRoom(room)
        try await database.insertNativeRoom(other)

        await #expect(throws: DatabaseError.notFound) {
            try await database.saveNativeRoomMessage(userMessage(threadId: room.threadId), roomId: "missing-room")
        }
        await #expect(throws: DatabaseError.executionFailed("Room message targets a different thread")) {
            try await database.saveNativeRoomMessage(userMessage(threadId: other.threadId), roomId: room.id)
        }
        #expect(try await database.loadAllMessages(forThread: other.threadId).isEmpty)

        try await database.upsertThread(ThreadRecord(id: "bot-thread", title: "Bot Chat", botId: "bot-a"))
        let original = userMessage(threadId: "bot-thread")
        try await database.insertMessage(original)
        await #expect(throws: DatabaseError.messageThreadConflict(
            id: original.id, existingThreadId: "bot-thread", incomingThreadId: room.threadId
        )) {
            try await database.saveNativeRoomMessage(userMessage(threadId: room.threadId), roomId: room.id)
        }
        #expect(try await database.loadAllMessages(forThread: room.threadId).isEmpty)
        #expect(try await database.loadAllMessages(forThread: "bot-thread") == [original])
    }

    @Test("Native Room pins survive reopen and refuse stale, foreign, and inactive-branch messages")
    func nativeRoomMessagePinOwnership() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("room-pins.sqlite").path
        let room = makeRoom()
        let foreign = makeRoom(id: "foreign-room", threadId: "foreign-thread")
        let first = userMessage(threadId: room.threadId)
        let second = botMessage(threadId: room.threadId)
        do {
            let database = try DatabaseService(path: path)
            try await database.insertNativeRoom(room)
            try await database.insertNativeRoom(foreign)
            try await database.saveNativeRoomMessage(first, roomId: room.id)
            try await database.saveNativeRoomMessage(second, roomId: room.id)
            try await database.saveNativeRoomMessage(.init(
                id: "foreign", threadId: foreign.threadId, role: "user", content: "Another Room", createdAt: 1
            ), roomId: foreign.id)
            var raw: OpaquePointer?
            try #require(sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            defer { sqlite3_close(raw) }
            try #require(sqlite3_exec(raw, """
            UPDATE native_rooms SET settings_json = json_set(settings_json, '$.futureRoomSetting', 'retained')
            WHERE id = 'room-a';
            """, nil, nil, nil) == SQLITE_OK)
            try await database.setNativeRoomMessagePin(
                roomId: room.id, threadId: room.threadId, pinnedMessageId: second.id, expectedPinnedMessageId: nil
            )
            var row: OpaquePointer?
            let sql = "SELECT json_extract(settings_json, '$.futureRoomSetting') FROM native_rooms WHERE id = 'room-a';"
            try #require(sqlite3_prepare_v2(raw, sql, -1, &row, nil) == SQLITE_OK)
            defer { sqlite3_finalize(row) }
            try #require(sqlite3_step(row) == SQLITE_ROW)
            #expect(String(cString: sqlite3_column_text(row, 0)) == "retained")
        }

        let database = try DatabaseService(path: path)
        let fleet = try await NativeDesktopFleetSource(database: database).snapshot()
        let reopened = try #require(fleet.fleet.groups.first { $0.id == room.id })
        #expect(reopened.pinnedMessageId == second.id)
        #expect(reopened.supportsScopedMessagePins == true)
        #expect(reopened.memberIds == room.memberIds)
        #expect(reopened.bulletin == room.bulletin)

        func pin(_ next: String?, expecting previous: String?, in thread: String = "room-thread") async throws {
            try await database.setNativeRoomMessagePin(
                roomId: room.id, threadId: thread, pinnedMessageId: next, expectedPinnedMessageId: previous
            )
        }
        await #expect(throws: NativeRoomMessagePinError.pinChanged) { try await pin(nil, expecting: first.id) }
        await #expect(throws: NativeRoomMessagePinError.wrongThread) {
            try await pin(nil, expecting: second.id, in: foreign.threadId)
        }
        await #expect(throws: NativeRoomMessagePinError.messageMissing) { try await pin("foreign", expecting: second.id) }
        // A stored sibling stays outside the active path after the new reply.
        try await database.insertMessage(.init(
            id: "active-sibling", threadId: room.threadId, role: "assistant", content: "New active reply",
            createdAt: 1_700_000_300, metadataJSON: #"{"parentId":"user-message"}"#
        ))
        await #expect(throws: NativeRoomMessagePinError.messageMissing) { try await pin(nil, expecting: second.id) }
        let revoked = NativeBotProfileAuthorization()
        revoked.invalidate()
        await #expect(throws: NativeBotProfileAuthorization.Revoked.self) {
            try await database.setNativeRoomMessagePin(
                roomId: room.id, threadId: room.threadId, pinnedMessageId: first.id,
                expectedPinnedMessageId: second.id, authorization: revoked
            )
        }
        #expect(try await database.loadNativeRoom(id: room.id)?.pinnedMessageId == second.id)
        try await pin(first.id, expecting: second.id)
        try await pin(nil, expecting: first.id)
        #expect(try await DatabaseService(path: path).loadNativeRoom(id: room.id)?.pinnedMessageId == nil)
    }

    private func makeRoom(id: String = "room-a", threadId: String = "room-thread") -> Room {
        Room(
            id: id, threadId: threadId, name: "Launch Room", memberIds: ["bot-b", "bot-a"],
            defaultResponder: GroupResponder(kind: "member", botId: "bot-b"), bulletin: "Coordinate the launch.",
            unread: false, createdAt: 1_700_000_000_125, cwd: "/fixture/project"
        )
    }

    private func userMessage(threadId: String) -> MessageRecord {
        MessageRecord(id: "user-message", threadId: threadId, role: "user", content: "Are we ready?", createdAt: 1_700_000_100)
    }

    private func botMessage(threadId: String) -> MessageRecord {
        MessageRecord(
            id: "bot-message", threadId: threadId, role: "assistant", content: "Build is green.", createdAt: 1_700_000_200.125,
            metadataJSON: ##"{"from":{"botId":"bot-b","name":"Mina","color":"#2468AC"}}"##
        )
    }
}
