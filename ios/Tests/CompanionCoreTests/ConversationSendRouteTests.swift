// Where a message typed into another conversation of a bot goes (BF-2726).
import XCTest
@testable import CompanionCore

final class ConversationSendRouteTests: XCTestCase {
    func testWhileTheBotWorksTheMessageIsQueuedOnTheConversationOnScreen() {
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: true, busy: true), .perContext)
    }

    func testWhenTheBotIsIdleTheConversationOnScreenBecomesTheActiveOneFirst() {
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: true, busy: false), .switchThenSend)
    }

    func testTheNativeEngineCanSendNothingFromAnotherConversation() {
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: false, busy: false), .readOnly)
    }

    func testTheMacWindowUsesTheSameRule() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: true), .perContext)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: false), .switchThenSend)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: false), .readOnly)
    }
}
