import Foundation
import XCTest
@testable import CompanionCore

final class MacFleetSearchOrderTests: XCTestCase {
    func testEmptySwitcherUsesPinnedAndRecentVisibleRosterOrder() throws {
        var state = CompanionState()
        state.hydrate(Fleet(bots: [
            try bot("quiet", "Quiet", createdAt: 20),
            try bot("pinned", "Pinned", createdAt: 1, pinned: true),
            try bot("older", "Older", createdAt: 2),
            try bot("hidden", "Hidden", createdAt: 2_000, hidden: true),
        ], groups: [
            room("old-room", "Old Room", createdAt: 3),
            room("peer", "Peer Chat", createdAt: 99, dm: true),
            room("new-room", "New Room", createdAt: 4),
        ]))
        state.messages["older-thread"] = [Message(id: "recent-reply", role: .bot, kind: .text, at: 200)]
        XCTAssertEqual(MacFleetSearchOrder.chats(in: state, matching: "  \n").map(\.id), [
            .bot("pinned"), .bot("older"), .bot("quiet"),
            .room("new-room"), .room("old-room"), .room("peer"),
        ])
    }

    func testTypedSearchRanksExactThenPrefixThenSubstringAcrossChats() throws {
        var state = CompanionState()
        state.hydrate(Fleet(bots: [
            try bot("substring", "The Cafe", pinned: true),
            try bot("older-prefix", "Café Maps", createdAt: 2),
            try bot("newer-prefix", "Café Reports", createdAt: 10),
            try bot("hidden", "CAFÉ", createdAt: 10_000, hidden: true),
        ], groups: [
            room("exact", "Café", createdAt: 1),
            room("peer-prefix", "Cafe Peer", createdAt: 99, dm: true),
        ]))
        XCTAssertEqual(MacFleetSearchOrder.chats(in: state, matching: " cAFE ").map(\.id), [
            .room("exact"), .bot("newer-prefix"), .bot("older-prefix"), .room("peer-prefix"), .bot("substring"),
        ])
        XCTAssertTrue(MacFleetSearchOrder.chats(in: state, matching: "no name matches").isEmpty)
    }

    func testBrowsingShowsAllVisibleRowsAndRejectsDuplicateOwnerIDs() throws {
        var state = CompanionState()
        let visible = try (0..<40).map { try bot("bot-\($0)", "Topic \($0)") }
        state.hydrate(Fleet(bots: visible + [
            try bot("duplicated", "Another Topic"),
            try bot("duplicated", "Hidden Duplicate", hidden: true),
        ], groups: []))
        XCTAssertEqual(MacFleetSearchOrder.chats(in: state, matching: "").count, 40)
        XCTAssertEqual(MacFleetSearchOrder.chats(in: state, matching: "topic").count, 30)
        XCTAssertTrue(MacFleetSearchOrder.chats(in: state, matching: "Another Topic").isEmpty)
    }

    func testKeySelectionWrapsAndPreservesCurrentIdentityAsHitsArrive() {
        let names = ["bot", "room"]
        XCTAssertEqual(MacFleetSearchOrder.selection(nil, in: names), "bot")
        XCTAssertEqual(MacFleetSearchOrder.move(nil, in: names, toward: .next), "room")
        XCTAssertEqual(MacFleetSearchOrder.move("room", in: names, toward: .next), "bot")
        XCTAssertEqual(MacFleetSearchOrder.move("bot", in: names, toward: .previous), "room")
        let withHit = ["bot", "room", "hit"]
        XCTAssertEqual(MacFleetSearchOrder.selection("room", in: withHit), "room")
        XCTAssertEqual(MacFleetSearchOrder.move("room", in: withHit, toward: .next), "hit")
        XCTAssertEqual(MacFleetSearchOrder.selection("old-query-hit", in: names), "bot")
        XCTAssertNil(MacFleetSearchOrder.move("old-query-hit", in: [], toward: .next))
    }

    func testMessageKeysStayExactAndKeepTheHostOrdering() {
        let first = hit("thread-one", "same")
        let second = hit("thread-two", "same")
        let composed = hit("thread-two", "\u{E9}")
        let decomposed = hit("thread-two", "e\u{301}")
        XCTAssertNotEqual(MacFleetSearchOrder.MessageKey(composed), MacFleetSearchOrder.MessageKey(decomposed))
        let input = [second, first, composed, decomposed]
        XCTAssertEqual(MacFleetSearchOrder.uniqueMessages(input).map(MacFleetSearchOrder.MessageKey.init),
                       input.map(MacFleetSearchOrder.MessageKey.init))
        var duplicate = first
        duplicate.snippet = "Different preview of the same row"
        XCTAssertEqual(MacFleetSearchOrder.uniqueMessages([second, first, duplicate]), [second])
    }

    private func bot(
        _ id: String, _ name: String, createdAt: Double = 1, pinned: Bool = false, hidden: Bool = false
    ) throws -> Bot {
        let payload: [String: Any] = [
            "id": id, "threadId": "\(id)-thread", "name": name, "title": "", "description": "",
            "notifications": false, "color": "blue", "unread": false, "createdAt": createdAt,
            "modelSelection": ["instanceId": "fixture", "model": "fixture"], "pinned": pinned, "hidden": hidden,
        ]
        return try JSONDecoder().decode(Bot.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    private func room(_ id: String, _ name: String, createdAt: Double, dm: Bool = false) -> Room {
        Room(id: id, threadId: "\(id)-thread", name: name, memberIds: [],
             defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: createdAt, dm: dm)
    }

    private func hit(_ threadID: String, _ messageID: String) -> SearchHit {
        SearchHit(threadId: threadID, messageId: messageID, at: 1, role: .bot, kind: .text,
                  snippet: "fixture", matchStart: 0, matchLength: 7, botId: "bot-a", name: "Fixture", onActivePath: true)
    }
}
