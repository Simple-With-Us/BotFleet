import Foundation

/// Row actions use the server's bot-scoped, unique queued message ID.
/// A stop is a separate conversation action because the interrupt does
/// not name, move, or prioritize any queue entry.
public enum MacQueuedSendAction: String, CaseIterable, Equatable, Sendable {
    case edit
    case cancel

    public var title: String {
        switch self {
        case .edit: return "Edit"
        case .cancel: return "Cancel"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .edit: return "Edit Queued Message"
        case .cancel: return "Cancel Queued Message"
        }
    }

    public var help: String {
        switch self {
        case .edit: return "Put this message back in the composer to edit"
        case .cancel: return "Remove this message from the send queue"
        }
    }
}

public struct MacQueuedSendTarget: Hashable, Sendable {
    public let conversation: MacComposerTarget
    public let botID: String
    public let queueID: String

    public init?(conversation: MacComposerTarget, entry: QueuedSend) {
        guard case .bot(let botID) = conversation.destination,
              conversation.address.host != .nativeThisMac,
              ConversationImage.isRouteID(botID), ConversationImage.isRouteID(conversation.threadId),
              entry.queued, entry.delivery == nil, ConversationImage.isRouteID(entry.queueId) else { return nil }
        self.conversation = conversation
        self.botID = botID
        queueID = entry.queueId
    }

    public func entry(whileShowing current: MacComposerTarget?, in entries: [QueuedSend]) -> QueuedSend? {
        guard conversation == current else { return nil }
        let matches = entries.filter { $0.queueId.utf8.elementsEqual(queueID.utf8) }
        guard matches.count == 1, let entry = matches.first, entry.queued, entry.delivery == nil else { return nil }
        return entry
    }
}

public struct MacQueuedThreadStopTarget: Hashable, Sendable {
    public let conversation: MacComposerTarget
    private let queueIDs: [String]

    public init?(conversation: MacComposerTarget, entries: [QueuedSend], runningThreadID: String?) {
        let ownerID: String
        switch conversation.destination {
        case .bot(let id), .room(let id): ownerID = id
        }
        let queued = entries.filter { $0.queued && $0.delivery == nil }.map(\.queueId)
        guard conversation.address.host != .nativeThisMac,
              ConversationImage.isRouteID(ownerID), ConversationImage.isRouteID(conversation.threadId),
              runningThreadID?.utf8.elementsEqual(conversation.threadId.utf8) == true,
              !queued.isEmpty, queued.allSatisfy(ConversationImage.isRouteID),
              Set(queued).count == queued.count else { return nil }
        self.conversation = conversation
        queueIDs = queued
    }

    public func isCurrent(
        whileShowing current: MacComposerTarget?, entries: [QueuedSend], runningThreadID: String?
    ) -> Bool {
        guard let current, conversation == current else { return false }
        return self == Self(conversation: current, entries: entries, runningThreadID: runningThreadID)
    }
}
