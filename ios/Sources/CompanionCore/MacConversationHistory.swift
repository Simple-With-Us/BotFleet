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
