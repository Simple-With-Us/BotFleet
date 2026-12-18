import Foundation

/// The view can inspect a saved webhook without retrieving delivery secrets,
/// endpoint information, payloads, or a receiver status.
public struct MacSavedWebhookSummary: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let botId: String
    public let savedEnabled: Bool
}

public struct MacAutomationPanelTarget: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case savedWebhooks, harness }

    public let route: MacWindowRoute
    public let generation: UUID
    public let source: Source

    public init?(route: MacWindowRoute, generation: UUID, hasSelectedNativeStore: Bool, hasHarness: Bool) {
        self.route = route
        self.generation = generation
        if hasHarness {
            source = .harness
        } else if route == .thisMac, hasSelectedNativeStore {
            source = .savedWebhooks
        } else {
            return nil
        }
    }

    public var canManage: Bool { source == .harness }
}

/// The connection token prevents a previous host or reconnect from claiming
/// a reply. The request id also excludes earlier reads of the same host.
public struct MacAutomationPanelRead: Equatable, Sendable {
    public let target: MacAutomationPanelTarget
    private let id = UUID()

    public init(target: MacAutomationPanelTarget) { self.target = target }

    public func canPublish(on current: MacAutomationPanelTarget?, latest: Self?) -> Bool {
        target == current && self == latest
    }
}

/// Coordinates one displayed panel. Writes to independent rows can overlap,
/// while a displaced list read is retried once the last write has settled.
public struct MacAutomationPanelRequests: Sendable {
    public struct Mutation: Equatable, Sendable {
        fileprivate let target: MacAutomationPanelTarget
        fileprivate let row: Data?
        private let id = UUID()

        fileprivate init(target: MacAutomationPanelTarget, row: Data?) {
            self.target = target
            self.row = row
        }
    }

    private var target: MacAutomationPanelTarget?
    private var loadedTarget: MacAutomationPanelTarget?
    private var read: MacAutomationPanelRead?
    private var mutations: [Mutation] = []
    private var needsRefresh = false

    public init() {}

    public func hasLoaded(on current: MacAutomationPanelTarget?) -> Bool {
        loadedTarget != nil && loadedTarget == current
    }

    public func isReading(on current: MacAutomationPanelTarget?) -> Bool {
        read != nil && read?.target == current
    }

    public mutating func beginRead(on target: MacAutomationPanelTarget) -> MacAutomationPanelRead? {
        select(target)
        guard mutations.isEmpty else { needsRefresh = true; return nil }
        needsRefresh = false
        let next = MacAutomationPanelRead(target: target)
        read = next
        return next
    }

    public func canPublish(_ candidate: MacAutomationPanelRead, on current: MacAutomationPanelTarget?) -> Bool {
        candidate.canPublish(on: current, latest: read)
    }

    public mutating func didLoad(_ candidate: MacAutomationPanelRead, on current: MacAutomationPanelTarget?) -> Bool {
        guard canPublish(candidate, on: current) else { return false }
        loadedTarget = candidate.target
        return true
    }

    public mutating func finishRead(_ completed: MacAutomationPanelRead) {
        if read == completed { read = nil }
    }

    public mutating func beginMutation(on target: MacAutomationPanelTarget, rowID: String?) -> Mutation? {
        guard target.canManage else { return nil }
        select(target)
        let row = rowID.map { Data($0.utf8) }
        guard !mutations.contains(where: { $0.row == row }) else { return nil }
        if read != nil {
            needsRefresh = true
            read = nil
        }
        let mutation = Mutation(target: target, row: row)
        mutations.append(mutation)
        return mutation
    }

    public func canApply(_ mutation: Mutation, on current: MacAutomationPanelTarget?) -> Bool {
        mutation.target == current && mutations.contains(mutation)
    }

    public mutating func finishMutation(
        _ mutation: Mutation, on current: MacAutomationPanelTarget?, refresh: Bool
    ) -> MacAutomationPanelRead? {
        guard let index = mutations.firstIndex(of: mutation) else { return nil }
        mutations.remove(at: index)
        guard mutation.target == current else { return nil }
        needsRefresh = needsRefresh || refresh
        guard mutations.isEmpty, needsRefresh else { return nil }
        return beginRead(on: mutation.target)
    }

    private mutating func select(_ target: MacAutomationPanelTarget) {
        guard self.target != target else { return }
        self = Self()
        self.target = target
    }
}
