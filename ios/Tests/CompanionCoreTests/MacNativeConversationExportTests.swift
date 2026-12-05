// The conversations file the Mac saves from its own store (BF-2730).
#if os(macOS)
import XCTest
@testable import CompanionCore

final class MacNativeConversationExportTests: XCTestCase {
    private func task(_ id: String, title: String, createdAt: Double) throws -> BotTask {
        let json = #"{"threadId":"\#(id)","title":"\#(title)","createdAt":\#(createdAt)}"#
        return try JSONDecoder().decode(BotTask.self, from: Data(json.utf8))
    }

    /// A store with one bot, two conversations and a branched transcript.
    private func store(persistTasks: Bool = true, additionalTasks: [BotTask] = []) async throws -> DatabaseService {
        let database = try DatabaseService(path: ":memory:")
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var bot = try JSONDecoder().decode(Fleet.self, from: try Data(contentsOf: url)).bots[0]
        bot.id = "bot-1"
        bot.name = "Night Shift"
        bot.threadId = "thread-1"
        bot.createdAt = 100_000
        // The harness stores tasks newest first and exports that exact array
        // order. The native file must not reorder them by SQLite timestamps.
        bot.tasks = persistTasks ? additionalTasks + [
            try task("thread-2", title: "Release night", createdAt: 200_000),
            try task("thread-1", title: "Night Shift", createdAt: 100_000),
        ] : nil
        let botJSON = String(decoding: try JSONEncoder().encode(bot), as: UTF8.self)
        try await database.upsertBot(StoredBotRecord(
            id: bot.id, name: bot.name, threadId: bot.threadId, createdAt: bot.createdAt, rawJSON: botJSON
        ))
        try await database.upsertThread(ThreadRecord(
            id: "thread-1", title: "Night Shift", botId: "bot-1", createdAt: 100, updatedAt: 400
        ))
        let createdThread = try await database.insertThreadForExistingBot(ThreadRecord(
            id: "thread-2", title: "New Thread", botId: "bot-1", createdAt: 195, updatedAt: 300
        ))
        XCTAssertTrue(createdThread)
        // The first conversation: a question, an answer, and a branch off the
        // question that the conversation did not end on.
        try await database.insertMessage(MessageRecord(
            id: "m1", threadId: "thread-1", role: "user", kind: "text", content: "Ship it?", createdAt: 110
        ))
        try await database.insertMessage(MessageRecord(
            id: "m2", threadId: "thread-1", role: "assistant", kind: "text", content: "Not yet", createdAt: 120,
            metadataJSON: #"{"parentId":"m1","card":{"kind":"notice"}}"#
        ))
        try await database.insertMessage(MessageRecord(
            id: "m3", threadId: "thread-1", role: "assistant", kind: "text", content: "Shipped", createdAt: 130,
            activeLeafId: "m3", metadataJSON: #"{"parentId":"m1"}"#
        ))
        // The second conversation: two messages written in the same
        // millisecond, which a page on the timestamp would lose one of.
        try await database.insertMessage(MessageRecord(
            id: "m4", threadId: "thread-2", role: "user", kind: "text", content: "One", createdAt: 200
        ))
        try await database.insertMessage(MessageRecord(
            id: "m5", threadId: "thread-2", role: "assistant", kind: "text", content: "Two", createdAt: 200
        ))
        return database
    }

