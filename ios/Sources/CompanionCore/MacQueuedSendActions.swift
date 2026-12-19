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

/// A read-only view of the draft captured for one hosted queue receipt.
public struct MacQueuedSendReview: Sendable {
    private let conversation: MacComposerTarget
    private let queueID: String
    private let queuedAt: Double
    private let clientNonce: Data?
    private let wireText: String
    private let rawText: String?
    private let attachmentIDs: [UUID]
    private let attachmentNames: [String]

    /// Mac retains the original composer text separately from uploaded files.
    /// A file-only send has no caption to show or read to VoiceOver.
    public static func rowLabel(for entry: QueuedSend) -> String {
        let caption = entry.rawText ?? entry.text
        if let first = caption.firstIndex(where: { !$0.isWhitespace }) {
            return String(caption[first...])
        }
        switch entry.attachments.count {
        case 0: return "Queued message"
        case 1: return "1 attachment"
        default: return "\(entry.attachments.count) attachments"
        }
    }

    public var text: String { rawText ?? wireText }
    public var attachmentDisplayNames: [String] { attachmentNames.map(ChatAttachments.attachmentBasename) }

    public init?(conversation: MacComposerTarget, entry: QueuedSend) {
        let ownerID: String
        switch conversation.destination {
        case .bot(let id), .room(let id): ownerID = id
        }
        guard conversation.address.host != .nativeThisMac,
              ConversationImage.isRouteID(ownerID), ConversationImage.isRouteID(conversation.threadId),
              entry.queued, entry.delivery == nil, ConversationImage.isRouteID(entry.queueId) else { return nil }
        self.conversation = conversation
        queueID = entry.queueId
        queuedAt = entry.at
        clientNonce = entry.clientNonce.map { Data($0.utf8) }
        wireText = entry.text
        rawText = entry.rawText
        attachmentIDs = entry.attachments.map(\.id)
        attachmentNames = entry.attachments.map(\.name)
    }

    public func isCurrent(whileShowing current: MacComposerTarget?, entries: [QueuedSend]) -> Bool {
        guard let current, conversation == current,
              conversation.address.attachmentCopyContext.utf8.elementsEqual(current.address.attachmentCopyContext.utf8)
        else { return false }
        let matches = entries.filter { $0.queueId.utf8.elementsEqual(queueID.utf8) }
        guard matches.count == 1, let entry = matches.first, entry.queued, entry.delivery == nil,
              queuedAt == entry.at, clientNonce == entry.clientNonce.map({ Data($0.utf8) }),
              wireText.utf8.elementsEqual(entry.text.utf8),
              (rawText == nil) == (entry.rawText == nil),
              (rawText ?? "").utf8.elementsEqual((entry.rawText ?? "").utf8),
              attachmentIDs == entry.attachments.map(\.id) else { return false }
        return attachmentNames.elementsEqual(entry.attachments.map(\.name)) { $0.utf8.elementsEqual($1.utf8) }
    }
}

public struct MacQueuedThreadStopTarget: Hashable, Sendable {
    public let conversation: MacComposerTarget
    let queueIDs: [String]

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
