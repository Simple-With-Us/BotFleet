import Foundation
import XCTest
@testable import CompanionCore

final class WidgetChatDestinationTests: XCTestCase {
    func testLocalDestinationRoundTripsInTheDocumentedSaveOrder() throws {
        let destination = try XCTUnwrap(WidgetChatDestination(
            botID: "bot_1", threadID: "thread-2", localPairingID: "localPairing"
        ))

        XCTAssertEqual(destination.saved, ["localPairing", "bot_1", "thread-2"])
        XCTAssertEqual(WidgetChatDestination(saved: destination.saved), destination)
        XCTAssertTrue(destination.matches(local: "localPairing", authenticatedDeviceID: nil))
        XCTAssertFalse(destination.matches(local: "otherPairing", authenticatedDeviceID: nil))
    }

    func testSavedValuesMustHaveExactlyThreeValidRouteIDs() {
        XCTAssertNil(WidgetChatDestination(saved: nil))
        XCTAssertNil(WidgetChatDestination(saved: []))
        XCTAssertNil(WidgetChatDestination(saved: ["pair", "bot", "thread", "extra"]))
        XCTAssertNil(WidgetChatDestination(saved: ["pair", "bad/bot", "thread"]))
        XCTAssertNil(WidgetChatDestination(botID: "bot", threadID: "thread", localPairingID: ""))
    }

    func testRouteIDAndLocalPairingByteLimitsAreEnforced() throws {
        XCTAssertNotNil(WidgetChatDestination(botID: String(repeating: "b", count: 256), threadID: "t", localPairingID: "p"))
        XCTAssertNil(WidgetChatDestination(botID: String(repeating: "b", count: 257), threadID: "t", localPairingID: "p"))
        XCTAssertNotNil(WidgetChatDestination(botID: "b", threadID: "t", localPairingID: String(repeating: "p", count: 250)))
        XCTAssertNil(WidgetChatDestination(botID: "b", threadID: "t", localPairingID: String(repeating: "p", count: 251)))
        XCTAssertNotNil(WidgetChatDestination.activity(try XCTUnwrap(URL(string:
            "botfleet://activity-chat?bot=b&thread=t&pairing=" + String(repeating: "r", count: 256)
        ))))
        XCTAssertNil(WidgetChatDestination.activity(try XCTUnwrap(URL(string:
            "botfleet://activity-chat?bot=b&thread=t&pairing=" + String(repeating: "r", count: 257)
        ))))
    }

    func testWidgetAndHomeURLsAcceptBothSchemesButHomeHasNoExtraURLParts() throws {
        for scheme in ["botfleet", "botfleet-ios"] {
            let home = try XCTUnwrap(URL(string: "\(scheme)://home-chat"))
            let activity = try XCTUnwrap(URL(string: "\(scheme)://activity-chat?bot=b&thread=t&pairing=local:p"))
            XCTAssertTrue(WidgetChatDestination.isWidgetURL(home))
            XCTAssertTrue(WidgetChatDestination.isWidgetURL(activity))
            XCTAssertTrue(WidgetChatDestination.isHomeURL(home))
            XCTAssertNotNil(WidgetChatDestination.activity(activity))
        }

        for invalid in [
            "botfleet://user@home-chat", "botfleet://user:pass@home-chat", "botfleet://home-chat:80",
            "botfleet://home-chat/path", "botfleet://home-chat?bot=b", "botfleet://home-chat#fragment",
            "https://home-chat", "botfleet://other"
        ] {
            let url = try XCTUnwrap(URL(string: invalid))
            XCTAssertFalse(WidgetChatDestination.isHomeURL(url), invalid)
        }
    }

    func testActivityURLRequiresExactlyThreeUniqueNamedValuesAndValidScope() throws {
        for invalid in [
            "botfleet://activity-chat?bot=b&thread=t",
            "botfleet://activity-chat?bot=b&thread=t&pairing=p&extra=x",
            "botfleet://activity-chat?bot=b&bot=c&thread=t&pairing=p",
            "botfleet://activity-chat?bot=b&thread=t&pairing=p&pairing=q",
            "botfleet://activity-chat?bot=b%2Fbad&thread=t&pairing=p",
            "botfleet://activity-chat?bot=b&thread=t&pairing=local:",
            "botfleet://activity-chat/path?bot=b&thread=t&pairing=p",
            "botfleet://user@activity-chat?bot=b&thread=t&pairing=p",
            "botfleet://activity-chat:80?bot=b&thread=t&pairing=p"
        ] {
            XCTAssertNil(WidgetChatDestination.activity(try XCTUnwrap(URL(string: invalid))), invalid)
        }
    }

    func testRemoteActivityAliasMatchesAuthenticatedDeviceButIsNeverSaved() throws {
        let destination = try XCTUnwrap(WidgetChatDestination.activity(URL(string:
            "botfleet-ios://activity-chat?bot=bot&thread=thread&pairing=device_1"
        )!))

        XCTAssertNil(destination.saved)
        XCTAssertFalse(destination.matches(local: "device_1", authenticatedDeviceID: nil))
        XCTAssertFalse(destination.matches(local: "other", authenticatedDeviceID: "device_2"))
        XCTAssertTrue(destination.matches(local: "local", authenticatedDeviceID: "device_1"))
    }

    func testDestinationOwnsOnlyTheMatchingVisibleBotAndExistingTask() throws {
        let fixtureURL = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        let fleet = try JSONDecoder().decode(Fleet.self, from: Data(contentsOf: fixtureURL))
        var bot = try XCTUnwrap(fleet.bots.first)
        let threadID = try XCTUnwrap(bot.tasks?.first?.threadId)
        // The fixture only has the main task. Turn it into a retained thread.
        bot.threadId = "new-main"
        let destination = try XCTUnwrap(WidgetChatDestination(
            botID: bot.id, threadID: threadID, localPairingID: "fixturePairing"
        ))

        XCTAssertTrue(destination.owns(bot))
        var wrongBot = bot
        wrongBot.id = "another-bot"
        XCTAssertFalse(destination.owns(wrongBot))
        var hidden = bot
        hidden.hidden = true
        XCTAssertFalse(destination.owns(hidden))
        var archived = bot
        archived.tasks?[0].archivedAt = 123
        XCTAssertFalse(destination.owns(archived))
        var removedTask = bot
        removedTask.tasks = bot.tasks?.filter { $0.threadId != threadID }
        XCTAssertFalse(destination.owns(removedTask))
    }
}
