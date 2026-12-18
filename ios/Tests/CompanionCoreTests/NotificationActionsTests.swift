// Category registration and action routing, tested as pure data — no
// `UNUserNotificationCenter` and no simulator, per NotificationActions.swift.
import UserNotifications
import XCTest
@testable import CompanionCore

final class NotificationActionsTests: XCTestCase {
    // MARK: - Category registration

    func testRegisteredCategoriesMatchApprovalQuestionAndUpdateIdentifiers() {
        let categories = NotificationCategories.all()
        XCTAssertEqual(
            Set(categories.map(\.identifier)),
            [
                NotificationCategoryIdentifier.approval,
                NotificationCategoryIdentifier.question,
                NotificationCategoryIdentifier.update,
            ]
        )
    }

    func testApprovalCategoryHasApproveDenyAndOpenWithTitleCaseTitles() throws {
        let approval = try XCTUnwrap(
            NotificationCategories.all().first { $0.identifier == NotificationCategoryIdentifier.approval }
        )
        XCTAssertEqual(
            approval.actions.map(\.identifier),
            [NotificationActionIdentifier.approve, NotificationActionIdentifier.deny, NotificationActionIdentifier.open]
        )
        XCTAssertEqual(approval.actions.map(\.title), ["Approve", "Deny", "Open"])

        let approve = try XCTUnwrap(approval.actions.first { $0.identifier == NotificationActionIdentifier.approve })
        XCTAssertTrue(approve.options.contains(.authenticationRequired))
        XCTAssertFalse(approve.options.contains(.destructive))

        let deny = try XCTUnwrap(approval.actions.first { $0.identifier == NotificationActionIdentifier.deny })
        XCTAssertTrue(deny.options.contains(.destructive))

        let open = try XCTUnwrap(approval.actions.first { $0.identifier == NotificationActionIdentifier.open })
        XCTAssertTrue(open.options.contains(.foreground))
    }

    func testUpdateCategoryHasOnlyOpen() throws {
        let update = try XCTUnwrap(
            NotificationCategories.all().first { $0.identifier == NotificationCategoryIdentifier.update }
        )
        XCTAssertEqual(update.actions.map(\.identifier), [NotificationActionIdentifier.open])
        XCTAssertEqual(update.actions.map(\.title), ["Open"])
    }

    /// A question is answerable only with free text — no notification
    /// action can supply that, so unlike the approval category this one
    /// must never offer Approve or Deny.  PR #389 added a text-input
    /// Reply action so a typed answer can be sent straight from the lock
    /// screen; Open stays alongside it as the "read context first" path.
    func testQuestionCategoryHasReplyAndOpen() throws {
        let question = try XCTUnwrap(
            NotificationCategories.all().first { $0.identifier == NotificationCategoryIdentifier.question }
        )
        XCTAssertEqual(
            question.actions.map(\.identifier),
            [NotificationActionIdentifier.reply, NotificationActionIdentifier.open]
        )
        XCTAssertEqual(question.actions.map(\.title), ["Reply", "Open"])

        let reply = try XCTUnwrap(
            question.actions.first { $0.identifier == NotificationActionIdentifier.reply }
        )
        // Free-text answers still go straight to the harness from the
        // lock screen, so the device has to be unlocked first — same
        // `.authenticationRequired` gate as Approve.  This is a
        // `UNTextInputNotificationAction`, asserted below so a future
        // refactor cannot quietly drop the typed-reply path.
        XCTAssertTrue(reply.options.contains(.authenticationRequired))
        XCTAssertTrue(reply is UNTextInputNotificationAction)
        // `UNTextInputNotificationAction` exposes its placeholder and
        // button title; both must be set so the system prompt is
        // informative rather than an empty box.
        let textInput = try XCTUnwrap(reply as? UNTextInputNotificationAction)
        XCTAssertEqual(textInput.textInputButtonTitle, "Send")
        XCTAssertFalse((textInput.textInputPlaceholder ?? "").isEmpty)

        let open = try XCTUnwrap(
            question.actions.first { $0.identifier == NotificationActionIdentifier.open }
        )
        XCTAssertTrue(open.options.contains(.foreground))
    }

