import Foundation

/// How the bot list is ordered: by the newest message in each bot's
/// thread, or by the owner's own drag order.  The harness holds the choice
/// and the order (the narrow `/api/bot-list-order` route, like the section
/// order), so the Mac and the phone agree; this file is only the
/// vocabulary and the ordering rules both surfaces share.
public enum BotListSortMode: String, CaseIterable, Sendable, Codable {
    case recent
    case manual

    /// What a harness that has never been asked gets: the order the lists
    /// have always used.
    public static let defaultValue: BotListSortMode = .recent

    /// The choice's name in Settings.
    public var displayTitle: String {
        switch self {
        case .recent: return "Most Recent Message"
        case .manual: return "Manual Order"
        }
    }

    public init(configValue: String?) {
        self = BotListSortMode(rawValue: configValue ?? "") ?? .defaultValue
    }
}

public enum BotListOrdering {
    /// Items in the owner's manual order: the named items first, in the
    /// order the list names them, then the unnamed items in the order
    /// they arrived.  An id that names no item is ignored, and a repeated
    /// id keeps its first place.
    public static func manuallyOrdered<T>(_ items: [T], order: [String], id: (T) -> String) -> [T] {
        var rank: [String: Int] = [:]
        for (index, name) in order.enumerated() where rank[name] == nil {
            rank[name] = index
        }
        return items.enumerated().sorted { lhs, rhs in
            let l = rank[id(lhs.element)]
            let r = rank[id(rhs.element)]
            if let l, let r { return l < r }
            if l != nil { return true }
            if r != nil { return false }
            return lhs.offset < rhs.offset
        }.map { $0.element }
    }

    /// Bots in the owner's manual order.
    public static func manuallyOrdered(_ bots: [Bot], order: [String]) -> [Bot] {
        manuallyOrdered(bots, order: order) { $0.id }
    }

    /// The full manual order after a list drag inside one displayed
    /// group: the group's slice of the displayed order, moved, spliced
    /// back where it was.  Groups themselves never move.
    public static func orderAfterMove(
        displayedIds: [String],
        groupIds: [String],
        from source: IndexSet,
        to destination: Int
    ) -> [String] {
        guard let first = groupIds.first, let start = displayedIds.firstIndex(of: first) else {
            return displayedIds
        }
        var slice = groupIds
        slice.move(fromOffsets: source, toOffset: destination)
        var next = displayedIds
        next.replaceSubrange(start..<(start + groupIds.count), with: slice)
        return next
    }

    /// The full manual order after dropping one bot onto another inside a
    /// displayed group: the dragged bot takes the target's place in the
    /// group's slice, and the slice goes back where it was.
    public static func orderAfterDrop(
        displayedIds: [String],
        groupIds: [String],
        draggedId: String,
        targetId: String
    ) -> [String] {
        guard draggedId != targetId,
              let first = groupIds.first,
              let start = displayedIds.firstIndex(of: first),
              var slice = Optional(groupIds),
              let from = slice.firstIndex(of: draggedId),
              let to = slice.firstIndex(of: targetId)
        else { return displayedIds }
        let moved = slice.remove(at: from)
        slice.insert(moved, at: to)
        var next = displayedIds
        next.replaceSubrange(start..<(start + groupIds.count), with: slice)
        return next
    }
}
