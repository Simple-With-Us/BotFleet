import Foundation
import XCTest
@testable import CompanionCore

private func makeBot(id: String, section: String? = nil) throws -> Bot {
    var object: [String: Any] = [
        "id": id, "threadId": "thread-\(id)", "name": id, "title": "", "description": "",
        "notifications": true, "color": "blue", "unread": false,
        "modelSelection": ["instanceId": "claude", "model": "default"], "createdAt": 1,
    ]
    if let section { object["section"] = section }
    return try JSONDecoder().decode(Bot.self, from: JSONSerialization.data(withJSONObject: object))
}

final class BotListSortTests: XCTestCase {
    func testModeParsesTheConfigValueAndDefaultsToRecent() {
        XCTAssertEqual(BotListSortMode(configValue: "manual"), .manual)
        XCTAssertEqual(BotListSortMode(configValue: "recent"), .recent)
        XCTAssertEqual(BotListSortMode(configValue: nil), .recent)
        XCTAssertEqual(BotListSortMode(configValue: "alphabetical"), .recent)
    }

    func testManualOrderPutsNamedBotsFirstAndKeepsTheRestInPlace() throws {
        let bots = try ["a", "b", "c", "d"].map { try makeBot(id: $0) }
        let ordered = BotListOrdering.manuallyOrdered(bots, order: ["c", "a", "gone"])
        XCTAssertEqual(ordered.map(\.id), ["c", "a", "b", "d"])
    }

    func testManualPlacementAppliesInsideSectionsWithoutMovingThem() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [
                try makeBot(id: "a", section: "Work"),
                try makeBot(id: "b", section: "Work"),
                try makeBot(id: "c", section: "Home"),
            ],
            rooms: [],
            order: ["Home", "Work"],
            manualBotOrder: ["b", "a", "c"]
        )
        XCTAssertEqual(groups.map(\.title), ["Home", "Work"])
        XCTAssertEqual(groups.last?.bots.map(\.id), ["b", "a"])
    }

    func testOrderAfterMoveSplicesTheGroupSlice() {
        let next = BotListOrdering.orderAfterMove(
            displayedIds: ["a", "b", "c", "d"],
            groupIds: ["b", "c"],
            from: IndexSet(integer: 1),
            to: 0
        )
        XCTAssertEqual(next, ["a", "c", "b", "d"])
    }

    func testOrderAfterDropTakesTheTargetsPlace() {
        let next = BotListOrdering.orderAfterDrop(
            displayedIds: ["a", "b", "c", "d"],
            groupIds: ["a", "b", "c", "d"],
            draggedId: "d",
            targetId: "b"
        )
        XCTAssertEqual(next, ["a", "d", "b", "c"])
        // A drop on itself, or outside the group, changes nothing.
        XCTAssertEqual(
            BotListOrdering.orderAfterDrop(displayedIds: ["a"], groupIds: ["a"], draggedId: "a", targetId: "a"),
            ["a"]
        )
    }
}
