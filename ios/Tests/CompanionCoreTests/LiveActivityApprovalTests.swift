import XCTest
@testable import CompanionCore

final class LiveActivityApprovalTests: XCTestCase {
    func testOnlyTheSavedInactiveMacCanUseTheSecondArtworkCache() {
        XCTAssertEqual(LiveActivityAvatarPlacement.resolve(origin: "mac", selected: "linux", mac: "mac", server: "linux"), .inactiveMac)
        XCTAssertEqual(LiveActivityAvatarPlacement.resolve(origin: "linux", selected: "linux", mac: "mac", server: "linux"), .selected)
        XCTAssertEqual(LiveActivityAvatarPlacement.resolve(origin: "mac", selected: "mac", mac: nil, server: nil), .selected)
        XCTAssertNil(LiveActivityAvatarPlacement.resolve(origin: "linux", selected: "mac", mac: "mac", server: "linux"))
        XCTAssertNil(LiveActivityAvatarPlacement.resolve(origin: "mac", selected: "another", mac: "mac", server: "linux"))
        XCTAssertNil(LiveActivityAvatarPlacement.resolve(origin: "other-mac", selected: "linux", mac: "mac", server: "linux"))
        XCTAssertNil(LiveActivityAvatarPlacement.resolve(origin: "ma\u{0063}\u{0301}", selected: "linux", mac: "ma\u{0107}", server: "linux"))
    }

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

    func testPushedArtworkRequiresTheExactPendingCardAndUniqueCurrentProfile() throws {
        var fleet = try fixtureFleet()
        let card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        fleet.bots[0].avatarCrop = .circle
        fleet.bots[0].avatarUrl = "/api/attachments/chosen.png"
        let bot = fleet.bots[0]
        let target = try makeTarget(bot: bot, messageID: card.id)
        XCTAssertEqual(target.pushedAvatarBot(fleet: fleet, messages: [card])?.avatarUrl, bot.avatarUrl)
        fleet.bots[0].avatarCrop = .mascot
        XCTAssertEqual(target.pushedAvatarBot(fleet: fleet, messages: [card])?.avatarCrop, .mascot)
        XCTAssertNil(try makeTarget(bot: bot, pairing: "local:pair").pushedAvatarBot(fleet: fleet, messages: [card]))
        XCTAssertNil(try makeTarget(bot: bot, messageID: "older").pushedAvatarBot(fleet: fleet, messages: [card]))
        XCTAssertNil(try makeTarget(bot: bot, choice: "unoffered").pushedAvatarBot(fleet: fleet, messages: [card]))
        XCTAssertNil(target.pushedAvatarBot(fleet: fleet, messages: [card, card]))
        var answered = card
        answered.card?.answered = "Deny"
        XCTAssertNil(target.pushedAvatarBot(fleet: fleet, messages: [answered]))
        fleet.bots[0].activeLeafId = "other-branch"
        XCTAssertNil(target.pushedAvatarBot(fleet: fleet, messages: [card]))
        fleet.bots[0].activeLeafId = card.id
        var duplicate = bot
        duplicate.threadId = "different"
        duplicate.tasks = []
        fleet.bots.append(duplicate)
        XCTAssertNil(target.pushedAvatarBot(fleet: fleet, messages: [card]))
    }

    func testMissingBranchPointerCannotAuthorizeASiblingOrItsArtwork() throws {
        var fleet = try fixtureFleet()
        fleet.bots[0].activeLeafId = nil
        let card = pendingCard()
        let target = try makeTarget(bot: fleet.bots[0], messageID: card.id)
        XCTAssertNil(target.answer(fleet: fleet, messages: [card]))
        XCTAssertNil(target.pushedAvatarBot(fleet: fleet, messages: [card]))
        let chronological = Fleet(bots: fleet.bots, groups: [], usesChronologicalTranscript: true)
        XCTAssertEqual(target.answer(fleet: chronological, messages: [card]), .allow)
        let duplicateID = Message(id: card.id, role: .bot, kind: .text, at: 2)
        XCTAssertNil(target.answer(fleet: chronological, messages: [card, duplicateID]))
    }

