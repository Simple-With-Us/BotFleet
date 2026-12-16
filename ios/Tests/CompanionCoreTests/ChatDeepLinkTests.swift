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
            "botfleet://activity-approval?bot=bot-1&thread=thread-9&pairing=local%3Asaved-1&request=ask%3A1&kind=approval&message=card-1"
        ))
        XCTAssertTrue(ChatDeepLink.isActivityApproval(url))
        XCTAssertNil(ChatDeepLink.parse(url))
        let link = try XCTUnwrap(ChatDeepLink.parseActivityApproval(url))
        let target = link.target
        XCTAssertEqual(link.messageID, "card-1")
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
        let link = try XCTUnwrap(ChatDeepLink.parseActivityApproval(url))
        let target = link.target
        XCTAssertNil(link.messageID)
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
            "\(route)?\(base)&pairing=device-2&message=",
            "\(route)?\(base)&pairing=device-2&message",
            "\(route)?\(base)&pairing=device-2&message=card%2Fother",
            "\(route)?\(base)&pairing=device-2&message=card-1&message=card-2",
            "\(route)?\(base)&pairing=device-2&message=\(String(repeating: "a", count: 257))",
            "\(route)?\(base)&pairing=device-2&extra=card-1",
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

    func testActivityApprovalRequiresAnExactKnownMessageAndUnambiguousLegacyRequest() throws {
        let link = try approvalLink(messageID: "card-1")
        let card = pendingCard()
        var sibling = card
        sibling.id = "card-2"
        sibling.card?.requestId = "other-ask"
        XCTAssertEqual(focus(link, messages: [card, sibling]), card.id)
        XCTAssertNil(focus(try approvalLink(messageID: sibling.id), messages: [card, sibling]))
        XCTAssertNil(focus(link, messages: [sibling]))

        let legacy = try approvalLink(messageID: nil)
        XCTAssertEqual(focus(legacy, messages: [card, sibling]), card.id)
        sibling.card?.requestId = card.card?.requestId
        XCTAssertNil(focus(legacy, messages: [card, sibling]))
        XCTAssertNil(focus(link, messages: [card, sibling]))

        var settled = card
        settled.card?.answered = "Deny"
        XCTAssertNil(focus(link, messages: [settled]))
    }

    func testActivityApprovalOnlyFocusesTheResolvedActiveBranch() throws {
        let link = try approvalLink(messageID: "card-1")
        let card = pendingCard()
        var leaf = Message(id: "leaf", role: .user, kind: .text, at: 2)
        leaf.parentId = card.id
        let sibling = Message(id: "sibling", role: .user, kind: .text, at: 3)
        let rows = [card, leaf, sibling]
        XCTAssertEqual(focus(link, messages: rows, transcript: .activeBranch(leafID: leaf.id)), card.id)
        XCTAssertNil(focus(link, messages: rows, transcript: .activeBranch(leafID: nil)))
        XCTAssertNil(focus(link, messages: rows, transcript: .activeBranch(leafID: "missing")))
        XCTAssertNil(focus(link, messages: rows, transcript: .activeBranch(leafID: sibling.id)))
        XCTAssertNil(focus(link, messages: rows + [leaf], transcript: .activeBranch(leafID: leaf.id)))

        leaf.parentId = "missing-parent"
        XCTAssertNil(focus(link, messages: [card, leaf], transcript: .activeBranch(leafID: leaf.id)))
        leaf.parentId = leaf.id
        XCTAssertNil(focus(link, messages: [card, leaf], transcript: .activeBranch(leafID: leaf.id)))
    }

    func testActivityApprovalInARoomRequiresTheExactSenderAndCardKind() throws {
        let link = try approvalLink(messageID: "card-1")
        var card = pendingCard()
        XCTAssertNil(focus(link, messages: [card], requiresSender: true))
        card.from = Sender(botId: "bot-2", name: "Another Bot", color: "gray")
        XCTAssertNil(focus(link, messages: [card], requiresSender: true))
        card.from = Sender(botId: "bot-1", name: "Fixture Bot", color: "gray")
        XCTAssertEqual(focus(link, messages: [card], requiresSender: true), card.id)
        card.card?.tool = nil
        XCTAssertNil(focus(link, messages: [card], requiresSender: true))
    }

    private func approvalLink(messageID: String?) throws -> ChatDeepLink.ActivityApproval {
        let route = "botfleet://activity-approval?bot=bot-1&thread=thread-9&pairing=device-2&request=ask-1&kind=approval"
        let url = try XCTUnwrap(URL(string: route + (messageID.map { "&message=\($0)" } ?? "")))
        return try XCTUnwrap(ChatDeepLink.parseActivityApproval(url))
    }

    private func pendingCard() -> Message {
        var message = Message(id: "card-1", role: .bot, kind: .options, at: 1)
        message.card = OptionCard(
            title: "Approval", subtitle: "Fixture request", options: ["Allow once", "Deny"],
            answered: nil, dismissed: nil, requestId: "ask-1", tool: "fixture", held: nil, allowKey: nil
        )
        return message
    }

    private func focus(
        _ link: ChatDeepLink.ActivityApproval, messages: [Message],
        transcript: ChatDeepLink.ApprovalTranscript = .chronological, requiresSender: Bool = false
    ) -> String? {
        ChatDeepLink.pendingApprovalMessageID(
            for: link.target, expectedMessageID: link.messageID,
            messages: messages, transcript: transcript, requiresSender: requiresSender
        )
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