    func testLocalCategoryRequiresAnExactActionableTarget() throws {
        XCTAssertEqual(NotificationCategoryIdentifier.forKind("question"), NotificationCategoryIdentifier.update)
        let question = NotificationFrame(
            kind: "question", botId: "bot-2", botName: "Fixture", threadId: "task-3",
            title: "Question", body: "When?", requestId: "req-7", messageId: "row-4", textReply: true
        )
        let questionBanner = question.localBanner(localPairingID: "saved-connection")
        XCTAssertEqual(questionBanner.category, NotificationCategoryIdentifier.question)
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(questionBanner.userInfo, acceptsLocalPairing: true))
        XCTAssertEqual(target.approvalPairing, .local("saved-connection"))
        XCTAssertEqual(target.approvalMessageID, "row-4")
        XCTAssertTrue(target.acceptsTextReply)
        XCTAssertNil(target.approvalTarget(approve: true))
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply, userInfo: questionBanner.userInfo,
                textInputBody: "answer", acceptsLocalPairing: true
            ),
            .reply(target, message: "answer")
        )
        XCTAssertFalse(NotificationTarget.fromRemoteUserInfo(questionBanner.userInfo)?.acceptsTextReply ?? true)
        XCTAssertEqual(question.localBanner(localPairingID: " local:forged").category, NotificationCategoryIdentifier.update)

        var permission = question
        permission.kind = "approval"
        let permissionBanner = permission.localBanner(localPairingID: "saved-connection")
        XCTAssertEqual(permissionBanner.category, NotificationCategoryIdentifier.approval)
        XCTAssertNil(permissionBanner.userInfo["textReply"])
        for kind in ["done", "routine-failed", "something-new"] {
            var update = question
            update.kind = kind
            XCTAssertEqual(update.localBanner(localPairingID: "saved-connection").category, NotificationCategoryIdentifier.update)
        }
    }

    func testOptionalNotifyMetadataDecodesWithoutBreakingSSE() throws {
        let base: [String: Any] = [
            "kind": "question", "botId": "bot-2", "botName": "Fixture", "threadId": "task-3",
            "title": "Question", "body": "When?", "requestId": "req-7", "messageId": "row-4",
            "textReply": true, "isPermission": false
        ]
        let valid = try decodeNotification(base)
        XCTAssertEqual(valid.messageId, "row-4")
        XCTAssertEqual(valid.textReply, true)
        XCTAssertEqual(valid.localBanner(localPairingID: "saved-connection").category, NotificationCategoryIdentifier.question)

        let malformedMetadata: [[String: Any]] = [
            ["textReply": "true"], ["textReply": 1], ["textReply": NSNull()],
            ["messageId": 4], ["messageId": "row/4"], ["requestId": 7],
            ["localPairingId": "foreign"], ["approvalPairingId": NSNull()],
            ["isPermission": true], ["isPermission": "false"], ["aps": ["localPairingId": "foreign"]],
        ]
        for malformed in malformedMetadata {
            let frame = try decodeNotification(base.merging(malformed) { _, value in value })
            let banner = frame.localBanner(localPairingID: "saved-connection")
            XCTAssertEqual(banner.category, NotificationCategoryIdentifier.update, "\(malformed.keys)")
            XCTAssertNil(banner.userInfo["localPairingId"])
            XCTAssertNil(banner.userInfo["textReply"])
            XCTAssertNil(banner.userInfo["messageId"])
        }

        var legacyPayload = base
        legacyPayload.removeValue(forKey: "textReply")
        legacyPayload.removeValue(forKey: "messageId")
        let legacy = try decodeNotification(legacyPayload)
        XCTAssertEqual(legacy.localBanner(localPairingID: "saved-connection").category, NotificationCategoryIdentifier.update)
    }

    private func decodeNotification(_ payload: [String: Any]) throws -> NotificationFrame {
        let data = try JSONSerialization.data(withJSONObject: ["kind": "notify", "seq": 1, "notification": payload])
        let frame = try JSONDecoder().decode(StreamFrame.self, from: data)
        let notification: NotificationFrame?
        if case let .notify(value) = frame.frame {
            notification = value
        } else {
            notification = nil
        }
        return try XCTUnwrap(notification)
    }

    // MARK: - Action routing

    /// A harness new enough to send `requestId` — see `NotificationFrame`.
    private let payload: [AnyHashable: Any] = [
        "threadId": "task-2", "botId": "bot-1", "kind": "approval", "requestId": "req-9",
    ]
    /// An older harness: the same notification, minus `requestId`.  Both
    /// shapes must route the same way — only the carried identity differs.
    private let payloadWithoutRequestId: [AnyHashable: Any] = [
        "threadId": "task-2", "botId": "bot-1", "kind": "approval",
    ]

    func testApproveActionRoutesToApproveCarryingTheRequestId() {
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.approve, userInfo: payload),
            .approve(NotificationTarget(botId: "bot-1", threadId: "task-2", requestId: "req-9", kind: "approval")!)
        )
    }

    func testDenyActionRoutesToDenyCarryingTheRequestId() {
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.deny, userInfo: payload),
            .deny(NotificationTarget(botId: "bot-1", threadId: "task-2", requestId: "req-9", kind: "approval")!)
        )
    }

    /// Old alerts still reach the Open-only follow-up when the request
    /// cannot be identified.
    func testApproveActionWithoutRequestIdStillRoutesWithTheIdAbsent() {
        let route = NotificationTarget.actionRoute(
            actionIdentifier: NotificationActionIdentifier.approve,
            userInfo: payloadWithoutRequestId
        )
        guard case let .approve(target) = route else {
            return XCTFail("expected .approve, got \(route)")
        }
        XCTAssertNil(target.requestId)
        XCTAssertNil(target.approvalTarget(approve: true))
        XCTAssertEqual(target.threadId, "task-2")
        XCTAssertEqual(target.botId, "bot-1")
    }

    func testRelayedAlertBindsAnExplicitOpenAndPermissionVerdictToTheOriginalMacRow() throws {
        var remote: [AnyHashable: Any] = [
            "botId": "bot-1", "threadId": "task-2", "requestId": "req-9", "messageId": "row-4",
            "approvalPairingId": "paired-mac", "kind": "question", "aps": ["category": "BOTFLEET_UPDATE"]
        ]
        let question = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(remote))
        XCTAssertEqual(question.approvalPairing, .remote("paired-mac"))
        XCTAssertEqual(question.approvalMessageID, "row-4")
        XCTAssertNil(question.approvalTarget(approve: true))
        XCTAssertEqual(NotificationTarget.actionRoute(actionIdentifier: UNNotificationDefaultActionIdentifier,
                                                      userInfo: remote), .open(question))
        XCTAssertEqual(NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.reply,
                                                      userInfo: remote, textInputBody: "unexpected"), .ignore)
        XCTAssertEqual(NotificationTarget.fromRemoteUserInfo(question.followUpUserInfo), question)
        remote["kind"] = "approval"
        let approval = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(remote))
        XCTAssertEqual(approval.approvalTarget(approve: true)?.messageID, "row-4")
        XCTAssertEqual(approval.approvalTarget(approve: false)?.messageID, "row-4")
        for invalid: Any in [" row-4", "a/b", "", 4] {
            remote["messageId"] = invalid
            XCTAssertNil(NotificationTarget.fromRemoteUserInfo(remote))
        }
    }

    func testRemoteApprovalRequiresExactTopLevelPairingAndRequest() throws {
        let addressed = payload.merging(["approvalPairingId": "recipient-device"]) { _, incoming in incoming }
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(addressed))
        let action = try XCTUnwrap(target.approvalTarget(approve: true))
        XCTAssertEqual(action.requestID, "req-9")
        XCTAssertTrue(action.matchesPairing(savedConnectionID: "saved-remote", authenticatedDeviceID: "recipient-device"))
        XCTAssertFalse(action.matchesPairing(savedConnectionID: "saved-mac", authenticatedDeviceID: "another-device"))
        XCTAssertFalse(action.matchesPairing(savedConnectionID: "recipient-device"))

        let invalidPayloads: [[AnyHashable: Any]] = [
            [:],
            ["approvalPairingId": 123],
            ["approvalPairingId": " recipient-device"],
            ["approvalPairingId": "local:forged"],
            ["approvalPairingId": "recipient-device", "localPairingId": "saved-mac"],
            ["aps": ["approvalPairingId": "recipient-device"]],
            ["approvalPairingId": "recipient-device", "requestId": "req-9 "],
            ["approvalPairingId": "recipient-device", "threadId": " task-2"],
            ["approvalPairingId": "recipient-device", "requestId": ""],
            ["approvalPairingId": "recipient-device", "kind": "question"]
        ]
        for invalid in invalidPayloads {
            let parsed = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payload.merging(invalid) { _, value in value }))
            XCTAssertNil(parsed.approvalTarget(approve: false), "Unexpected verdict for \(invalid.keys)")
        }
    }

    func testLocalApprovalCannotBeImpersonatedByAPNsAndFollowUpRetainsOrigin() throws {
        let addressed = payload.merging(["localPairingId": "saved-mac"]) { _, incoming in incoming }
        let local = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(addressed, acceptsLocalPairing: true))
        let action = try XCTUnwrap(local.approvalTarget(approve: true))
        XCTAssertTrue(action.matchesPairing(savedConnectionID: "saved-mac"))
        XCTAssertFalse(action.matchesPairing(savedConnectionID: "replacement"))
        XCTAssertNil(NotificationTarget.fromRemoteUserInfo(addressed)?.approvalTarget(approve: true))
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.open,
                userInfo: local.followUpUserInfo, acceptsLocalPairing: true
            ),
            .open(local)
        )
        let apns = addressed.merging(["aps": ["thread-id": "task-2"]]) { _, incoming in incoming }
        XCTAssertNil(NotificationTarget.fromRemoteUserInfo(apns, acceptsLocalPairing: true)?.approvalTarget(approve: true))
    }

    func testOpenActionAndDefaultTapBothRouteToOpen() {
        let expected = NotificationActionRoute.open(
            NotificationTarget(botId: "bot-1", threadId: "task-2", requestId: "req-9", kind: "approval")!
        )
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.open, userInfo: payload),
            expected
        )
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: payload
            ),
            expected
        )
    }

    func testFollowUpPreservesTheOriginalOpenTarget() throws {
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payload))
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.open, userInfo: target.followUpUserInfo
            ),
            .open(target)
        )
        let legacy = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payloadWithoutRequestId))
        XCTAssertNil(legacy.followUpUserInfo["requestId"])
    }

    func testExactCardWaitsForItsOwnThreadPageAndNeverTargetsAnotherCard() throws {
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payload))
        let threadID = target.threadId
        var state = CompanionState()
        state.messages["other-thread"] = [requestCard("foreign", requestID: "req-9")]
        state.messages[threadID] = [requestCard("other", requestID: "req-8")]

        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: threadID, activeLeafID: nil))
        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: "other-thread", activeLeafID: nil))

        let exact = requestCard("exact", requestID: "req-9")
        state.merge(ThreadPage(messages: [exact], hasMore: true), intoThread: threadID)
        XCTAssertEqual(target.pendingCardMessageID(in: state, resolvedThreadID: threadID, activeLeafID: nil), exact.id)
        // An exact card on a different branch is not visible in the opened chat.
        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: threadID, activeLeafID: "other"))

        let legacy = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payloadWithoutRequestId))
        XCTAssertNil(legacy.pendingCardMessageID(in: state, resolvedThreadID: threadID, activeLeafID: nil))
    }

    func testExactCardRejectsExpiredAmbiguousOrWrongKindRequests() throws {
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(payload))
        let question = try XCTUnwrap(NotificationTarget(
            botId: target.botId, threadId: target.threadId, requestId: "req-9", kind: "question"
        ))
        var state = CompanionState()
        state.messages[target.threadId] = [requestCard("answered", requestID: "req-9", answered: "Allow")]
        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: target.threadId, activeLeafID: nil))

        state.messages[target.threadId] = [
            requestCard("duplicate-one", requestID: "req-9"), requestCard("duplicate-two", requestID: "req-9"),
        ]
        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: target.threadId, activeLeafID: nil))

        state.messages[target.threadId] = [requestCard("question", requestID: "req-9", tool: nil)]
        XCTAssertNil(target.pendingCardMessageID(in: state, resolvedThreadID: target.threadId, activeLeafID: nil))
        XCTAssertEqual(question.pendingCardMessageID(in: state, resolvedThreadID: target.threadId, activeLeafID: nil), "question")
    }

    private func requestCard(_ id: String, requestID: String, answered: String? = nil, tool: String? = "Fixture Tool") -> Message {
        var message = Message(id: id, role: .bot, kind: .options, at: 1)
        message.card = OptionCard(
            title: "Fixture Request", subtitle: "", options: ["Allow"], answered: answered, dismissed: nil,
            requestId: requestID, tool: tool, held: nil, allowKey: nil
        )
        return message
    }

    func testDismissActionIsANoOp() {
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: payload),
            .dismiss
        )
    }

    func testUnknownActionIsIgnored() {
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: "SOME_OTHER_ACTION", userInfo: payload),
            .ignore
        )
    }

    func testApproveOrDenyWithoutUsableIdsIsIgnored() {
        let malformed: [AnyHashable: Any] = ["botId": "bot-1"] // no threadId
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.approve, userInfo: malformed),
            .ignore
        )
        XCTAssertEqual(
            NotificationTarget.actionRoute(actionIdentifier: NotificationActionIdentifier.deny, userInfo: malformed),
            .ignore
        )
    }

    // MARK: - Text-input reply routing (PR #389)

    /// Reply action on a question: the typed body rides on the route.
    /// `userInfo` carries the same ids as Approve/Deny/Open — only the
    /// typed text is extra, because iOS keeps it off `userInfo`.
    private let questionPayload: [AnyHashable: Any] = [
        "threadId": "task-3", "botId": "bot-2", "kind": "question", "requestId": "req-7",
        "messageId": "row-4", "approvalPairingId": "receiver-device", "textReply": true,
        "aps": ["thread-id": "task-3", "category": "BOTFLEET_QUESTION"],
    ]

    func testReplyActionRoutesToReplyCarryingTheTypedBody() throws {
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(questionPayload))
        XCTAssertEqual(target.approvalPairing, .remote("receiver-device"))
        XCTAssertEqual(target.approvalMessageID, "row-4")
        XCTAssertTrue(target.acceptsTextReply)
        XCTAssertNil(target.approvalTarget(approve: true))
        XCTAssertFalse(try XCTUnwrap(
            NotificationTarget.fromRemoteUserInfo(questionPayload, acceptsLocalPairing: true)
        ).acceptsTextReply)
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: questionPayload,
                textInputBody: "tomorrow at 3"
            ),
            .reply(target, message: "tomorrow at 3")
        )
    }

    /// An empty / whitespace reply must not produce a `.reply` route with
    /// an empty message — the user opened the text field and backed out,
    /// which is a dismiss, not an empty answer to send to the harness.
    func testReplyWithEmptyOrWhitespaceBodyIsTreatedAsADismiss() {
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: questionPayload,
                textInputBody: ""
            ),
            .dismiss
        )
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: questionPayload,
                textInputBody: "   \n  "
            ),
            .dismiss
        )
        // A nil body (the caller did not pass the optional) is the same
        // dismissal case.
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: questionPayload,
                textInputBody: nil
            ),
            .dismiss
        )
    }

    func testReplyPreservesTheExactNonemptyBody() throws {
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(questionPayload))
        let body = "  pick option B  \n"
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: questionPayload,
                textInputBody: body
            ),
            .reply(target, message: body)
        )
    }

    func testQuestionReplyRequiresAnExactUnambiguousPayload() throws {
        let malformed: [[AnyHashable: Any]] = [
            ["textReply": false], ["textReply": "true"], ["textReply": 1], ["textReply": NSNull()],
            ["messageId": " row-4"], ["messageId": "row/4"], ["messageId": 4],
            ["requestId": " req-7"], ["requestId": 7], ["botId": " bot-2"],
            ["threadId": " task-3"], ["threadId": 3], ["kind": " question"],
            ["isPermission": true], ["isPermission": "false"],
            ["approvalPairingId": "local:forged"], ["approvalPairingId": 7],
            ["localPairingId": "saved-connection"], ["localPairingId": NSNull()],
            ["aps": ["thread-id": "wrong-task"]], ["aps": ["localPairingId": "saved-connection"]],
        ]
        for override in malformed {
            let info = questionPayload.merging(override) { _, value in value }
            let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(info))
            XCTAssertFalse(target.acceptsTextReply, "\(override.keys)")
            XCTAssertEqual(NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply, userInfo: info, textInputBody: "answer"
            ), .ignore)
            XCTAssertEqual(NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.open, userInfo: info
            ), .open(target))
        }

        for key in ["textReply", "messageId", "approvalPairingId", "threadId", "requestId"] {
            var info = questionPayload
            info.removeValue(forKey: key)
            XCTAssertFalse(try XCTUnwrap(NotificationTarget.fromRemoteUserInfo(info)).acceptsTextReply, key)
        }
        XCTAssertEqual(NotificationTarget.actionRoute(
            actionIdentifier: NotificationActionIdentifier.reply, userInfo: payload, textInputBody: "answer"
        ), .ignore)
    }

    /// The reply action is registered; no other action should ever
    /// silently consume a text-input body.
    func testNonReplyActionsIgnoreTheTextInputBody() {
        let expected = NotificationActionRoute.approve(
            NotificationTarget(botId: "bot-1", threadId: "task-2", requestId: "req-9", kind: "approval")!
        )
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.approve,
                userInfo: payload,
                textInputBody: "should be ignored"
            ),
            expected
        )
    }

    /// A reply with no target ids is the same dead-letter as Approve/Deny
    /// with no ids — never invent one.
    func testReplyWithoutUsableIdsIsIgnored() {
        let malformed: [AnyHashable: Any] = ["botId": "bot-2"] // no threadId
        XCTAssertEqual(
            NotificationTarget.actionRoute(
                actionIdentifier: NotificationActionIdentifier.reply,
                userInfo: malformed,
                textInputBody: "hi"
            ),
            .ignore
        )
    }

    // MARK: - The literal choices sent through the shared answer path

    /// `Session.answerPendingRequest` sends "Approve"/"Deny" through
    /// `OptionCard.responseBehavior`, the same card logic every other
    /// surface uses.  Pin those two literals to the behavior they must
    /// produce so a rename anywhere silently breaking approval is a test
    /// failure, not a support ticket.
    func testApproveAndDenyLiteralsMapToTheirCardBehavior() {
        XCTAssertEqual(OptionCard.responseBehavior(for: "Approve", isPermission: true), "allow")
        XCTAssertEqual(OptionCard.responseBehavior(for: "Deny", isPermission: true), "deny")
    }

    // MARK: - Approval resolution (PR #383 review)

    /// P1 regression.  `state.pendingApprovals` is newest-first across every
    /// thread; the code this replaced picked `pending.first { $0.threadId
    /// == threadId }`, which ignores `requestId` entirely and returns
    /// whichever card is newest — the WRONG one the moment two are open on
    /// one thread.  Reproduce that exact selection here first, prove it
    /// picks the wrong card, then prove `ApprovalResolver` does not.
    func testRequestIdNamingTheOlderCardAnswersThatCardNotTheNewestOnTheThread() {
        // Newest first, matching `state.pendingApprovals`'s own ordering.
        let pending = [
            PendingApproval(threadId: "t1", requestId: "newer-question", isPermission: false),
            PendingApproval(threadId: "t1", requestId: "older-permission", isPermission: true),
        ]

        let buggyPick = pending.first { $0.threadId == "t1" }
        XCTAssertEqual(buggyPick?.requestId, "newer-question", "sanity: reproducing the bug this test guards against")
        XCTAssertNotEqual(buggyPick?.isPermission, true, "the buggy pick does not belong to \"older-permission\"")

        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: "older-permission", kind: "approval", pending: pending),
            .answer(requestId: "older-permission", isPermission: true)
        )
    }

    /// The id happens to exist, but only on a different thread — its
    /// `isPermission` must never leak into this answer.
    func testRequestIdOnlyOnAnotherThreadFallsBackToKindNotThatCard() {
        let pending = [PendingApproval(threadId: "other-thread", requestId: "req-1", isPermission: true)]
        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: "req-1", kind: "question", pending: pending),
            .answer(requestId: "req-1", isPermission: false)
        )
    }

    func testRequestIdWithNothingInMemoryDerivesIsPermissionFromKind() {
        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: "req-1", kind: "approval", pending: []),
            .answer(requestId: "req-1", isPermission: true)
        )
        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: "req-1", kind: "question", pending: []),
            .answer(requestId: "req-1", isPermission: false)
        )
    }

    func testNoRequestIdWithExactlyOnePendingOnThreadAnswersIt() {
        let pending = [PendingApproval(threadId: "t1", requestId: "req-1", isPermission: true)]
        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: nil, kind: nil, pending: pending),
            .answer(requestId: "req-1", isPermission: true)
        )
    }

    /// No id to be right with, and more than one candidate — guessing
    /// "the newest" is the same bug as the regression test above, just
    /// without an id to expose it.  Never guess; open the app instead.
    func testNoRequestIdWithTwoPendingOnThreadOpensAppInsteadOfGuessing() {
        let pending = [
            PendingApproval(threadId: "t1", requestId: "req-1", isPermission: true),
            PendingApproval(threadId: "t1", requestId: "req-2", isPermission: false),
        ]
        XCTAssertEqual(
            ApprovalResolver.resolve(threadId: "t1", requestId: nil, kind: "approval", pending: pending),
            .openApp
        )
    }

    func testNoRequestIdWithNothingPendingOnThreadOpensApp() {
        XCTAssertEqual(ApprovalResolver.resolve(threadId: "t1", requestId: nil, kind: "approval", pending: []), .openApp)
    }
}