    func testChoiceAndKindAreValidatedAgainstTheCanonicalCard() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        let card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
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
        question.card?.options = ["2 Hours", "Tomorrow", "Always allow"]
        XCTAssertEqual(
            try makeTarget(bot: bot, choice: "Tomorrow", isPermission: false)
                .answer(fleet: fleet, messages: [question]),
            .answer("Tomorrow")
        )
        XCTAssertEqual(
            try makeTarget(bot: bot, choice: "Always allow", isPermission: false)
                .answer(fleet: fleet, messages: [question]),
            .answer("Always allow")
        )
    }

    func testWidgetRequiresAnExactOneTimeChoiceAndRejectsStandingGrantAliases() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        var card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        let once = try makeTarget(bot: bot, choice: "Allow once")
        let standing = try makeTarget(bot: bot, choice: "Always allow")

        XCTAssertEqual(once.answer(fleet: fleet, messages: [card]), .allow)
        XCTAssertNil(standing.answer(fleet: fleet, messages: [card]))

        card.card?.options = ["Always allow", "Deny"]
        XCTAssertNil(once.answer(fleet: fleet, messages: [card]))
        XCTAssertNil(standing.answer(fleet: fleet, messages: [card]))

        card.card?.options = ["Allow once", "Deny", "Allow once"]
        XCTAssertNil(once.answer(fleet: fleet, messages: [card]))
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

    func testVerifiedAliasOnlyJoinsItsExactActiveSavedProfileAndRemoteDevice() throws {
        let local = LiveActivityApprovalTarget.localPairingID("saved")
        let otherLocal = LiveActivityApprovalTarget.localPairingID("other-saved")
        let alias = try XCTUnwrap(LiveActivityPairingAlias(savedConnectionID: "saved", authenticatedDeviceID: "device"))
        XCTAssertTrue(alias.connects(local, "device", activeLocalStamp: local))
        XCTAssertTrue(alias.connects("device", local, activeLocalStamp: local))
        XCTAssertFalse(alias.connects(otherLocal, "device", activeLocalStamp: otherLocal))
        XCTAssertFalse(alias.connects(local, "Device", activeLocalStamp: local))
        XCTAssertFalse(alias.connects(local, "other-device", activeLocalStamp: local))
        XCTAssertFalse(alias.connects(local, local, activeLocalStamp: local))

        let replacement = try XCTUnwrap(LiveActivityPairingAlias(
            savedConnectionID: "saved", authenticatedDeviceID: "replacement-device"
        ))
        XCTAssertFalse(replacement.connects(local, "device", activeLocalStamp: local))
        XCTAssertTrue(replacement.connects(local, "replacement-device", activeLocalStamp: local))
        XCTAssertNil(LiveActivityPairingAlias(savedConnectionID: "saved", authenticatedDeviceID: local))
    }

    func testVerifiedRemoteActivityStillRequiresExactRequestAndKnownRow() {
        func identity(
            bot: String = "bot", thread: String = "thread", request: String = "ask",
            message: String? = "message", permission: Bool = true
        ) -> LiveActivityApprovalCardIdentity {
            .init(botID: bot, threadID: thread, requestID: request, messageID: message, isPermission: permission)
        }
        let expected = identity()
        XCTAssertTrue(expected.matches(identity()))
        XCTAssertFalse(expected.matches(identity(message: nil)))
        XCTAssertTrue(expected.matches(identity(message: nil), allowingMissingMessageID: true))
        XCTAssertFalse(expected.matches(identity(bot: "other"), allowingMissingMessageID: true))
        XCTAssertFalse(expected.matches(identity(thread: "other"), allowingMissingMessageID: true))
        XCTAssertFalse(expected.matches(identity(request: "earlier", message: nil), allowingMissingMessageID: true))
        XCTAssertFalse(expected.matches(identity(message: "other"), allowingMissingMessageID: true))
        XCTAssertFalse(expected.matches(identity(message: nil, permission: false), allowingMissingMessageID: true))
    }

    func testEndpointMetadataSuppliesOptionalVerifiedRemoteDeviceIdentity() throws {
        let modern = try JSONDecoder().decode(CompanionConnectionMetadata.self, from: Data(
            #"{"serverName":"Mac","endpoints":[{"url":"https://mac.example","kind":"hosted","priority":0}],"approvalPairingId":"remote-device"}"#.utf8
        ))
        let legacy = try JSONDecoder().decode(CompanionConnectionMetadata.self, from: Data(
            #"{"serverName":"Mac","endpoints":[{"url":"https://mac.example","kind":"hosted","priority":0}]}"#.utf8
        ))
        XCTAssertEqual(modern.approvalPairingId, "remote-device")
        XCTAssertNil(legacy.approvalPairingId)
    }

    func testColdFallbackResolvesTheExactPairedCardWithOneOfferedVerdict() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo([
            "botId": bot.id, "threadId": bot.threadId, "requestId": "ask", "kind": "approval",
            "approvalPairingId": "origin-device"
        ]))
        let allow = try XCTUnwrap(target.approvalTarget(approve: true))
        let deny = try XCTUnwrap(target.approvalTarget(approve: false))
        let candidates = [("currently-selected", "different-device"), ("saved-at-launch", "origin-device")]
        let matching = candidates.filter { allow.matchesPairing(savedConnectionID: $0.0, authenticatedDeviceID: $0.1) }
        XCTAssertEqual(matching.map { $0.0 }, ["saved-at-launch"])

        var card = pendingCard()
        card.card?.options = ["Allow Once", "Deny"]
        fleet.bots[0].activeLeafId = card.id
        XCTAssertEqual(allow.answer(fleet: fleet, messages: [card]), .allow)
        XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)

        card.card?.options = ["Allow", "Deny", "Always allow"]
        XCTAssertEqual(allow.answer(fleet: fleet, messages: [card]), .allow)
        XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)
        card.card?.options.append("Allow Once")
        XCTAssertNil(allow.answer(fleet: fleet, messages: [card]))
        XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)
        card.card?.options.append("deny")
        XCTAssertNil(deny.answer(fleet: fleet, messages: [card]))
        card.card?.options = ["Always allow", "Deny"]
        XCTAssertNil(allow.answer(fleet: fleet, messages: [card]))
        XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)
        card.card?.tool = nil
        XCTAssertNil(deny.answer(fleet: fleet, messages: [card]))
    }

    func testBackgroundPermissionRejectsUnknownLabels() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        var card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        let target = try XCTUnwrap(NotificationTarget(
            botId: bot.id, threadId: bot.threadId, requestId: "ask", kind: "approval",
            approvalPairing: .local("saved-at-launch")
        ))
        let notification = try XCTUnwrap(target.approvalTarget(approve: true))
        for unknown in ["Deny and stop", "Not now", "Cancel"] {
            card.card?.options = [unknown, "Deny"]
            XCTAssertNil(try makeTarget(bot: bot, choice: unknown).answer(fleet: fleet, messages: [card]))
            XCTAssertNil(notification.answer(fleet: fleet, messages: [card]))
        }
        for label in ["Allow", "Allow once", "Approve", "Approve once", "Yes"] {
            XCTAssertEqual(LiveActivityApprovalTarget.backgroundPermissionAnswer(for: label), .allow)
        }
        XCTAssertNil(LiveActivityApprovalTarget.backgroundPermissionAnswer(for: " Always ALLOW "))
        XCTAssertEqual(LiveActivityApprovalTarget.backgroundPermissionAnswer(for: " dENY "), .deny)
    }

    func testPushedAndLocalPermissionAliasesKeepTheirOriginalMeaning() throws {
        var fleet = try fixtureFleet()
        var card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        let bot = fleet.bots[0]
        let notification = try XCTUnwrap(NotificationTarget(
            botId: bot.id, threadId: bot.threadId, requestId: "ask", kind: "approval",
            approvalPairing: .remote("device")
        ))
        let approve = try XCTUnwrap(notification.approvalTarget(approve: true))
        let refuse = try XCTUnwrap(notification.approvalTarget(approve: false))
        for label in ["Reject", " Reject once ", "No", "Deny once"] {
            card.card?.options = ["Allow", "Always allow", label]
            XCTAssertEqual(try makeTarget(bot: bot, choice: label).answer(fleet: fleet, messages: [card]), .deny)
            XCTAssertNil(try makeTarget(bot: bot, choice: "Deny").answer(fleet: fleet, messages: [card]))
            XCTAssertEqual(approve.answer(fleet: fleet, messages: [card]), .allow)
            XCTAssertEqual(refuse.answer(fleet: fleet, messages: [card]), .deny)
            XCTAssertNil(try makeTarget(bot: bot, choice: "Always allow").answer(fleet: fleet, messages: [card]))
            card.card?.options = ["Allow", label, "Deny"]
            XCTAssertNil(try makeTarget(bot: bot, choice: label).answer(fleet: fleet, messages: [card]))
            XCTAssertNil(refuse.answer(fleet: fleet, messages: [card]))
        }
    }

    func testOnlyMatchingFreshServerReceiptConfirmsDelivery() throws {
        func receipt(_ json: String) throws -> LiveActivityApprovalReceipt {
            try JSONDecoder().decode(LiveActivityApprovalReceipt.self, from: Data(json.utf8))
        }
        XCTAssertTrue(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true,"outcome":"allowed-once"}"#)))
        XCTAssertTrue(try LiveActivityApprovalAnswer.deny.confirmed(by: receipt(#"{"ok":true,"outcome":"rejected"}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true,"outcome":"unavailable"}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(#"{"ok":true,"outcome":"allowed-always"}"#)))
        XCTAssertFalse(try LiveActivityApprovalAnswer.allow.confirmed(by: receipt(
            #"{"ok":true,"outcome":"allowed-once","alreadySettled":true}"#
        )))
    }

    func testTypedNotificationAnswersOnlyTheExactPendingQuestion() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        var row = pendingCard()
        row.card?.tool = nil
        row.card?.options = ["Blue", "Green"]
        fleet.bots[0].activeLeafId = row.id
        let text = "  something else  "
        func addressed(_ anchor: String) throws -> LiveActivityApprovalTarget {
            let notification = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo([
                "kind": "question", "botId": bot.id, "threadId": bot.threadId, "requestId": "ask",
                "approvalPairingId": "this-device", "messageId": anchor, "textReply": true
            ]))
            return try XCTUnwrap(LiveActivityApprovalTarget(question: notification, reply: text))
        }
        let target = try addressed(row.id)
        XCTAssertEqual(target.answer(fleet: fleet, messages: [row]), .answer(text))
        XCTAssertNil(try makeTarget(bot: bot, choice: text, isPermission: false, messageID: row.id)
            .answer(fleet: fleet, messages: [row]))
        XCTAssertNil(target.answer(fleet: fleet, messages: [pendingCard()]))
        XCTAssertNil(target.answer(fleet: Fleet(bots: fleet.bots, groups: [], usesChronologicalTranscript: true), messages: [row]))
        XCTAssertNil(target.answer(fleet: fleet, messages: [row, row]))
        XCTAssertFalse(target.matchesPairing(savedConnectionID: "saved", authenticatedDeviceID: "other-device"))
        var attempts = LiveActivityApprovalAttempts()
        XCTAssertTrue(attempts.begin(target, pairedConnectionID: "saved"))
        row.id = "replacement"
        fleet.bots[0].activeLeafId = row.id
        let next = try addressed(row.id)
        XCTAssertNil(target.answer(fleet: fleet, messages: [row]))
        XCTAssertFalse(attempts.begin(next, pairedConnectionID: "saved"))
        attempts.finish(target, pairedConnectionID: "saved", confirmed: true)
        XCTAssertFalse(attempts.begin(target, pairedConnectionID: "saved"))
        XCTAssertTrue(attempts.begin(next, pairedConnectionID: "saved"))
        row.card?.answered = "delivered"
        XCTAssertNil(next.answer(fleet: fleet, messages: [row]))
    }

    private func fixtureFleet() throws -> Fleet {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        return try JSONDecoder().decode(Fleet.self, from: Data(contentsOf: url))
    }

    func testNativePreviewCannotGrantAPrefixButCanStillDeny() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        var card = pendingCard()
        card.id = "native-approval-ask"
        fleet.bots[0].activeLeafId = card.id
        let permit = try makeTarget(bot: bot, messageID: card.id)
        let deny = try makeTarget(bot: bot, choice: "Deny", messageID: card.id)
        card.card?.subtitle = String(repeating: "a", count: 384)
        XCTAssertEqual(permit.answer(fleet: fleet, messages: [card]), .allow)
        card.card?.subtitle += " extra"
        XCTAssertNil(permit.answer(fleet: fleet, messages: [card]))
        XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)
        card.card?.subtitle = "one\ntwo"
        XCTAssertNil(permit.answer(fleet: fleet, messages: [card]))
    }

    func testShortenedPermissionRequiresFullReviewRegardlessOfMessageIDFormat() throws {
        var fleet = try fixtureFleet()
        let bot = try XCTUnwrap(fleet.bots.first)
        var card = pendingCard()
        fleet.bots[0].activeLeafId = card.id
        for anchor in [nil, card.id] {
            let permit = try makeTarget(bot: bot, messageID: anchor)
            let deny = try makeTarget(bot: bot, choice: "Deny", messageID: anchor)
            for detail in ["", "one\ntwo", "one  two", String(repeating: "a", count: 385)] {
                card.card?.subtitle = detail
                XCTAssertNil(permit.answer(fleet: fleet, messages: [card]))
                XCTAssertEqual(deny.answer(fleet: fleet, messages: [card]), .deny)
            }
        }
    }

    private func pendingCard() -> Message {
        var message = Message(id: "card", role: .bot, kind: .options, at: 1)
        message.card = OptionCard(
            title: "Approval", subtitle: "Open the fixture folder", options: ["Allow once", "Deny", "Always allow"],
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
