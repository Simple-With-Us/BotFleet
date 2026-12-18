import Foundation
import XCTest
@testable import CompanionCore

final class MacMessagePinAnchorTests: XCTestCase {
    func testOlderRoomWithNoPinEditingCapabilityStillHasAReadableAnchor() throws {
        let legacy = room()
        XCTAssertNil(legacy.supportsScopedMessagePins)
        let pin = try XCTUnwrap(MacMessagePinAnchor(target: target(), room: legacy))
        XCTAssertEqual(pin.messageID, "pinned-reply")
        XCTAssertNil(pin.message(in: [row("newer-reply")]))
        XCTAssertEqual(pin.message(in: [row("newer-reply"), row("pinned-reply")])?.id, pin.messageID)
    }

    func testChangingHostConnectionRoomThreadOrPinInvalidatesTheAnchor() throws {
        let host = MacComposerHost.nativeThisMac
        let connection = UUID()
        let active = target(host: host, generation: connection)
        let original = try XCTUnwrap(MacMessagePinAnchor(target: active, room: room()))
        let server = MacComposerHost.server(recordID: "saved", hostID: "server", origin: URL(string: "https://example.test")!)
        XCTAssertNotEqual(MacMessagePinAnchor(target: target(host: server, generation: connection), room: room()), original)
        XCTAssertNotEqual(MacMessagePinAnchor(target: target(host: host, generation: UUID()), room: room()), original)

        var changed = room()
        changed.pinnedMessageId = "replacement"
        XCTAssertNotEqual(MacMessagePinAnchor(target: active, room: changed), original)
        changed.pinnedMessageId = nil
        XCTAssertNil(MacMessagePinAnchor(target: active, room: changed))
        changed = room()
        changed.threadId = "new-conversation"
        XCTAssertNil(MacMessagePinAnchor(target: active, room: changed))
        changed = room()
        changed.id = "different-room"
        XCTAssertNil(MacMessagePinAnchor(target: active, room: changed))
    }

    func testOffPageContextRequiresExactlyOneEligiblePinnedRowInABoundedWindow() throws {
        let pin = try XCTUnwrap(MacMessagePinAnchor(target: target(), room: room()))
        let pinned = row("pinned-reply")
        var queued = pinned
        queued.queued = true
        var options = pinned
        options.kind = .options
        var blank = pinned
        blank.text = " \n"

        for rows in [[row("newer-reply")], [pinned, pinned], [queued], [options], [blank]] {
            XCTAssertNil(pin.context(in: ThreadPage(messages: rows, hasMore: true)))
        }
        let oversized = (0..<MacMessagePinAnchor.contextLimit).map { row("neighbor-\($0)") } + [pinned]
        XCTAssertNil(pin.context(in: ThreadPage(messages: oversized, hasMore: true)))
        let window = [row("earlier-reply"), pinned, row("newer-reply")]
        XCTAssertEqual(pin.context(in: ThreadPage(messages: window, hasMore: true)), window)
    }

    func testNativeBotPinRequiresTheWritableMainConversationAndExactOwner() throws {
        let botJSON = """
        {"id":"bot-a","threadId":"conversation-a","name":"Bot","title":"","description":"",
        "notifications":false,"color":"","unread":false,"modelSelection":{"instanceId":"native","model":"test"},
        "createdAt":0,"pinnedMessageId":"pinned-reply","supportsScopedMessagePins":true}
        """
        var bot = try JSONDecoder().decode(Bot.self, from: Data(botJSON.utf8))
        let generation = UUID()
        func botTarget(
            host: MacComposerHost = .nativeThisMac, botID: String = "bot-a", thread: String = "conversation-a",
            connection: UUID? = nil
        ) -> MacComposerTarget {
            .init(generation: connection ?? generation, address: .init(host: host, destination: .bot(botID), threadId: thread))
        }

        let native = botTarget()
        let pin = try XCTUnwrap(MacMessagePinAnchor(target: native, nativeBot: bot))
        XCTAssertEqual(pin.messageID, "pinned-reply")
        XCTAssertNotEqual(MacMessagePinAnchor(target: botTarget(connection: UUID()), nativeBot: bot), pin)
        XCTAssertNil(MacMessagePinAnchor(target: botTarget(host: .thisMac(origin: HostRecord.thisMac.origin.url)), nativeBot: bot))
        XCTAssertNil(MacMessagePinAnchor(target: botTarget(thread: "retained-thread"), nativeBot: bot))
        XCTAssertNil(MacMessagePinAnchor(target: botTarget(botID: "different-bot"), nativeBot: bot))

        bot.pinnedMessageId = "replacement"
        XCTAssertNotEqual(MacMessagePinAnchor(target: native, nativeBot: bot), pin)
        bot.supportsScopedMessagePins = nil
        XCTAssertFalse(MacMessagePinAnchor.isWritableNativeBotMain(target: native, bot: bot))
        bot.supportsScopedMessagePins = true
        var main = BotTask(threadId: bot.threadId, title: "Main", createdAt: 0)
        main.archivedAt = 1
        bot.tasks = [main]
        XCTAssertNil(MacMessagePinAnchor(target: native, nativeBot: bot))
        bot.tasks = nil
        bot.hidden = true
        XCTAssertNil(MacMessagePinAnchor(target: native, nativeBot: bot))
    }

    private func target(host: MacComposerHost = .nativeThisMac, generation: UUID = UUID()) -> MacComposerTarget {
        .init(generation: generation, address: .init(host: host, destination: .room("room-a"), threadId: "conversation-a"))
    }

    private func room() -> Room {
        Room(id: "room-a", threadId: "conversation-a", name: "Team", memberIds: [],
             defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1,
             pinnedMessageId: "pinned-reply")
    }

    private func row(_ id: String) -> Message {
        Message(id: id, role: .bot, kind: .text, at: 1, text: "A saved reply")
    }
}
