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

    func testNumberedShortcutsFollowTheRenderedSectionAndBotOrder() throws {
        let groups = MacSidebarOrganization.groups(
            bots: [
                try makeBot(id: "first", section: "Home", pinned: true),
                try makeBot(id: "second", section: "Home"),
                try makeBot(id: "third", section: "Work"),
                try makeBot(id: "archived", section: "Work", hidden: true),
            ],
            rooms: [try makeRoom(id: "room", section: "Work")],
            order: ["Work", "Home"],
            manualBotOrder: ["archived", "second", "first", "third"]
        )
        let order = MacSidebarBotOrder(groups: groups)

        XCTAssertEqual(order.destination(for: .numbered(1), from: nil)?.id, "third")
        XCTAssertEqual(order.destination(for: .numbered(2), from: nil)?.id, "second")
        XCTAssertEqual(order.destination(for: .numbered(3), from: nil)?.id, "first")
        XCTAssertNil(order.destination(for: .numbered(4), from: nil))
    }

    func testCyclingWrapsAcrossTheEntireSidebarAndStartsAtTheEndsFromARoom() throws {
        let bots = try (1...10).map { try makeBot(id: "bot-\($0)") }
        let groups = MacSidebarOrganization.groups(bots: bots, rooms: [], order: [])
        let order = MacSidebarBotOrder(groups: groups)

        XCTAssertEqual(order.destination(for: .numbered(9), from: nil)?.id, "bot-9")
        XCTAssertNil(order.destination(for: .numbered(10), from: nil))
        XCTAssertNil(order.destination(for: .numbered(0), from: nil))
        XCTAssertEqual(order.destination(for: .next, from: "bot-9")?.id, "bot-10")
        XCTAssertEqual(order.destination(for: .next, from: "bot-10")?.id, "bot-1")
        XCTAssertEqual(order.destination(for: .previous, from: "bot-1")?.id, "bot-10")
        XCTAssertEqual(order.destination(for: .next, from: nil)?.id, "bot-1")
        XCTAssertEqual(order.destination(for: .previous, from: nil)?.id, "bot-10")
        XCTAssertNil(MacSidebarBotOrder(groups: []).destination(for: .next, from: nil))
    }

    func testAmbiguousBotIDsCannotBeSelectedAndKeepTheirSidebarPositions() throws {
        let bots = [
            try makeBot(id: "caf\u{00E9}"),
            try makeBot(id: "cafe\u{0301}"),
            try makeBot(id: "unique"),
        ]
        let groups = MacSidebarOrganization.groups(bots: bots, rooms: [], order: [])
        let order = MacSidebarBotOrder(groups: groups)

        XCTAssertNil(order.destination(for: .numbered(1), from: nil))
        XCTAssertNil(order.destination(for: .numbered(2), from: nil))
        XCTAssertEqual(order.destination(for: .numbered(3), from: nil)?.id, "unique")
        XCTAssertNil(order.destination(for: .next, from: "unique"))
    }

    func testSectionDragRequiresTheSameDisplayedNamesInTheSameOrder() {
        let shown = ["Work", "Home", "Inbox"]
        let first = IndexSet(integer: 0)
        XCTAssertEqual(
            MacSidebarOrganization.sectionOrderAfterMove(displayed: shown, current: shown, from: first, to: 3),
            ["Home", "Inbox", "Work"]
        )
        for changed in [["New", "Work", "Home", "Inbox"], ["Home", "Work", "Inbox"], ["Team", "Home", "Inbox"]] {
            XCTAssertNil(MacSidebarOrganization.sectionOrderAfterMove(displayed: shown, current: changed, from: first, to: 3))
        }
        XCTAssertNil(MacSidebarOrganization.sectionOrderAfterMove(
            displayed: shown, current: shown, from: IndexSet(integer: 3), to: 0
        ))
        XCTAssertNil(MacSidebarOrganization.sectionOrderAfterMove(displayed: shown, current: shown, from: first, to: 4))
        XCTAssertNil(MacSidebarOrganization.sectionOrderAfterMove(displayed: shown, current: shown, from: first, to: 1))
    }

    func testNativePreferencesRestoreManualBotAndSectionOrderOnReopen() throws {
        let suite = "MacSidebarOrganizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = URL(fileURLWithPath: "/fixture/native/companion.sqlite")
        let store = MacSidebarPreferencesStore(nativeStoreURL: url, defaults: defaults)
        XCTAssertEqual(store.load(), MacSidebarPreferences())
        let saved = MacSidebarPreferences(sectionOrder: ["Second", "First"], sortMode: .manual, botOrder: ["b", "a"])
        store.save(saved)

        let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let reopened = MacSidebarPreferencesStore(nativeStoreURL: url, defaults: reopenedDefaults).load()
        XCTAssertEqual(reopened, saved)
        let groups = MacSidebarOrganization.groups(
            bots: [try makeBot(id: "a", section: "First"), try makeBot(id: "b", section: "First"),
                   try makeBot(id: "c", section: "Second")],
            rooms: [], order: reopened.sectionOrder,
            manualBotOrder: reopened.sortMode == .manual ? reopened.botOrder : nil
        )
        XCTAssertEqual(groups.map(\.title), ["Second", "First"])
        XCTAssertEqual(groups.last?.bots.map(\.id), ["b", "a"])
    }

    func testNativePreferencesAreIsolatedByStoreWithTheSameBotIDs() throws {
        let suite = "MacSidebarOrganizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = MacSidebarPreferencesStore(
            nativeStoreURL: URL(fileURLWithPath: "/fixture/first/native/companion.sqlite"), defaults: defaults
        )
        let second = MacSidebarPreferencesStore(
            nativeStoreURL: URL(fileURLWithPath: "/fixture/second/native/companion.sqlite"), defaults: defaults
        )
        let firstOrder = MacSidebarPreferences(sectionOrder: ["Work"], sortMode: .manual, botOrder: ["a", "b"])
        let secondOrder = MacSidebarPreferences(sectionOrder: ["Home"], sortMode: .recent, botOrder: ["b", "a"])
        first.save(firstOrder)
        XCTAssertEqual(second.load(), MacSidebarPreferences())
        second.save(secondOrder)
        XCTAssertEqual(first.load(), firstOrder)
        XCTAssertEqual(second.load(), secondOrder)
    }
}
