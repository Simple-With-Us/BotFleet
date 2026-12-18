import Foundation

/// Window-local navigation holds only addresses on the current connection.
public struct MacConversationHistory: Sendable {
    public enum Direction: Sendable { case back, forward }

    private let limit: Int
    private var entries: [MacComposerTarget] = []
    private var position = 0

    public init(limit: Int = 50) {
        self.limit = max(1, limit)
    }

    public struct Selection: Equatable, Sendable {
        public let host: MacComposerHost
        public let generation: UUID
        public let target: MacComposerTarget?

        public init(host: MacComposerHost, generation: UUID, target: MacComposerTarget?) {
            self.host = host
            self.generation = generation
            self.target = target
        }
    }

    /// Clearing the sidebar selection does not disconnect the window.
    public mutating func update(_ selection: Selection?) {
        guard let selection else { visit(nil); return }
        if !entries.isEmpty {
            let current = entries[position]
            if current.generation != selection.generation || current.address.host != selection.host {
                visit(nil)
            }
        }
        guard let target = selection.target, target.generation == selection.generation,
              target.address.host == selection.host else { return }
        visit(target)
    }

    /// The caller records the settled selection, after the bot and thread have both changed.
    public mutating func visit(_ target: MacComposerTarget?) {
        guard let target else {
            entries.removeAll()
            position = 0
            return
        }
        guard !entries.isEmpty, Self.sameConnection(entries[position], target) else {
            entries = [target]
            position = 0
            return
        }
        guard entries[position] != target else { return }
        entries.removeSubrange((position + 1)...)
        entries.append(target)
        if entries.count > limit { entries.removeFirst() }
        position = entries.count - 1
    }

    /// Index only threads in this window’s history.  Hidden bots and secondary
    /// Room threads still count toward ownership even when they cannot open.
    public func eligibleDestinations(
        from current: MacComposerTarget, bots: [Bot], rooms: [Room],
        validThreadID: (String) -> Bool
    ) -> Set<MacComposerTarget> {
        guard entries.count > 1, entries[position] == current else { return [] }
        let wanted = Set(entries.map(\.threadId))
        var seenOwners = Set<MacComposerDestination>()
        var duplicateOwners = Set<MacComposerDestination>()
        var seenThreads = Set<String>()
        var ambiguousThreads = Set<String>()
        var candidates = Set<MacComposerTarget>()

        func index(_ owner: MacComposerDestination, primary: String, tasks: [BotTask]?,
                   visible: Bool, allowsTasks: Bool) {
            if !seenOwners.insert(owner).inserted { duplicateOwners.insert(owner) }
            func add(_ id: String, selectable: Bool) {
                guard wanted.contains(id) else { return }
                if !seenThreads.insert(id).inserted {
                    ambiguousThreads.insert(id)
                    return
                }
                guard visible, selectable, validThreadID(id) else { return }
                candidates.insert(.init(generation: current.generation, address: .init(
                    host: current.address.host, destination: owner, threadId: id
                )))
            }
            add(primary, selectable: true)
            var listedPrimary = false
            for task in tasks ?? [] {
                let id = task.threadId
                if id == primary {
                    // One byte-identical copy of the active thread in tasks is normal.
                    if listedPrimary || !id.utf8.elementsEqual(primary.utf8) { ambiguousThreads.insert(id) }
                    listedPrimary = true
                } else {
                    add(id, selectable: allowsTasks)
                }
            }
        }
        for bot in bots {
            index(.bot(bot.id), primary: bot.threadId, tasks: bot.tasks, visible: bot.hidden != true, allowsTasks: true)
        }
        for room in rooms {
            index(.room(room.id), primary: room.threadId, tasks: room.tasks, visible: true, allowsTasks: false)
        }
        let visited = Set(entries)
        return candidates.filter {
            visited.contains($0) && !duplicateOwners.contains($0.destination) && !ambiguousThreads.contains($0.threadId)
        }
    }

    public func destination(
        _ direction: Direction, from current: MacComposerTarget,
        allowing: (MacComposerTarget) -> Bool
    ) -> MacComposerTarget? {
        index(direction, from: current, allowing: allowing).map { entries[$0] }
    }

    public mutating func move(
        _ direction: Direction, from current: MacComposerTarget,
        allowing: (MacComposerTarget) -> Bool
    ) -> MacComposerTarget? {
        guard let next = index(direction, from: current, allowing: allowing) else { return nil }
        // Drop inaccessible or duplicate stops traversed on the way.
        let lower = min(position, next)
        let upper = max(position, next)
        entries.removeSubrange((lower + 1)..<upper)
        position = next < position ? lower : lower + 1
        return entries[position]
    }

    private func index(
        _ direction: Direction, from current: MacComposerTarget,
        allowing: (MacComposerTarget) -> Bool
    ) -> Int? {
        guard !entries.isEmpty, entries[position] == current,
              Self.sameConnection(entries[position], current) else { return nil }
        let step = direction == .back ? -1 : 1
        var candidate = position + step
        while entries.indices.contains(candidate) {
            let item = entries[candidate]
            if item != current, allowing(item) { return candidate }
            candidate += step
        }
        return nil
    }

    private static func sameConnection(_ lhs: MacComposerTarget, _ rhs: MacComposerTarget) -> Bool {
        lhs.generation == rhs.generation && lhs.address.host == rhs.address.host
    }
}
