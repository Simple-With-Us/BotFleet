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

    func testRecordingOrSteeringCanSwitchOnlyAnIdleBotEvenWithDirectSend() {
        XCTAssertEqual(ConversationSendRoute.route(
            hasHarness: true, busy: false, supportsDirectConversationSend: true,
            requiresActiveConversation: true
        ), .switchThenSend)
        XCTAssertEqual(ConversationSendRoute.route(
            hasHarness: true, busy: true, supportsDirectConversationSend: true,
            requiresActiveConversation: true
        ), .readOnly)
    }

    func testTheNativeEngineCanSendNothingFromAnotherConversation() {
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(ConversationSendRoute.route(hasHarness: false, busy: false), .readOnly)
    }

    func testOnlyAdvertisedDirectSendChangesAnIdleConversationRoute() throws {
        let native = try JSONDecoder().decode(
            Fleet.self, from: Data(#"{"supportsDirectConversationSend":true,"nativeChatTextOnly":true}"#.utf8)
        )
        XCTAssertTrue(native.nativeChatTextOnly)
        XCTAssertEqual(ConversationSendRoute.route(
            hasHarness: true, busy: false, supportsDirectConversationSend: native.supportsDirectConversationSend
        ), .perContext)
        XCTAssertEqual(ConversationSendRoute.route(
            hasHarness: false, busy: false, supportsDirectConversationSend: native.supportsDirectConversationSend
        ), .readOnly)
    }

    func testLegacyAndIndependentlyAdvertisedCapabilities() throws {
        for payload in [
            #"{"bots":[],"groups":[]}"#,
            #"{"supportsDirectConversationSend":false,"nativeChatTextOnly":false}"#,
            #"{"supportsDirectConversationSend":null,"nativeChatTextOnly":"unknown"}"#
        ] {
            let fleet = try JSONDecoder().decode(Fleet.self, from: Data(payload.utf8))
            XCTAssertFalse(fleet.supportsDirectConversationSend)
            XCTAssertFalse(fleet.nativeChatTextOnly)
            XCTAssertEqual(ConversationSendRoute.route(
                hasHarness: true, busy: true, supportsDirectConversationSend: fleet.supportsDirectConversationSend
            ), .perContext)
            XCTAssertEqual(ConversationSendRoute.route(
                hasHarness: true, busy: false, supportsDirectConversationSend: fleet.supportsDirectConversationSend
            ), .switchThenSend)
        }
        let directWithMedia = try JSONDecoder().decode(
            Fleet.self, from: Data(#"{"supportsDirectConversationSend":true}"#.utf8)
        )
        XCTAssertTrue(directWithMedia.supportsDirectConversationSend)
        XCTAssertFalse(directWithMedia.nativeChatTextOnly)
        let textOnly = try JSONDecoder().decode(Fleet.self, from: Data(#"{"nativeChatTextOnly":true}"#.utf8))
        XCTAssertFalse(textOnly.supportsDirectConversationSend)
        XCTAssertTrue(textOnly.nativeChatTextOnly)
    }

    func testTheMacWindowUsesTheSameRule() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: true), .perContext)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: false), .switchThenSend)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: false), .readOnly)
    }
}
