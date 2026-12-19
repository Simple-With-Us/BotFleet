import Foundation
import XCTest
@testable import CompanionCore

final class MacQueuedSendActionsTests: XCTestCase {
    private let generation = UUID()
    private let entry = QueuedSend(queueId: "queue-a", text: "Wait for the requested conversation")

    private func conversation(
        _ destination: MacComposerDestination = .bot("bot-a"), thread: String = "thread-a",
        host: MacComposerHost? = nil, generation: UUID? = nil
    ) throws -> MacComposerTarget {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        return MacComposerTarget(generation: generation ?? self.generation, address: MacComposerDraftAddress(
            host: host ?? .thisMac(origin: origin), destination: destination, threadId: thread
        ))
    }

    func testOnlyExactRowOperationsAreShownInTheRow() {
        XCTAssertEqual(MacQueuedSendAction.allCases, [.edit, .cancel])
        XCTAssertEqual(MacQueuedSendAction.edit.title, "Edit")
        XCTAssertEqual(MacQueuedSendAction.cancel.title, "Cancel")
        XCTAssertEqual(MacQueuedSendAction.edit.accessibilityLabel, "Edit Queued Message")
        XCTAssertEqual(MacQueuedSendAction.cancel.accessibilityLabel, "Cancel Queued Message")
    }

    func testRowActionRejectsStaleWrongOwnerAndDuplicateQueueTargets() throws {
        let original = try conversation()
        let target = try XCTUnwrap(MacQueuedSendTarget(conversation: original, entry: entry))
        let otherQueue = QueuedSend(queueId: "queue-b", text: entry.text)
        XCTAssertEqual(target.botID, "bot-a")
        XCTAssertEqual(target.queueID, "queue-a")
        XCTAssertEqual(target.entry(whileShowing: original, in: [otherQueue, entry]), entry)
        XCTAssertNil(target.entry(whileShowing: original, in: [otherQueue]))
        XCTAssertNil(target.entry(whileShowing: original, in: [entry, entry]))
        XCTAssertNil(target.entry(whileShowing: try conversation(.bot("bot-b")), in: [entry]))
        XCTAssertNil(target.entry(whileShowing: try conversation(thread: "retained"), in: [entry]))
        XCTAssertNil(target.entry(whileShowing: try conversation(generation: UUID()), in: [entry]))
        let foreign = try XCTUnwrap(URL(string: "https://second-fixture.invalid"))
        XCTAssertNil(target.entry(whileShowing: try conversation(host: .thisMac(origin: foreign)), in: [entry]))
        XCTAssertNil(target.entry(whileShowing: nil, in: [entry]))
    }

    func testRoomAndNativeQueuesCannotUseBotCancellation() throws {
        XCTAssertNil(MacQueuedSendTarget(conversation: try conversation(.room("room-a")), entry: entry))
        XCTAssertNil(MacQueuedSendTarget(conversation: try conversation(host: .nativeThisMac), entry: entry))
        var unconfirmed = entry
        unconfirmed.delivery = .unconfirmed
        XCTAssertNil(MacQueuedSendTarget(conversation: try conversation(), entry: unconfirmed))
    }

    func testFileOnlyQueueLabelsDoNotExposeWireTagsOrDependOnACaption() throws {
        let file = PendingChatAttachment(name: "private/Report.txt", mime: "text/plain", data: Data([1]))
        var row = QueuedSend(queueId: "file-only", text: "", attachments: [file])
        XCTAssertEqual(MacQueuedSendReview.rowLabel(for: row), "1 attachment")
        row.text = "<attached-file path=\"/private/Report.txt\" />"
        row.rawText = " \n\t"
        row.attachments.append(.init(name: "Notes.txt", mime: "text/plain", data: Data([2])))
        XCTAssertEqual(MacQueuedSendReview.rowLabel(for: row), "2 attachments")
        row.rawText = "\n  A literal [link](https://fixture.invalid)"
        XCTAssertEqual(MacQueuedSendReview.rowLabel(for: row), "A literal [link](https://fixture.invalid)")
        let target = try conversation(.room("room-a"))
        let review = try XCTUnwrap(MacQueuedSendReview(conversation: target, entry: row))
        XCTAssertEqual(review.text, row.rawText)
        XCTAssertEqual(review.attachmentDisplayNames, ["Report.txt", "Notes.txt"])
    }

