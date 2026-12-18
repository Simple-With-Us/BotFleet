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
