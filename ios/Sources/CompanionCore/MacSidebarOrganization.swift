import CryptoKit
import Foundation
import SwiftUI

public struct MacSidebarPreferences: Equatable, Sendable {
    public var sectionOrder: [String]
    public var sortMode: BotListSortMode
    public var botOrder: [String]

    public init(sectionOrder: [String] = [], sortMode: BotListSortMode = .defaultValue, botOrder: [String] = []) {
        self.sectionOrder = sectionOrder
        self.sortMode = sortMode
        self.botOrder = botOrder
    }
}

/// Window preferences for an app-owned SQLite store. Paired fleets keep their
/// own order on the server, even when they use the same bot IDs as This Mac.
public struct MacSidebarPreferencesStore {
    private let defaults: UserDefaults
    private let key: String

    public init(nativeStoreURL: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let identity = Data(nativeStoreURL.standardizedFileURL.path.utf8)
        let digest = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        key = "botfleet.mac.nativeSidebar.\(digest)"
    }

    public func load() -> MacSidebarPreferences {
        let saved = defaults.dictionary(forKey: key) ?? [:]
        return MacSidebarPreferences(
            sectionOrder: saved["sectionOrder"] as? [String] ?? [],
            sortMode: BotListSortMode(configValue: saved["sortMode"] as? String),
            botOrder: saved["botOrder"] as? [String] ?? []
        )
    }

    public func save(_ preferences: MacSidebarPreferences) {
        let snapshot: [String: Any] = [
            "sectionOrder": preferences.sectionOrder,
            "sortMode": preferences.sortMode.rawValue,
            "botOrder": preferences.botOrder,
        ]
        defaults.set(snapshot, forKey: key)
    }
}

/// One group of the Mac's sidebar:  a section's bots and rooms, or the plain
/// Bots and Rooms the window showed before anything was sectioned.
public struct MacSidebarGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let bots: [Bot]
    public let rooms: [Room]

    public init(id: String, title: String, bots: [Bot], rooms: [Room]) {
        self.id = id
        self.title = title
        self.bots = bots
        self.rooms = rooms
    }
}

public struct MacSidebarBotOrder: Sendable {
    public enum Shortcut: Sendable {
        case numbered(Int)
        case previous
        case next
    }

    private let bots: [Bot]

    public init(groups: [MacSidebarGroup]) {
        bots = groups.flatMap(\.bots)
    }

    public func destination(for shortcut: Shortcut, from currentBotID: String?) -> Bot? {
        guard !bots.isEmpty else { return nil }
        let index: Int
        switch shortcut {
        case .numbered(let number):
            guard (1...9).contains(number), number <= bots.count else { return nil }
            index = number - 1
        case .previous, .next:
            let current = currentBotID.flatMap { id in
                bots.firstIndex { $0.id.utf8.elementsEqual(id.utf8) }
            }
            if case .previous = shortcut {
                index = current.map { ($0 - 1 + bots.count) % bots.count } ?? (bots.count - 1)
            } else {
                index = current.map { ($0 + 1) % bots.count } ?? 0
            }
        }
        let bot = bots[index]
        return bots.filter { $0.id == bot.id }.count == 1 ? bot : nil
    }
}

/// How the Mac's sidebar is arranged.
///
/// The desktop app and the phone both group bots and rooms into sections, and
/// both keep the order of those sections.  This is that arrangement, so the
/// Mac window can show the same groups from the same rules instead of a flat
/// list of bots and a flat list of rooms.
public enum MacSidebarOrganization {
    /// Apply drag offsets only to the same named sections the list displayed.
    public static func sectionOrderAfterMove(
        displayed: [String], current: [String], from source: IndexSet, to destination: Int
    ) -> [String]? {
        guard displayed.elementsEqual(current, by: { $0.utf8.elementsEqual($1.utf8) }),
              !source.isEmpty, source.allSatisfy(current.indices.contains),
              (0...current.count).contains(destination) else { return nil }
        var order = current
        order.move(fromOffsets: source, toOffset: destination)
        return order == current ? nil : order
    }

    /// The groups the sidebar shows, in order.
    ///
    /// Bots and rooms that name the same section share a group, and the
    /// groups follow the saved order and then the names.  What names no
    /// section keeps the plain Bots and Rooms groups, so a window with no
    /// sections looks exactly as it did before.  Archived bots and bot-to-bot
    /// rooms are left out:  neither shows in a section.
    ///
    /// `activity` answers when a thread was last busy, so a pinned bot sorts
    /// first and the rest follow the newest work, the way the desktop
    /// sidebar and the phone's chat list do.
    public static func groups(
        bots: [Bot],
        rooms: [Room],
        order: [String],
        manualBotOrder: [String]? = nil,
        activity: (String) -> Double = { _ in 0 }
    ) -> [MacSidebarGroup] {
        let visibleBots = bots.filter { $0.hidden != true }
        let visibleRooms = rooms.filter { !$0.isBotToBot }
        // In manual mode the owner's order places the bots as it stands:
        // no pin and no activity outranks a drag.  The groups themselves
        // follow the section order either way.
        let placed: [Bot]
        if let manualBotOrder {
            placed = BotListOrdering.manuallyOrdered(visibleBots, order: manualBotOrder)
        } else {
            placed = ChatListOrder.stableOrder(visibleBots) { bot in
                (pinned: bot.pinned == true, activity: activity(bot.threadId))
            }
        }
        let names = BotOrganize.sectionNames(bots: visibleBots, rooms: visibleRooms, order: order)

        if names.isEmpty {
            var groups: [MacSidebarGroup] = []
            if !placed.isEmpty {
                groups.append(MacSidebarGroup(id: "bots", title: "Bots", bots: placed, rooms: []))
            }
            if !visibleRooms.isEmpty {
                groups.append(MacSidebarGroup(id: "rooms", title: "Rooms", bots: [], rooms: visibleRooms))
            }
            return groups
        }

        var groups: [MacSidebarGroup] = []
        for name in names {
            groups.append(MacSidebarGroup(
                id: "section:\(name)",
                title: name,
                bots: placed.filter { BotOrganize.normalizedSection($0.section) == name },
                rooms: visibleRooms.filter { BotOrganize.normalizedSection($0.section) == name }
            ))
        }
        let looseBots = placed.filter { BotOrganize.normalizedSection($0.section) == nil }
        if !looseBots.isEmpty {
            groups.append(MacSidebarGroup(id: "bots", title: "Bots", bots: looseBots, rooms: []))
        }
        let looseRooms = visibleRooms.filter { BotOrganize.normalizedSection($0.section) == nil }
        if !looseRooms.isEmpty {
            groups.append(MacSidebarGroup(id: "rooms", title: "Rooms", bots: [], rooms: looseRooms))
        }
        return groups
    }
}