    private func file(_ database: DatabaseService) async throws -> [String: Any] {
        let export = try await MacNativeConversationExport.conversations(database: database)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: export.file) as? [String: Any])
    }

    // MARK: - The file

    func testTheFileHasTheHarnesssOwnShapeAndBotTaskOrder() async throws {
        let answer = try await file(store())
        XCTAssertEqual(answer["botCount"] as? Int, 1)
        XCTAssertEqual(answer["channelCount"] as? Int, 0)
        XCTAssertEqual(answer["conversationCount"] as? Int, 2)
        XCTAssertNotNil(answer["exportedAt"] as? String)
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        XCTAssertEqual(conversations.count, 2)
        let owner = conversations.first?["owner"] as? [String: Any]
        XCTAssertEqual(owner?["kind"] as? String, "bot")
        XCTAssertEqual(owner?["id"] as? String, "bot-1")
        XCTAssertEqual(owner?["name"] as? String, "Night Shift")
        // The harness exports the bot's tasks in their stored array order.
        XCTAssertEqual(conversations.first?["threadId"] as? String, "thread-2")
        XCTAssertEqual(conversations.first?["title"] as? String, "Release night")
        XCTAssertEqual(conversations.first?["createdAt"] as? Double, 200_000)
        XCTAssertEqual(conversations.last?["threadId"] as? String, "thread-1")
        XCTAssertEqual(conversations.last?["title"] as? String, "Night Shift")
        XCTAssertEqual(conversations.last?["createdAt"] as? Double, 100_000)
        XCTAssertEqual(conversations.last?["messageCount"] as? Int, 3)
    }

    func testNativeExportIncludesMainAndSQLiteOnlyConversationWhenSavedBotHasNoTasks() async throws {
        let answer = try await file(store(persistTasks: false))
        XCTAssertEqual(answer["botCount"] as? Int, 1)
        XCTAssertEqual(answer["conversationCount"] as? Int, 2)
        let conversations = try XCTUnwrap(answer["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.map { $0["threadId"] as? String }, ["thread-1", "thread-2"])
        XCTAssertEqual(conversations.map { $0["title"] as? String }, ["Night Shift", "New Thread"])
        XCTAssertEqual(conversations.map { $0["createdAt"] as? Double }, [100_000, 195_000])
        let secondary = try XCTUnwrap(conversations.last?["messages"] as? [[String: Any]])
        XCTAssertEqual(secondary.map { $0["text"] as? String }, ["One", "Two"])
        XCTAssertEqual(secondary.map { $0["at"] as? Double }, [200_000, 200_000])
    }

    func testNativeExportIncludesOnlyCorroboratedLegacyMainWithoutThreadRow() async throws {
        let database = try await store(persistTasks: false)
        let storedBots = try await database.loadBots()
        let fixture = try XCTUnwrap(storedBots.first)
        let template = try JSONDecoder().decode(Bot.self, from: Data(fixture.rawJSON.utf8))
        for (id, jsonThread, storedThread) in [
            ("bot-legacy", "legacy-main", "legacy-main"),
            ("bot-mismatch", "unverified-main", "another-main"),
            ("bot-foreign", "thread-1", "thread-1"),
            ("bot-room", "room-owned", "room-owned"),
        ] {
            var bot = template
            bot.id = id
            bot.name = id
            bot.threadId = jsonThread
            try await database.upsertBot(StoredBotRecord(
                id: id, name: bot.name, threadId: storedThread, createdAt: bot.createdAt,
                rawJSON: String(decoding: try JSONEncoder().encode(bot), as: UTF8.self)
            ))
        }
        try await database.upsertThread(ThreadRecord(id: "room-owned", title: "Not owned by a bot"))
        try await database.insertMessage(MessageRecord(
            id: "room-private", threadId: "room-owned", role: "user", content: "Another transcript", createdAt: 10
        ))

        let answer = try await file(database)
        let conversations = try XCTUnwrap(answer["conversations"] as? [[String: Any]])
        XCTAssertEqual(answer["botCount"] as? Int, 5)
        XCTAssertEqual(conversations.count, 3)
        let legacy = try XCTUnwrap(conversations.first { $0["threadId"] as? String == "legacy-main" })
        XCTAssertEqual(legacy["owner"] as? [String: String], ["kind": "bot", "id": "bot-legacy", "name": "bot-legacy"])
        XCTAssertEqual(legacy["messageCount"] as? Int, 0)
        XCTAssertEqual((legacy["messages"] as? [[String: Any]])?.count, 0)
        let owned = conversations.filter { $0["threadId"] as? String == "thread-1" }
        XCTAssertEqual(owned.count, 1)
        XCTAssertEqual((owned.first?["owner"] as? [String: String])?["id"], "bot-1")
        let stillMissing = try await database.loadThread(id: "legacy-main")
        XCTAssertNil(stillMissing)
    }

    func testNativeExportExcludesStaleForeignAndSchedulerThreads() async throws {
        let excluded = ["stale", "foreign", "routine:nightly", "webhook:incoming"]
        let database = try await store(additionalTasks: excluded.map {
            try task($0, title: "Excluded", createdAt: 300_000)
        })
        for id in excluded.dropFirst() {
            try await database.upsertThread(ThreadRecord(
                id: id, title: "Excluded", botId: id == "foreign" ? "unregistered" : "bot-1"
            ))
        }

        // A live bot with a stale main reference counts toward the roster
        // but cannot claim the transcript of an unregistered owner.
        let records = try await database.loadBots()
        let fixture = try XCTUnwrap(records.first)
        var foreignBot = try JSONDecoder().decode(Bot.self, from: Data(fixture.rawJSON.utf8))
        foreignBot.id = "bot-with-foreign-main"
        foreignBot.threadId = "foreign"
        foreignBot.tasks = nil
        let foreignJSON = String(decoding: try JSONEncoder().encode(foreignBot), as: UTF8.self)
        try await database.upsertBot(StoredBotRecord(
            id: foreignBot.id, name: foreignBot.name, threadId: foreignBot.threadId,
            createdAt: foreignBot.createdAt, rawJSON: foreignJSON
        ))

        let answer = try await file(database)
        XCTAssertEqual(answer["botCount"] as? Int, 2)
        XCTAssertEqual(answer["conversationCount"] as? Int, 2)
        let conversations = try XCTUnwrap(answer["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.map { $0["threadId"] as? String }, ["thread-2", "thread-1"])
        XCTAssertEqual(conversations.map { $0["title"] as? String }, ["Release night", "Night Shift"])
        XCTAssertEqual(conversations.map { $0["createdAt"] as? Double }, [200_000, 100_000])
    }

    func testBotsAreNewestFirstLikeTheHarnessRoster() {
        let answer = MacNativeConversationExport.file(
            bots: [
                MacNativeConversationExport.BotRecord(
                    id: "older", name: "Older", threadId: "old-thread", createdAtMilliseconds: 10_000, tasks: []
                ),
                MacNativeConversationExport.BotRecord(
                    id: "newer", name: "Newer", threadId: "new-thread", createdAtMilliseconds: 20_000, tasks: []
                ),
            ],
            messagesByThread: [:]
        )
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        let owners = conversations.compactMap { $0["owner"] as? [String: Any] }
        XCTAssertEqual(owners.map { $0["id"] as? String }, ["newer", "older"])
    }

    func testEveryMessageIsInTheFileWithItsOwnText() async throws {
        let answer = try await file(store())
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        let messages = conversations.last?["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages.map { $0["id"] as? String }, ["m1", "m2", "m3"])
        XCTAssertEqual(messages.map { $0["text"] as? String }, ["Ship it?", "Not yet", "Shipped"])
        XCTAssertEqual(messages.map { $0["at"] as? Double }, [110_000, 120_000, 130_000])
        XCTAssertEqual((messages[1]["card"] as? [String: Any])?["kind"] as? String, "notice")
    }

    func testOnlyTheBranchTheConversationEndedOnIsOnTheActivePath() async throws {
        let answer = try await file(store())
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        let messages = conversations.last?["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.map { $0["onActivePath"] as? Bool }, [true, false, true])
    }

    func testPreviouslyImportedActivityUsesItsTypedFieldsAndParentInExport() throws {
        let root = MessageRecord(
            id: "root", threadId: "t", role: "user", content: "Check the fixture?", createdAt: 1_700_000_001
        )
        let activity = MessageRecord(
            id: "tool", threadId: "t", role: "bot", kind: "activity",
            content: #"{"id":"tool","at":1700000002000,"role":"bot","kind":"activity","parentId":"root","tool":{"name":"read_file","detail":"Read fixture.txt","turnId":"fixture-turn"},"futureField":{"key":"value"}}"#,
            createdAt: 1_700_000_002, activeLeafId: "tool"
        )
        let alternative = MessageRecord(
            id: "branch", threadId: "t", role: "bot", content: "Alternate reply", createdAt: 1_700_000_003,
            metadataJSON: #"{"parentId":"root"}"#
        )
        let exported = MacNativeConversationExport.messages([root, activity, alternative])
        XCTAssertEqual(exported.map(\.text), ["Check the fixture?", "", "Alternate reply"])
        XCTAssertEqual(exported.map(\.onActivePath), [true, true, false])
        let event = try XCTUnwrap(exported.first { $0.id == "tool" })
        XCTAssertEqual(event.kind, "activity")
        XCTAssertEqual(event.role, "bot")
        XCTAssertEqual(event.json["parentId"] as? String, "root")
        XCTAssertEqual((event.json["tool"] as? [String: Any])?["turnId"] as? String, "fixture-turn")
        XCTAssertEqual((event.json["futureField"] as? [String: Any])?["key"] as? String, "value")
    }

    func testTwoMessagesWrittenInTheSameMillisecondAreBothKept() async throws {
        let database = try await store()
        let messages = try await database.loadAllMessages(forThread: "thread-2")
        XCTAssertEqual(messages.map(\.id), ["m4", "m5"])
    }

    // MARK: - The rules

    func testABotWithNoTasksStillHasItsMainConversation() {
        let answer = MacNativeConversationExport.file(
            bots: [MacNativeConversationExport.BotRecord(
                id: "b", name: "Solo", threadId: "t", createdAtMilliseconds: 5_000, tasks: []
            )],
            messagesByThread: [:]
        )
        XCTAssertEqual(answer["conversationCount"] as? Int, 1)
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        XCTAssertEqual(conversations.first?["threadId"] as? String, "t")
        XCTAssertEqual(conversations.first?["title"] as? String, "Solo")
        XCTAssertEqual(conversations.first?["createdAt"] as? Double, 5_000)
    }

    func testRoutineThreadIDsAreRecognizedForSkippingDatabaseReads() {
        XCTAssertTrue(MacNativeConversationExport.isRoutineThread("routine:nightly"))
        XCTAssertTrue(MacNativeConversationExport.isRoutineThread("webhook:incoming"))
        XCTAssertFalse(MacNativeConversationExport.isRoutineThread("thread-regular"))
    }

    func testLooseOrphanThreadsAreNotExportedBecauseTheHarnessUsesLiveBotTasks() {
        let answer = MacNativeConversationExport.file(
            bots: [MacNativeConversationExport.BotRecord(
                id: "live", name: "Live", threadId: "main", createdAtMilliseconds: 5_000, tasks: []
            )],
            messagesByThread: [
                "main": [],
                "deleted-bot-thread": [MessageRecord(
                    id: "orphan", threadId: "deleted-bot-thread", role: "user", kind: "text", content: "lost", createdAt: 6
                )],
            ]
        )
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        XCTAssertEqual(conversations.map { $0["threadId"] as? String }, ["main"])
        XCTAssertEqual(conversations.first?["owner"] as? [String: String], ["kind": "bot", "id": "live", "name": "Live"])
    }

    func testAnEmptyRoomRosterHasNoChannelOwners() async throws {
        let answer = try await file(store())
        XCTAssertEqual(answer["channelCount"] as? Int, 0)
        let conversations = answer["conversations"] as? [[String: Any]] ?? []
        XCTAssertTrue(conversations.allSatisfy { ($0["owner"] as? [String: Any])?["kind"] as? String == "bot" })
    }

    func testTheExportIncludesNativeRoomsWithTheirFullAttributedTranscripts() async throws {
        let database = try await store()
        var room = Room(
            id: "room-a", threadId: "room-main", name: "Dispatch", memberIds: ["bot-1"],
            defaultResponder: GroupResponder(kind: "member", botId: "bot-1"), bulletin: "Watch the queue.",
            unread: false, createdAt: 400_125
        )
        try await database.insertNativeRoom(room)
        try await database.saveNativeRoomMessage(
            MessageRecord(id: "room-user", threadId: room.threadId, role: "user", content: "Queue size?", createdAt: 403),
            roomId: room.id
        )
        try await database.saveNativeRoomMessage(MessageRecord(
            id: "room-bot", threadId: room.threadId, role: "assistant", content: "Two jobs.", createdAt: 404.25,
            model: "fixture-model", metadataJSON: ##"{"from":{"botId":"bot-1","name":"Night Shift","color":"#123456"}}"##
        ), roomId: room.id)
        room.id = "room-empty"
        room.threadId = "room-empty-thread"
        room.name = "Next Shift"
        room.createdAt = 405_000
        try await database.insertNativeRoom(room)

        let answer = try await file(database)
        XCTAssertEqual(answer["botCount"] as? Int, 1)
        XCTAssertEqual(answer["channelCount"] as? Int, 2)
        XCTAssertEqual(answer["conversationCount"] as? Int, 4)
        let conversations = try XCTUnwrap(answer["conversations"] as? [[String: Any]])
        XCTAssertEqual(conversations.map { $0["threadId"] as? String }, [
            "thread-2", "thread-1", "room-empty-thread", "room-main",
        ])
        XCTAssertEqual(conversations[2]["messageCount"] as? Int, 0)
        let channel = conversations[3]
        XCTAssertEqual(channel["owner"] as? [String: String], [
            "kind": "channel", "id": "room-a", "name": "Dispatch",
        ])
        XCTAssertEqual(channel["title"] as? String, "Dispatch")
        XCTAssertEqual(channel["createdAt"] as? Double, 400_125)
        XCTAssertEqual(channel["messageCount"] as? Int, 2)
        let messages = try XCTUnwrap(channel["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["text"] as? String }, ["Queue size?", "Two jobs."])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "bot"])
        XCTAssertEqual(messages.map { $0["at"] as? Double }, [403_000, 404_250])
        XCTAssertEqual(messages.map { $0["onActivePath"] as? Bool }, [true, true])
        XCTAssertTrue(messages[0]["parentId"] is NSNull)
        XCTAssertEqual(messages[1]["parentId"] as? String, "room-user")
        XCTAssertEqual(messages[1]["from"] as? [String: String], [
            "botId": "bot-1", "name": "Night Shift", "color": "#123456",
        ])
        XCTAssertEqual(messages[1]["model"] as? String, "fixture-model")
    }

    func testTheNewestMessageIsTheActiveOneWhenTheStoreMarksNoLeaf() {
        let records = [
            MessageRecord(id: "a", threadId: "t", role: "user", kind: "text", content: "one", createdAt: 1),
            MessageRecord(id: "b", threadId: "t", role: "bot", kind: "text", content: "two", createdAt: 2),
        ]
        let messages = MacNativeConversationExport.messages(records)
        XCTAssertEqual(messages.map(\.onActivePath), [false, true])
    }

    func testAParentChainIsWalkedFromTheLeaf() {
        let records = [
            MessageRecord(id: "a", threadId: "t", role: "user", kind: "text", content: "one", createdAt: 1),
            MessageRecord(id: "b", threadId: "t", role: "bot", kind: "text", content: "two", createdAt: 2, metadataJSON: #"{"parentId":"a"}"#),
            MessageRecord(id: "c", threadId: "t", role: "bot", kind: "text", content: "three", createdAt: 3, activeLeafId: "c", metadataJSON: #"{"parentId":"b"}"#),
        ]
        let messages = MacNativeConversationExport.messages(records)
        XCTAssertEqual(messages.map(\.onActivePath), [true, true, true])
    }

    func testACycleInTheParentsDoesNotLoop() {
        let records = [
            MessageRecord(id: "a", threadId: "t", role: "bot", kind: "text", content: "one", createdAt: 1, activeLeafId: "a", metadataJSON: #"{"parentId":"b"}"#),
            MessageRecord(id: "b", threadId: "t", role: "bot", kind: "text", content: "two", createdAt: 2, metadataJSON: #"{"parentId":"a"}"#),
        ]
        let messages = MacNativeConversationExport.messages(records)
        XCTAssertEqual(messages.map(\.onActivePath), [true, true])
    }

    func testTheStampIsWrittenToTheMillisecond() {
        let stamp = MacNativeConversationExport.iso8601(Date(timeIntervalSince1970: 1_700_000_000.123))
        XCTAssertTrue(stamp.hasPrefix("2023-11-14T"), stamp)
        XCTAssertTrue(stamp.contains("."), stamp)
    }
}
#endif