    func testReviewKeepsFullDraftAndOnlyAttachmentDisplayNames() throws {
        let body = String(repeating: "Review this paragraph. 📝\n", count: 250)
            + "[A literal link](https://fixture.invalid)\nEnd of message.\n"
        let queued = QueuedSend(
            queueId: "queue-long", text: "wire prompt with attachment markers", rawText: body,
            attachments: [
                .init(name: "Report.pdf", mime: "application/pdf", data: Data([1])),
                .init(name: "fixture/Diagram.png", mime: "image/png", data: Data([2])),
            ]
        )
        let current = try conversation()
        let review = try XCTUnwrap(MacQueuedSendReview(conversation: current, entry: queued))
        XCTAssertTrue(review.text.utf8.elementsEqual(body.utf8))
        XCTAssertEqual(review.attachmentDisplayNames, ["Report.pdf", "Diagram.png"])
        XCTAssertTrue(review.isCurrent(whileShowing: current, entries: [queued]))
        XCTAssertEqual(MacQueuedSendReview(conversation: current, entry: entry)?.text, entry.text)
    }

    func testHostedRoomReviewIsReadOnlyAndBoundToOneLiveReceipt() throws {
        let room = try conversation(.room("room-a"))
        let review = try XCTUnwrap(MacQueuedSendReview(conversation: room, entry: entry))
        XCTAssertEqual(review.text, entry.text)
        XCTAssertTrue(review.isCurrent(whileShowing: room, entries: [entry]))
        XCTAssertNil(MacQueuedSendTarget(conversation: room, entry: entry))
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(.bot("room-a")), entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(.room("room-b")), entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: room, entries: [entry, entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: room, entries: []))
        XCTAssertNil(MacQueuedSendReview(conversation: try conversation(.room("room-a"), host: .nativeThisMac), entry: entry))
        XCTAssertNil(MacQueuedSendReview(conversation: try conversation(.room("")), entry: entry))
    }

    func testReviewRejectsMissingRetiredOrChangedDraft() throws {
        let current = try conversation()
        let queued = QueuedSend(
            queueId: "queue-a", text: "wire", rawText: "Cafe\u{301}",
            attachments: [.init(name: "Report.txt", mime: "text/plain", data: Data([1]))]
        )
        let review = try XCTUnwrap(MacQueuedSendReview(conversation: current, entry: queued))
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: []))
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [queued, queued]))

        var changed = queued
        changed.queued = false
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.delivery = .unconfirmed
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.at += 1
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.clientNonce = "replacement"
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.text = "different wire prompt"
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.rawText = "Café"
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
        changed = queued
        changed.attachments[0].name = "Edited.txt"
        XCTAssertFalse(review.isCurrent(whileShowing: current, entries: [changed]))
    }

    func testReviewRejectsAnotherConversationHostOrGeneration() throws {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let hosted = MacComposerHost.server(recordID: "record", hostID: "Cafe\u{301}", origin: origin)
        let current = try conversation(host: hosted)
        let review = try XCTUnwrap(MacQueuedSendReview(conversation: current, entry: entry))
        XCTAssertTrue(review.isCurrent(whileShowing: current, entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: nil, entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(.bot("bot-b"), host: hosted), entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(thread: "other", host: hosted), entries: [entry]))
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(host: hosted, generation: UUID()), entries: [entry]))
        let foreign = MacComposerHost.server(recordID: "record", hostID: "Café", origin: origin)
        XCTAssertFalse(review.isCurrent(whileShowing: try conversation(host: foreign), entries: [entry]))
    }

    func testStopIsAvailableForTheExactRunningBotOrRoomConversation() throws {
        for owner in [MacComposerDestination.bot("bot-a"), .room("room-a")] {
            let original = try conversation(owner)
            let stop = try XCTUnwrap(MacQueuedThreadStopTarget(
                conversation: original, entries: [entry], runningThreadID: "thread-a"
            ))
            XCTAssertTrue(stop.isCurrent(whileShowing: original, entries: [entry], runningThreadID: "thread-a"))
            XCTAssertFalse(stop.isCurrent(whileShowing: original, entries: [], runningThreadID: "thread-a"))
            XCTAssertFalse(stop.isCurrent(whileShowing: original, entries: [entry], runningThreadID: "thread-b"))
            XCTAssertFalse(stop.isCurrent(
                whileShowing: try conversation(owner, generation: UUID()), entries: [entry], runningThreadID: "thread-a"
            ))
        }

        let retained = try conversation(thread: "retained")
        XCTAssertNil(MacQueuedThreadStopTarget(conversation: retained, entries: [entry], runningThreadID: "thread-a"))
        XCTAssertNotNil(MacQueuedThreadStopTarget(conversation: retained, entries: [entry], runningThreadID: "retained"))
        XCTAssertNil(MacQueuedThreadStopTarget(
            conversation: try conversation(host: .nativeThisMac), entries: [entry], runningThreadID: "thread-a"
        ))
    }
}
