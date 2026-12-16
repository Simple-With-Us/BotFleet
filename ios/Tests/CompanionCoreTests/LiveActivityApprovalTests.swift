import XCTest
@testable import CompanionCore

final class LiveActivityApprovalTests: XCTestCase {
    func testOfferMustStillBePendingOnTheExactBotAndBranch() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        let target = try makeTarget(bot: bot)
        let card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        XCTAssertEqual(target.answer(fleet: fleet, messages: [card]), .allow)

        var foreign = fleet
        foreign.bots[0].id = "foreign-bot"
        XCTAssertNil(target.answer(fleet: foreign, messages: [card]))
        foreign = fleet
        foreign.bots[0].threadId = "foreign-thread"
        foreign.bots[0].tasks = []
        XCTAssertNil(target.answer(fleet: foreign, messages: [card]))

        let successor = Message(id: "other-leaf", role: .user, kind: .text, at: 2)
        fleet.bots[0].activeLeafId = successor.id
        XCTAssertNil(target.answer(fleet: fleet, messages: [card, successor]))
        XCTAssertNil(target.answer(fleet: fleet, messages: [card]))
    }

    func testChoiceAndKindAreValidatedAgainstTheCanonicalCard() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        let card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        XCTAssertEqual(try makeTarget(bot: bot, choice: "Always allow").answer(fleet: fleet, messages: [card]), .allow)
        XCTAssertEqual(try makeTarget(bot: bot, choice: "Allow once").answer(fleet: fleet, messages: [card]), .allow)
        XCTAssertEqual(try makeTarget(bot: bot, choice: "Deny").answer(fleet: fleet, messages: [card]), .deny)
        XCTAssertNil(try makeTarget(bot: bot, choice: "Approve something else").answer(fleet: fleet, messages: [card]))
        XCTAssertNil(try makeTarget(bot: bot, isPermission: false).answer(fleet: fleet, messages: [card]))
        XCTAssertNil(try makeTarget(bot: bot, request: "different-ask").answer(fleet: fleet, messages: [card]))

        var answered = card
        answered.card?.answered = "unavailable"
        XCTAssertNil(try makeTarget(bot: bot).answer(fleet: fleet, messages: [answered]))
        var duplicate = card
        duplicate.id = "different-card"
        XCTAssertNil(try makeTarget(bot: bot).answer(fleet: fleet, messages: [card, duplicate]))
        XCTAssertNil(try makeTarget(bot: bot, messageID: duplicate.id).answer(fleet: fleet, messages: [card]))

        var question = card
        question.card?.tool = nil
        question.card?.options = ["2 Hours", "Tomorrow"]
        XCTAssertEqual(
            try makeTarget(bot: bot, choice: "Tomorrow", isPermission: false)
                .answer(fleet: fleet, messages: [question]),
            .answer("Tomorrow")
        )
    }

    func testDeduplicationUsesSavedPairingAndExactCardAcrossPresentations() throws {
        let bot = try XCTUnwrap(fixtureFleet().bots.first)
        let local = try makeTarget(bot: bot, pairing: LiveActivityApprovalTarget.localPairingID("saved"))
        let remote = try makeTarget(bot: bot, choice: "Deny", pairing: "server-device-id")
        var attempts = LiveActivityApprovalAttempts()
        XCTAssertTrue(attempts.begin(local, pairedConnectionID: "saved"))
        XCTAssertFalse(attempts.begin(remote, pairedConnectionID: "saved"))
        attempts.finish(local, pairedConnectionID: "saved", confirmed: false)
        XCTAssertTrue(attempts.begin(remote, pairedConnectionID: "saved"))
        attempts.finish(remote, pairedConnectionID: "saved", confirmed: true)
        XCTAssertFalse(attempts.begin(local, pairedConnectionID: "saved"))
        XCTAssertTrue(attempts.begin(remote, pairedConnectionID: "other-saved-pairing"))
    }

    func testOnlyMatchingFreshServerReceiptConfirmsDelivery() throws {
        func receipt(_ json: String) throws -> LiveActivityApprovalReceipt {
            try JSONDecoder().decode(LiveActivityApprovalReceipt.self, from: Data(json.utf8))
        }
        XCTAssertTrue(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true,"outcome":"allowed-once"}"#)))
        XCTAssertTrue(try LiveActivityApprovalAnswer.deny.confirmed(by: receipt(#"{"ok":true,"outcome":"rejected"}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true,"outcome":"unavailable"}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(
            #"{"ok":true,"outcome":"allowed-once","alreadySettled":true}"#
        )))
    }

    private func fixtureFleet() throws -> Fleet {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        return try JSONDecoder().decode(Fleet.self, from: Data(contentsOf: url))
    }

    private func pendingCard() -> Message {
        var message = Message(id: "card", role: .bot, kind: .options, at: 1)
        message.card = OptionCard(
            title: "Approval", subtitle: "Open the fixture folder", options: ["Always allow", "Deny"],
            answered: nil, dismissed: nil, requestId: "ask", tool: "fixture", held: nil, allowKey: nil
        )
        return message
    }

    private func makeTarget(
        bot: Bot, request: String = "ask", choice: String = "Allow once",
        pairing: String = "paired-device", isPermission: Bool = true, messageID: String? = nil
    ) throws -> LiveActivityApprovalTarget {
        try XCTUnwrap(LiveActivityApprovalTarget(
            pairingID: pairing, botID: bot.id, threadID: bot.threadId,
            requestID: request, choice: choice, isPermission: isPermission, messageID: messageID
        ))
    }
}
