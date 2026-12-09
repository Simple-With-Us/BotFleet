import XCTest
@testable import CompanionCore

final class ComposerSendRecoveryTests: XCTestCase {
    private func userMessage(_ id: String, text: String, queueId: String? = nil) -> Message {
        var message = Message(id: id, role: .user, kind: .text, at: 1)
        message.text = text
        message.queueId = queueId
        return message
    }

    private func attachment(_ name: String) -> PendingChatAttachment {
        PendingChatAttachment(name: name, mime: "text/plain", data: Data(name.utf8))
    }

    func testRestoredQueuedDraftReplacesAnEmptyDraft() {
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedDraft(current: "", restored: "ship it"),
            "ship it"
        )
    }

    func testRestoredQueuedDraftPutsTheRestoredTextFirst() {
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedDraft(current: "and this", restored: "ship it"),
            "ship it\n\nand this"
        )
    }

    func testRestoredQueuedDraftKeepsTheDraftWhenNothingWasRestored() {
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedDraft(current: "and this", restored: "   "),
            "and this"
        )
    }

    func testRestoredQueuedAttachmentsReturnEveryFileTheMessageCarried() {
        let first = attachment("first")
        let second = attachment("second")
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedAttachments(current: [], restored: [first, second]),
            [first, second]
        )
    }

    func testRestoredQueuedAttachmentsPutTheMessageFilesFirstWithoutDuplicates() {
        let sent = attachment("sent")
        let picked = attachment("picked")
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedAttachments(current: [picked, sent], restored: [sent]),
            [sent, picked]
        )
    }

    func testRestoredQueuedAttachmentsKeepTheShelfWhenTheMessageHadNoFiles() {
        let picked = attachment("picked")
        XCTAssertEqual(
            ComposerSendRecovery.restoredQueuedAttachments(current: [picked], restored: []),
            [picked]
        )
    }

    func testDoesNotRestoreWhenSendSucceeded() {
        XCTAssertFalse(
            ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: true,
                clientNonce: "local-1",
                sentText: "hello",
                priorUserMessageIDs: [],
                transcript: []
            )
        )
    }

    func testRestoresWhenSendFailedAndNothingLanded() {
        XCTAssertTrue(
            ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: false,
                clientNonce: "local-1",
                sentText: "hello",
                priorUserMessageIDs: [],
                transcript: []
            )
        )
    }

    func testDoesNotRestoreWhenTranscriptHasClientNonceOnQueueId() {
        let transcript = [userMessage("server-id", text: "hello", queueId: "local-1")]
        XCTAssertFalse(
            ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: false,
                clientNonce: "local-1",
                sentText: "hello",
                priorUserMessageIDs: [],
                transcript: transcript
            )
        )
    }

    func testDoesNotRestoreWhenNewUserRowMatchesSentText() {
        let prior = Set(["old-user"])
        let transcript = [
            userMessage("old-user", text: "hello"),
            userMessage("new-user", text: "run this"),
        ]
        XCTAssertFalse(
            ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: false,
                clientNonce: "local-9",
                sentText: "run this",
                priorUserMessageIDs: prior,
                transcript: transcript
            )
        )
    }

    func testStillRestoresWhenOlderRowHasSameText() {
        let prior = Set(["old-user"])
        let transcript = [userMessage("old-user", text: "hello")]
        XCTAssertTrue(
            ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: false,
                clientNonce: "local-2",
                sentText: "hello",
                priorUserMessageIDs: prior,
                transcript: transcript
            )
        )
    }

    func testSlashCommandDraftPreservesNonEmptyText() {
        XCTAssertEqual(ComposerSendRecovery.slashCommandDraft(from: "ship it"), "/ship it")
        XCTAssertEqual(ComposerSendRecovery.slashCommandDraft(from: "/tasks"), "/tasks")
        XCTAssertEqual(ComposerSendRecovery.slashCommandDraft(from: ""), "/")
        XCTAssertEqual(ComposerSendRecovery.slashCommandDraft(from: "   "), "/")
    }

    func testReassertComposerFocusAfterPlusDismissesWhenRequested() {
        XCTAssertTrue(
            ComposerSendRecovery.shouldReassertComposerFocusAfterPlusDismisses(
                wasShowingPlus: true,
                isShowingPlus: false,
                focusAfterDismiss: true
            )
        )
        XCTAssertFalse(
            ComposerSendRecovery.shouldReassertComposerFocusAfterPlusDismisses(
                wasShowingPlus: true,
                isShowingPlus: false,
                focusAfterDismiss: false
            )
        )
        XCTAssertFalse(
            ComposerSendRecovery.shouldReassertComposerFocusAfterPlusDismisses(
                wasShowingPlus: false,
                isShowingPlus: true,
                focusAfterDismiss: true
            )
        )
    }
}
