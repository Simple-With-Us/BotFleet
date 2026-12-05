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

    func testAnIdleNativeCompanionSendsDirectlyWithoutSwitchingTasks() throws {
        var state = CompanionState()
        let advertised = try JSONDecoder().decode(
            Fleet.self, from: Data(#"{"supportsDirectConversationSend":true,"nativeChatTextOnly":true}"#.utf8)
        )
        XCTAssertTrue(advertised.nativeChatTextOnly)
        state.hydrate(advertised)
        XCTAssertEqual(
            ConversationSendRoute.route(
                hasHarness: true, busy: false,
                supportsDirectConversationSend: state.supportsDirectConversationSend
            ),
            .perContext
        )

        let retained = try JSONDecoder().decode(Fleet.self, from: Data(#"{"bots":[],"groups":[]}"#.utf8))
        XCTAssertFalse(retained.nativeChatTextOnly)
        state.hydrate(retained)
        XCTAssertEqual(
            ConversationSendRoute.route(
                hasHarness: true, busy: false,
                supportsDirectConversationSend: state.supportsDirectConversationSend
            ),
            .switchThenSend
        )
    }

    func testTheMacWindowUsesTheSameRule() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: true), .perContext)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: false), .switchThenSend)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: false), .readOnly)
    }
}
