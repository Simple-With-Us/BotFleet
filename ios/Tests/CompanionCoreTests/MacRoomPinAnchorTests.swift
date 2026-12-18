import Foundation
import XCTest
@testable import CompanionCore

final class MacRoomPinAnchorTests: XCTestCase {
    func testOlderRoomWithNoPinEditingCapabilityStillHasAReadableAnchor() throws {
        let legacy = room()
        XCTAssertNil(legacy.supportsScopedMessagePins)
        let pin = try XCTUnwrap(MacRoomPinAnchor(target: target(), room: legacy))
        XCTAssertEqual(pin.messageID, "pinned-reply")
        XCTAssertNil(pin.message(in: [row("newer-reply")]))
        XCTAssertEqual(pin.message(in: [row("newer-reply"), row("pinned-reply")])?.id, pin.messageID)
    }

    func testChangingHostConnectionRoomThreadOrPinInvalidatesTheAnchor() throws {
        let host = MacComposerHost.nativeThisMac
        let connection = UUID()
        let active = target(host: host, generation: connection)
        let original = try XCTUnwrap(MacRoomPinAnchor(target: active, room: room()))
        let server = MacComposerHost.server(recordID: "saved", hostID: "server", origin: URL(string: "https://example.test")!)
        XCTAssertNotEqual(MacRoomPinAnchor(target: target(host: server, generation: connection), room: room()), original)
        XCTAssertNotEqual(MacRoomPinAnchor(target: target(host: host, generation: UUID()), room: room()), original)

        var changed = room()
        changed.pinnedMessageId = "replacement"
        XCTAssertNotEqual(MacRoomPinAnchor(target: active, room: changed), original)
        changed.pinnedMessageId = nil
        XCTAssertNil(MacRoomPinAnchor(target: active, room: changed))
        changed = room()
        changed.threadId = "new-conversation"
        XCTAssertNil(MacRoomPinAnchor(target: active, room: changed))
        changed = room()
        changed.id = "different-room"
        XCTAssertNil(MacRoomPinAnchor(target: active, room: changed))
    }

    func testOffPageContextRequiresExactlyOneEligiblePinnedRowInABoundedWindow() throws {
        let pin = try XCTUnwrap(MacRoomPinAnchor(target: target(), room: room()))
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
        let oversized = (0..<MacRoomPinAnchor.contextLimit).map { row("neighbor-\($0)") } + [pinned]
        XCTAssertNil(pin.context(in: ThreadPage(messages: oversized, hasMore: true)))
        let window = [row("earlier-reply"), pinned, row("newer-reply")]
        XCTAssertEqual(pin.context(in: ThreadPage(messages: window, hasMore: true)), window)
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
