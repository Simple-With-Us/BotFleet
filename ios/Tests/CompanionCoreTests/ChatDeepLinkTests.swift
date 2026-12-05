import XCTest
@testable import CompanionCore

final class ChatDeepLinkTests: XCTestCase {
    func testBuildsAndParsesABotThreadURL() throws {
        let url = try XCTUnwrap(ChatDeepLink.url(botId: "bot-1", threadId: "thread-9"))
        XCTAssertEqual(url.scheme, "botfleet-ios")
        XCTAssertEqual(url.host, "chat")
        let parsed = try XCTUnwrap(ChatDeepLink.parse(url))
        XCTAssertEqual(parsed.botId, "bot-1")
        XCTAssertEqual(parsed.threadId, "thread-9")
    }

    func testAcceptsBotIdQueryAliases() throws {
        let url = try XCTUnwrap(URL(string: "botfleet://chat?botId=b2&threadId=t2"))
        let parsed = try XCTUnwrap(ChatDeepLink.parse(url))
        XCTAssertEqual(parsed.botId, "b2")
        XCTAssertEqual(parsed.threadId, "t2")
    }

    func testAcceptsLegacySchemeAndParsesPrimaryScheme() throws {
        let legacy = try XCTUnwrap(URL(string: "botfleet://chat?bot=b3&thread=t3"))
        let legacyParsed = try XCTUnwrap(ChatDeepLink.parse(legacy))
        XCTAssertEqual(legacyParsed.botId, "b3")
        XCTAssertEqual(legacyParsed.threadId, "t3")

        let primary = try XCTUnwrap(URL(string: "botfleet-ios://chat?bot=b4&thread=t4"))
        let primaryParsed = try XCTUnwrap(ChatDeepLink.parse(primary))
        XCTAssertEqual(primaryParsed.botId, "b4")
        XCTAssertEqual(primaryParsed.threadId, "t4")
    }

    func testRejectsPairingURLs() throws {
        let url = try XCTUnwrap(URL(string: "botfleet://pair?address=mac.local&code=004209"))
        XCTAssertNil(ChatDeepLink.parse(url))
    }

    func testRejectsIncompleteChatURLs() throws {
        XCTAssertNil(ChatDeepLink.parse(try XCTUnwrap(URL(string: "botfleet://chat?bot=only-bot"))))
        XCTAssertNil(ChatDeepLink.parse(try XCTUnwrap(URL(string: "https://chat?bot=b&thread=t"))))
    }

    func testRecognizesAndRejectsConflictingConversationIdentifiers() throws {
        let conflict = try XCTUnwrap(URL(string: "botfleet://chat?bot=b1&botId=b2&thread=t"))
        XCTAssertTrue(ChatDeepLink.recognizes(conflict))
        XCTAssertNil(ChatDeepLink.parse(conflict))
        let matching = try XCTUnwrap(URL(string: "botfleet-ios://chat?bot=b1&botId=b1&thread=t&threadId=t"))
        XCTAssertEqual(ChatDeepLink.parse(matching)?.botId, "b1")
        XCTAssertEqual(ChatDeepLink.parse(matching)?.threadId, "t")
    }

    func testResolvesActiveAndRetainedThreadsOnlyForTheNamedBot() throws {
        var bot = try fixtureBot()
        bot.threadId = "active"
        bot.tasks = [try JSONDecoder().decode(BotTask.self, from: Data(
            #"{"threadId":"retained","title":"History","createdAt":1}"#.utf8
        ))]
        let roster = Fleet(bots: [bot], groups: [])
        XCTAssertEqual(ChatDeepLink.conversation(botId: bot.id, threadId: "active", in: roster), .bot(bot))
        XCTAssertEqual(ChatDeepLink.conversation(botId: bot.id, threadId: "retained", in: roster), .bot(bot))
        XCTAssertNil(ChatDeepLink.conversation(botId: "foreign-bot", threadId: "retained", in: roster))
        XCTAssertNil(ChatDeepLink.conversation(botId: bot.id, threadId: "gone", in: roster))
    }

    func testResolvesOnlyTheActiveRoomThreadThroughTheRoomOrOneOfItsMembers() throws {
        var room = makeRoom(threadId: "shared")
        room.tasks = [try JSONDecoder().decode(BotTask.self, from: Data(
            #"{"threadId":"retained-room","title":"Older Room thread","createdAt":1}"#.utf8
        ))]
        let roster = Fleet(bots: [], groups: [room])
        XCTAssertEqual(ChatDeepLink.conversation(botId: room.id, threadId: "shared", in: roster), .room(room))
        XCTAssertEqual(ChatDeepLink.conversation(botId: "participant", threadId: "shared", in: roster), .room(room))
        XCTAssertNil(ChatDeepLink.conversation(botId: "non-member", threadId: "shared", in: roster))
        XCTAssertNil(ChatDeepLink.conversation(botId: room.id, threadId: "retained-room", in: roster))
    }

    func testRefusesOverlappingOwnersAndIdentifiersWithDifferentBytes() throws {
        var bot = try fixtureBot()
        bot.threadId = "shared"
        let room = makeRoom(threadId: "shared")
        XCTAssertNil(ChatDeepLink.conversation(
            botId: bot.id, threadId: "shared", in: Fleet(bots: [bot], groups: [room])
        ))
        bot.threadId = "caf\u{00E9}"
        XCTAssertNil(ChatDeepLink.conversation(
            botId: bot.id, threadId: "cafe\u{0301}", in: Fleet(bots: [bot], groups: [])
        ))
        XCTAssertNil(ChatDeepLink.conversation(
            botId: bot.id, threadId: bot.threadId, in: Fleet(bots: [bot, bot], groups: [])
        ))
    }

    func testDecodesTaskLastActivity() throws {
        let data = Data(#"{"threadId":"t","title":"Work","createdAt":1,"lastActivity":99}"#.utf8)
        let task = try JSONDecoder().decode(BotTask.self, from: data)
        XCTAssertEqual(task.lastActivity, 99)
        let legacy = Data(#"{"threadId":"t","title":"Work","createdAt":1}"#.utf8)
        let old = try JSONDecoder().decode(BotTask.self, from: legacy)
        XCTAssertNil(old.lastActivity)
    }

    private func fixtureBot() throws -> Bot {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures"))
        let fleet = try JSONDecoder().decode(Fleet.self, from: Data(contentsOf: url))
        return try XCTUnwrap(fleet.bots.first)
    }

    private func makeRoom(threadId: String) -> Room {
        Room(
            id: "room", threadId: threadId, name: "Room", memberIds: ["participant"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1
        )
    }
}
