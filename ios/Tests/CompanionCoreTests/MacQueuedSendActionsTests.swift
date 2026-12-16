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
