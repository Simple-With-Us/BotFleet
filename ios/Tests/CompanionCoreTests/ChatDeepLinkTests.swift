import XCTest
@testable import CompanionCore

final class ChatDeepLinkTests: XCTestCase {
    func testBuildsAndParsesABotThreadURL() throws {
        let url = try XCTUnwrap(ChatDeepLink.url(botId: "bot-1", threadId: "thread-9"))
        XCTAssertEqual(url.scheme, "botfleet-ios")
        XCTAssertEqual(url.host, "chat")
        XCTAssertFalse(ChatDeepLink.isActivityApproval(url))
        XCTAssertNil(ChatDeepLink.parseActivityApproval(url))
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

    func testActivityApprovalKeepsTheOriginalLocalPairingAndRequest() throws {
        let url = try XCTUnwrap(URL(string:
            "botfleet://activity-approval?bot=bot-1&thread=thread-9&pairing=local%3Asaved-1&request=ask%3A1&kind=approval"
        ))
        XCTAssertTrue(ChatDeepLink.isActivityApproval(url))
        XCTAssertNil(ChatDeepLink.parse(url))
        let target = try XCTUnwrap(ChatDeepLink.parseActivityApproval(url))
        XCTAssertEqual(target.botId, "bot-1")
        XCTAssertEqual(target.threadId, "thread-9")
        XCTAssertEqual(target.requestId, "ask:1")
        XCTAssertEqual(target.approvalPairing, .local("saved-1"))
        let verdict = try XCTUnwrap(target.approvalTarget(approve: true))
        XCTAssertFalse(verdict.matchesPairing(savedConnectionID: "different-active-pairing"))
    }

    func testActivityQuestionOpensOnlyViaTheRecipientDeviceStamp() throws {
        let url = try XCTUnwrap(URL(string:
            "botfleet-ios://activity-approval?bot=bot-1&thread=thread-9&pairing=device-2&request=ask-1&kind=question"
        ))
        let target = try XCTUnwrap(ChatDeepLink.parseActivityApproval(url))
        XCTAssertEqual(target.approvalPairing, .remote("device-2"))
        XCTAssertEqual(target.kind, "question")
        XCTAssertNil(target.approvalTarget(approve: true))
    }

    func testMalformedActivityApprovalCannotDowngradeToAChatURL() throws {
        let route = "botfleet://activity-approval"
        let base = "bot=bot-1&thread=thread-9&request=ask-1&kind=approval"
        for raw in [
            "\(route)?\(base)",
            "\(route)?\(base)&pairing=",
            "\(route)?\(base)&pairing=local%3A",
            "\(route)?\(base)&pairing=local%3Asaved%2Fother",
            "\(route)?\(base)&pairing=device%20",
            "\(route)?\(base)&pairing=device-2&pairing=device-3",
            "\(route)?bot=bot-1&thread=thread-9&pairing=device-2&kind=approval",
            "\(route)?bot=bot-1&thread=thread-9&pairing=device-2&request=ask%00&kind=approval",
            "\(route)?bot=bot-1&thread=thread-9&pairing=device-2&request=&kind=approval",
            "\(route)?bot=bot-1&thread=thread%2Fwrong&pairing=device-2&request=ask-1&kind=approval",
            "\(route)?\(base)&pairing=device-2#other",
            "\(route)/different?\(base)&pairing=device-2",
            "botfleet://someone@activity-approval?\(base)&pairing=device-2"
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(ChatDeepLink.isActivityApproval(url))
            XCTAssertNil(ChatDeepLink.parseActivityApproval(url), raw)
            XCTAssertNil(ChatDeepLink.parse(url), raw)
        }
    }

    func testDecodesTaskLastActivity() throws {
        let data = Data(#"{"threadId":"t","title":"Work","createdAt":1,"lastActivity":99}"#.utf8)
        let task = try JSONDecoder().decode(BotTask.self, from: data)
        XCTAssertEqual(task.lastActivity, 99)
        let legacy = Data(#"{"threadId":"t","title":"Work","createdAt":1}"#.utf8)
        let old = try JSONDecoder().decode(BotTask.self, from: legacy)
        XCTAssertNil(old.lastActivity)
    }
}
