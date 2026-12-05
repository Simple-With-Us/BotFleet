import Foundation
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
