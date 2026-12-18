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

    @Test("Room organization compares only the edited field and publishes the committed Room", .timeLimit(.minutes(1)))
    func nativeRoomOrganizationPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("room-organization.sqlite").path
        let database = try DatabaseService(path: path)
        let room = makeRoom()
        try await database.insertNativeRoom(room)
        let original = try #require(try await database.loadNativeRoom(id: room.id))
        let message = try await database.saveNativeRoomMessage(userMessage(threadId: room.threadId), roomId: room.id)
        let previousThread = try #require(try await database.loadThread(id: room.threadId))

        let secondWindow = try DatabaseService(path: path)
        try await secondWindow.setNativeRoomMessagePin(
            roomId: room.id, threadId: room.threadId, pinnedMessageId: message.id, expectedPinnedMessageId: nil
        )
        var raw: OpaquePointer?
        try #require(sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(raw) }
        try #require(sqlite3_exec(raw, """
        UPDATE native_rooms SET settings_json = json_set(settings_json,
            '$.memberIds[#]', 'bot-c', '$.futureRoomSetting', json('{"order":[1,2]}'))
        WHERE id = 'room-a';
        """, nil, nil, nil) == SQLITE_OK)

        let changes = await database.nativeRoomSettingsChanges()
        var events = changes.makeAsyncIterator()
        try await database.changeNativeRoomOrganization(original, change: .rename("  Dispatch Room  "))
        await #expect(throws: NativeRoomOrganizationError.nameChanged) {
            try await secondWindow.changeNativeRoomOrganization(original, change: .rename("Conflicting Name"))
        }
        let renamed = try #require(await events.next())
        #expect(renamed.name == "Dispatch Room")
        #expect(renamed.memberIds == room.memberIds + ["bot-c"])
        #expect(renamed.pinnedMessageId == message.id)
        #expect(renamed.defaultResponder == room.defaultResponder)
        #expect(renamed.bulletin == room.bulletin)
        #expect(renamed.cwd == room.cwd)
        #expect(try await database.loadNativeRoom(id: room.id) == renamed)

        try await database.changeNativeRoomOrganization(original, change: .section("  Operations  "))
        await #expect(throws: NativeRoomOrganizationError.sectionChanged) {
            try await secondWindow.changeNativeRoomOrganization(original, change: .section("Conflicting Section"))
        }
        let moved = try #require(await events.next())
        #expect(moved.section == "Operations")
        #expect(moved.name == "Dispatch Room")
        let reopened = try DatabaseService(path: path)
        #expect(try await reopened.loadNativeRoom(id: room.id) == moved)
        let thread = try #require(try await reopened.loadThread(id: room.threadId))
        #expect(thread.title == moved.name)
        #expect(thread.createdAt == previousThread.createdAt)
        #expect(thread.updatedAt == previousThread.updatedAt)
        #expect(try await reopened.loadAllMessages(forThread: room.threadId) == [message])

        try await database.changeNativeRoomOrganization(moved, change: .section(nil))
        let cleared = try #require(await events.next())
        #expect(cleared.section == nil)
        #expect(cleared.pinnedMessageId == message.id)
        #expect(try await reopened.loadNativeRoom(id: room.id) == cleared)
        var row: OpaquePointer?
        let sql = """
        SELECT json_extract(settings_json, '$.futureRoomSetting.order[1]'), json_type(settings_json, '$.section')
        FROM native_rooms WHERE id = 'room-a';
        """
        try #require(sqlite3_prepare_v2(raw, sql, -1, &row, nil) == SQLITE_OK)
        defer { sqlite3_finalize(row) }
        try #require(sqlite3_step(row) == SQLITE_ROW)
        #expect(sqlite3_column_int(row, 0) == 2)
        #expect(sqlite3_column_type(row, 1) == SQLITE_NULL)
    }

    @Test("Room organization rejects malformed input, unsupported rooms and canceled edits")
    func nativeRoomOrganizationAdmission() async throws {
        let database = try DatabaseService()
        let room = makeRoom()
        let foreign = makeRoom(id: "foreign-room", threadId: "foreign-thread")
        try await database.insertNativeRoom(room)
        try await database.insertNativeRoom(foreign)
        for invalid in [" \n ", "Name\0Tail", String(repeating: "😀", count: 51)] {
            await #expect(throws: NativeRoomOrganizationError.invalidName) {
                try await database.changeNativeRoomOrganization(room, change: .rename(invalid))
            }
        }
        for invalid in [" \n ", "Section\0Tail", String(repeating: "😀", count: 31)] {
            await #expect(throws: NativeRoomOrganizationError.invalidSection) {
                try await database.changeNativeRoomOrganization(room, change: .section(invalid))
            }
        }
        var wrongThread = room
        wrongThread.threadId = foreign.threadId
        await #expect(throws: NativeRoomOrganizationError.wrongThread) {
            try await database.changeNativeRoomOrganization(wrongThread, change: .rename("Wrong Thread"))
        }
        var truncatedID = room
        truncatedID.id += "\0tail"
        await #expect(throws: NativeRoomOrganizationError.unavailable) {
            try await database.changeNativeRoomOrganization(truncatedID, change: .rename("Wrong ID"))
        }
        var dm = room
        dm.dm = true
        await #expect(throws: NativeRoomOrganizationError.unavailable) {
            try await database.changeNativeRoomOrganization(dm, change: .rename("DM"))
        }
        let legacy = makeRoom(id: "imported-room", threadId: "imported-thread")
        let payload = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        try await database.upsertRoom(.init(
            id: legacy.id, name: legacy.name, threadId: legacy.threadId, createdAt: legacy.createdAt, rawJSON: payload
        ))
        await #expect(throws: NativeRoomOrganizationError.unavailable) {
            try await database.changeNativeRoomOrganization(legacy, change: .section("Imported"))
        }
        let canceled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await database.changeNativeRoomOrganization(room, change: .rename("Canceled"))
        }
        await #expect(throws: CancellationError.self) { try await canceled.value }
        #expect(try await database.loadNativeRoom(id: room.id)?.name == room.name)
        #expect(try await database.loadNativeRoom(id: room.id)?.section == nil)
        #expect(try await database.loadNativeRoom(id: foreign.id)?.name == foreign.name)
        #expect(try await database.loadRoom(id: legacy.id) == legacy)
    }

    @Test("Room organization detects a change to the original field’s UTF-8 bytes")
    func nativeRoomOrganizationOriginalBytes() async throws {
        let database = try DatabaseService()
        var room = makeRoom()
        room.name = "Caf\u{E9}"
        try await database.insertNativeRoom(room)
        let decomposed = "Cafe\u{301}"
        try await database.changeNativeRoomOrganization(room, change: .rename(decomposed))
        let saved = try #require(try await database.loadNativeRoom(id: room.id))
        #expect(saved.name.utf8.elementsEqual(decomposed.utf8))
        await #expect(throws: NativeRoomOrganizationError.nameChanged) {
            try await database.changeNativeRoomOrganization(room, change: .rename("Stale Name"))
        }
    }

    @Test("Room membership changes preserve unrelated settings and transcript across reopen")
    func nativeRoomMembershipPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("room-members.sqlite").path
        let database = try DatabaseService(path: path)
        let room = makeRoom()
        let bots = try [makeBot(id: "bot-a"), makeBot(id: "bot-b"), makeBot(id: "bot-c")]
        try await seed(bots, in: database)
        try await database.insertNativeRoom(room)
        let original = try #require(try await database.loadNativeRoom(id: room.id))
        let message = try await database.saveNativeRoomMessage(userMessage(threadId: room.threadId), roomId: room.id)
        try await database.setNativeRoomMessagePin(
            roomId: room.id, threadId: room.threadId, pinnedMessageId: message.id, expectedPinnedMessageId: nil
        )

        var raw: OpaquePointer?
        try #require(sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(raw) }
        try #require(sqlite3_exec(raw, """
        UPDATE native_rooms SET settings_json = json_set(settings_json, '$.futureRoomSetting', 'retained')
        WHERE id = 'room-a';
        """, nil, nil, nil) == SQLITE_OK)

        let changes = await database.nativeRoomSettingsChanges()
        var events = changes.makeAsyncIterator()
        try await database.changeNativeRoomMembers(original, members: [bots[1], bots[2]])
        let changed = try #require(try await database.loadNativeRoom(id: room.id))
        let event = try #require(await events.next())
        #expect(event == changed)
        #expect(changed.memberIds == ["bot-b", "bot-c"])
        #expect(changed.name == room.name)
        #expect(changed.defaultResponder == room.defaultResponder)
        #expect(changed.bulletin == room.bulletin)
        #expect(changed.cwd == room.cwd)
        #expect(changed.pinnedMessageId == message.id)
        #expect(try await database.loadAllMessages(forThread: room.threadId) == [message])

        let reopened = try DatabaseService(path: path)
        let stored = try #require(try await reopened.loadNativeRoom(id: room.id))
        #expect(stored == changed)
        #expect(try await reopened.loadAllMessages(forThread: room.threadId) == [message])
        var row: OpaquePointer?
        try #require(sqlite3_prepare_v2(raw,
            "SELECT json_extract(settings_json, '$.futureRoomSetting') FROM native_rooms WHERE id = 'room-a';",
            -1, &row, nil) == SQLITE_OK)
        defer { sqlite3_finalize(row) }
        try #require(sqlite3_step(row) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(row, 0)) == "retained")
    }

    @Test("Replacing the lead and bulletin commits with membership and preserves exact bytes")
    func roomLeadAndBulletinShareTheEdit() async throws {
        let database = try DatabaseService()
        let room = makeRoom()
        let bots = try [makeBot(id: "bot-a"), makeBot(id: "bot-b"), makeBot(id: "bot-c")]
        try await seed(bots, in: database)
        try await database.insertNativeRoom(room)
        let original = try #require(try await database.loadNativeRoom(id: room.id))
        let replacement = GroupResponder(kind: "member", botId: "bot-c")
        let updated = [bots[0], bots[2]]
        for invalid in [String(repeating: "🙂", count: 6_001), "bad\0bulletin"] {
            await #expect(throws: NativeRoomOrganizationError.invalidBulletin) {
                try await database.changeNativeRoomMembers(original, members: updated, responder: replacement, bulletin: invalid)
            }
        }
        for invalid in [GroupResponder(kind: "member", botId: "bot-b"),
                        GroupResponder(kind: "everyone", botId: "bot-b"), GroupResponder(kind: "unknown")] {
            await #expect(throws: NativeRoomOrganizationError.invalidLead) {
                try await database.changeNativeRoomMembers(original, members: updated, responder: invalid)
            }
        }
        #expect(try await database.loadNativeRoom(id: room.id) == original)
        let brief = "  Review cafe\u{301}.\nDiscuss next steps.\n"
        try await database.changeNativeRoomMembers(original, members: updated, responder: replacement, bulletin: brief)
        let saved = try #require(try await database.loadNativeRoom(id: room.id))
        #expect(saved.defaultResponder == replacement)
        #expect(saved.memberIds == ["bot-a", "bot-c"])
        #expect(saved.bulletin.utf8.elementsEqual(brief.utf8))
        var stale = saved
        stale.bulletin = brief.precomposedStringWithCanonicalMapping
        await #expect(throws: NativeRoomOrganizationError.membershipChanged) {
            try await database.changeNativeRoomMembers(stale, members: updated, bulletin: "Different note")
        }
        try await database.changeNativeRoomMembers(saved, members: updated, responder: .init(kind: "mentions"), bulletin: "")
        let cleared = try #require(try await database.loadNativeRoom(id: room.id))
        #expect(cleared.defaultResponder == GroupResponder(kind: "mentions"))
        #expect(cleared.bulletin.isEmpty)
    }

    @Test("Room membership changes reject stale rosters and a changed first member")
    func nativeRoomMembershipStaleRoster() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("room-members.sqlite").path
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let first = try DatabaseService(path: path)
        let second = try DatabaseService(path: path)
        let room = makeRoom()
        let bots = try [makeBot(id: "bot-a"), makeBot(id: "bot-b"), makeBot(id: "bot-c")]
        try await seed(bots, in: first)
        try await first.insertNativeRoom(room)
        let original = try #require(try await first.loadNativeRoom(id: room.id))
        try await second.changeNativeRoomMembers(original, members: [bots[1], bots[2]])
        let concurrent = try #require(try await second.loadNativeRoom(id: room.id))

        await #expect(throws: (any Error).self) {
            try await first.changeNativeRoomMembers(original, members: [bots[1], bots[0]])
        }
        await #expect(throws: (any Error).self) {
            try await first.changeNativeRoomMembers(concurrent, members: [bots[2], bots[1]])
        }
        #expect(try await first.loadNativeRoom(id: room.id) == concurrent)
        #expect(try await second.loadNativeRoom(id: room.id) == concurrent)
    }

    @Test("Room membership changes reject invalid candidates and byte-mismatched rooms without writes")
    func nativeRoomMembershipAdmission() async throws {
        let database = try DatabaseService()
        let room = makeRoom()
        let bots = try [
            makeBot(id: "bot-a"), makeBot(id: "bot-b"), makeBot(id: "bot-c"),
            makeBot(id: "bot-hidden", hidden: true), makeBot(id: "bot-off", off: true),
            makeBot(id: "bot-foreign"),
        ]
        try await seed(bots, in: database)
        try await database.upsertThread(.init(id: bots[5].threadId, title: "Other", botId: "other"))
        try await database.insertNativeRoom(room)
        let original = try #require(try await database.loadNativeRoom(id: room.id))
        var emptyIdentifier = bots[2]
        emptyIdentifier.id = ""
        var foreignThread = bots[2]
        foreignThread.threadId = "main-foreign"
        var staleCreatedAt = bots[2]
        staleCreatedAt.createdAt += 1

        let invalidSets: [[Bot]] = [
            [bots[0], bots[2]],
            [bots[1], bots[1]],
            [],
            [bots[1], emptyIdentifier],
            [bots[1], bots[3]],
            [bots[1], bots[4]],
            [bots[1], bots[5]],
            [bots[1], foreignThread],
            [bots[1], staleCreatedAt],
        ]
        for members in invalidSets {
            await #expect(throws: (any Error).self) {
                try await database.changeNativeRoomMembers(original, members: members)
            }
            #expect(try await database.loadNativeRoom(id: room.id) == original)
        }

        var changedID = original
        changedID.id = "room-a\0tail"
        var changedThread = original
        changedThread.threadId = "room-thread\0tail"
        var changedCreatedAt = original
        changedCreatedAt.createdAt += 1
        var reorderedMembers = original
        reorderedMembers.memberIds.reverse()
        var changedMemberBytes = original
        changedMemberBytes.memberIds = ["bot-b", "bot-a\0tail"]
        var changedResponder = original
        changedResponder.defaultResponder = GroupResponder(kind: "member", botId: "bot-a")
        for stale in [changedID, changedThread, changedCreatedAt, reorderedMembers, changedMemberBytes, changedResponder] {
            await #expect(throws: (any Error).self) {
                try await database.changeNativeRoomMembers(stale, members: [bots[1], bots[2]])
            }
            #expect(try await database.loadNativeRoom(id: room.id) == original)
        }
    }

    private func makeRoom(id: String = "room-a", threadId: String = "room-thread") -> Room {
        Room(
            id: id, threadId: threadId, name: "Launch Room", memberIds: ["bot-b", "bot-a"],
            defaultResponder: GroupResponder(kind: "member", botId: "bot-b"), bulletin: "Coordinate the launch.",
            unread: false, createdAt: 1_700_000_000_125, cwd: "/fixture/project"
        )
    }

    private func makeBot(
        id: String, threadId: String? = nil, createdAt: Double = 1, hidden: Bool = false, off: Bool = false
    ) throws -> Bot {
        Bot(
            id: id, threadId: threadId ?? "main-\(id)", name: id, title: "Fixture", description: "",
            notifications: false, color: "blue", unread: false,
            modelSelection: ModelSelection(instanceId: "fixture", model: "fixture"),
            createdAt: createdAt, hidden: hidden, off: off
        )
    }

    private func seed(_ bots: [Bot], in database: DatabaseService) async throws {
        for bot in bots {
            let rawJSON = String(decoding: try JSONEncoder().encode(bot), as: UTF8.self)
            try await database.upsertBot(StoredBotRecord(
                id: bot.id, name: bot.name, threadId: bot.threadId, createdAt: bot.createdAt, rawJSON: rawJSON
            ))
            try await database.upsertThread(ThreadRecord(
                id: bot.threadId, title: bot.name, botId: bot.id,
                createdAt: bot.createdAt, updatedAt: bot.createdAt
            ))
        }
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
