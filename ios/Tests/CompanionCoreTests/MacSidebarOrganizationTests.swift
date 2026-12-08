import Foundation
import XCTest
@testable import CompanionCore

// MARK: - Fixtures

private func makeBot(
    id: String,
    name: String? = nil,
    section: String? = nil,
    pinned: Bool? = nil,
    hidden: Bool? = nil
) throws -> Bot {
    var object: [String: Any] = [
        "id": id, "threadId": "thread-\(id)", "name": name ?? id, "title": "", "description": "",
        "notifications": true, "color": "blue", "unread": false,
        "modelSelection": ["instanceId": "claude", "model": "default"], "createdAt": 1,
    ]
    if let section { object["section"] = section }
    if let pinned { object["pinned"] = pinned }
    if let hidden { object["hidden"] = hidden }
    return try JSONDecoder().decode(Bot.self, from: JSONSerialization.data(withJSONObject: object))
}

private func makeRoom(id: String, section: String? = nil, dm: Bool? = nil) throws -> Room {
    var object: [String: Any] = [
        "id": id, "threadId": "thread-\(id)", "name": id, "memberIds": ["a"],
        "defaultResponder": ["kind": "mentions"], "bulletin": "", "unread": false, "createdAt": 1,
    ]
    if let section { object["section"] = section }
    if let dm { object["dm"] = dm }
    return try JSONDecoder().decode(Room.self, from: JSONSerialization.data(withJSONObject: object))
}

// MARK: - Tests

final class MacSidebarOrganizationTests: XCTestCase {
    func testWithoutSectionsTheGroupsAreBotsAndRooms() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [try makeBot(id: "a"), try makeBot(id: "b")],
            rooms: [try makeRoom(id: "r")],
            order: []
        )
        XCTAssertEqual(groups.map(\.title), ["Bots", "Rooms"])
        XCTAssertEqual(groups.first?.bots.map(\.id), ["a", "b"])
        XCTAssertEqual(groups.last?.rooms.map(\.id), ["r"])
    }

    func testASectionHoldsItsBotsAndItsRooms() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [try makeBot(id: "a", section: "Work"), try makeBot(id: "b")],
            rooms: [try makeRoom(id: "r", section: "Work")],
            order: []
        )
        // The room is in the section, so there is no loose Rooms group.
        XCTAssertEqual(groups.map(\.title), ["Work", "Bots"])
        XCTAssertEqual(groups.first?.bots.map(\.id), ["a"])
        XCTAssertEqual(groups.first?.rooms.map(\.id), ["r"])
    }

    func testTheSavedOrderComesFirstAndTheRestFollowByName() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [
                try makeBot(id: "a", section: "Alpha"),
                try makeBot(id: "b", section: "Beta"),
                try makeBot(id: "c", section: "Gamma"),
            ],
            rooms: [],
            order: ["Gamma"]
        )
        XCTAssertEqual(groups.map(\.title), ["Gamma", "Alpha", "Beta"])
    }

    func testAPinnedBotSortsFirstAndTheRestFollowTheNewestWork() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [
                try makeBot(id: "old"),
                try makeBot(id: "busy"),
                try makeBot(id: "pinned", pinned: true),
            ],
            rooms: [],
            order: [],
            activity: { thread in thread == "thread-busy" ? 20 : (thread == "thread-old" ? 10 : 0) }
        )
        XCTAssertEqual(groups.first?.bots.map(\.id), ["pinned", "busy", "old"])
    }

    func testArchivedBotsAndBotChatsStayOutOfTheGroups() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [try makeBot(id: "a"), try makeBot(id: "archived", hidden: true)],
            rooms: [try makeRoom(id: "dm", dm: true), try makeRoom(id: "r")],
            order: []
        )
        XCTAssertEqual(groups.first?.bots.map(\.id), ["a"])
        XCTAssertEqual(groups.last?.rooms.map(\.id), ["r"])
    }

    func testAGroupWithNothingInItIsNotShown() throws {
        let groups = MacSidebarOrganization.groups(bots: [], rooms: [], order: [])
        XCTAssertTrue(groups.isEmpty)
    }
}
