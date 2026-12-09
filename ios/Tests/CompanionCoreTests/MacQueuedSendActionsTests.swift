import XCTest
@testable import CompanionCore

final class MacQueuedSendActionsTests: XCTestCase {
    func testAQueuedLineOffersSteerEditAndCancelInThatOrder() {
        let context = MacQueuedSendActionContext(text: "ship it", isBot: true, hasHarness: true)
        XCTAssertEqual(context.availableActions, [.steer, .edit, .cancel])
    }

    func testTheLabelsAreTheOnesThePhoneAndTheDesktopUse() {
        XCTAssertEqual(MacQueuedSendAction.steer.title, "Steer")
        XCTAssertEqual(MacQueuedSendAction.edit.title, "Edit")
        XCTAssertEqual(MacQueuedSendAction.cancel.title, "Cancel")
        XCTAssertEqual(MacQueuedSendAction.steer.accessibilityLabel, "Steer Now")
        XCTAssertEqual(MacQueuedSendAction.edit.accessibilityLabel, "Edit Queued Message")
        XCTAssertEqual(MacQueuedSendAction.cancel.accessibilityLabel, "Cancel Queued Message")
    }

    func testARoomQueueOffersSteerOnly() {
        // Only a bot's queue lives on the host, so a room's queued line
        // cannot be taken back.
        let context = MacQueuedSendActionContext(text: "ship it", isBot: false, hasHarness: true)
        XCTAssertEqual(context.availableActions, [.steer])
    }

    func testAWindowWithNoHarnessOffersNothing() {
        let context = MacQueuedSendActionContext(text: "ship it", isBot: true, hasHarness: false)
        XCTAssertTrue(context.availableActions.isEmpty)
    }

    func testTheQueuedTextIsCarriedOnTheContext() {
        let context = MacQueuedSendActionContext(text: "ship it", isBot: true, hasHarness: true)
        XCTAssertEqual(context.text, "ship it")
    }
}
