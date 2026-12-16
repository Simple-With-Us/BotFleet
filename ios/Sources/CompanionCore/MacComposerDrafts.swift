import Foundation

public enum MacComposerHost: Hashable, Sendable {
    case thisMac(origin: URL)
    case server(recordID: String, hostID: String, origin: URL)

    public init?(record: HostRecord) {
        if record.isLocal {
            self = .thisMac(origin: record.origin.url)
        } else {
            guard let hostID = record.hostId else { return nil }
            self = .server(recordID: record.id, hostID: hostID, origin: record.origin.url)
        }
    }
}

public enum MacComposerDestination: Hashable, Sendable {
    case bot(String)
    case room(String)
}

/// A draft survives reconnecting to the same enrolled host and reopening the conversation.
public struct MacComposerDraftAddress: Hashable, Sendable {
    public let host: MacComposerHost
    public let destination: MacComposerDestination
    public let threadId: String

    public init(host: MacComposerHost, destination: MacComposerDestination, threadId: String) {
        self.host = host
        self.destination = destination
        self.threadId = threadId
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.host == rhs.host, lhs.threadId.utf8.elementsEqual(rhs.threadId.utf8) else { return false }
        switch (lhs.destination, rhs.destination) {
        case (.bot(let lhs), .bot(let rhs)), (.room(let lhs), .room(let rhs)):
            return lhs.utf8.elementsEqual(rhs.utf8)
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(host)
        switch destination {
        case .bot(let id):
            hasher.combine(0)
            hasher.combine(Data(id.utf8))
        case .room(let id):
            hasher.combine(1)
            hasher.combine(Data(id.utf8))
        }
        hasher.combine(Data(threadId.utf8))
    }
}

/// An action also belongs to the connection on which it began.
public struct MacComposerTarget: Hashable, Sendable {
    public let generation: UUID
    public let address: MacComposerDraftAddress
    public var destination: MacComposerDestination { address.destination }
    public var threadId: String { address.threadId }

    public init(generation: UUID, address: MacComposerDraftAddress) {
        self.generation = generation
        self.address = address
    }
}

public struct MacComposerDraft: Sendable {
    public var text = "" {
        didSet {
            if !text.utf8.elementsEqual(oldValue.utf8) { textRevision = UUID() }
        }
    }
    public var attachments: [PendingChatAttachment] = []
    public var attachmentError: String?
    fileprivate var textRevision: UUID?
}

public struct MacComposerSubmission: Sendable {
    public let target: MacComposerTarget
    public let text: String
    public let attachments: [PendingChatAttachment]
    fileprivate let textRevision: UUID?
    fileprivate let attachmentError: String?
}

public struct MacComposerDrafts: Sendable {
    private var drafts: [MacComposerDraftAddress: MacComposerDraft] = [:]

    public init() {}

    public subscript(target: MacComposerTarget) -> MacComposerDraft {
        drafts[target.address] ?? MacComposerDraft()
    }

    public mutating func update(
        _ target: MacComposerTarget, whileCurrent current: MacComposerTarget?,
        _ edit: (inout MacComposerDraft) -> Void
    ) {
        guard target == current else { return }
        mutate(target, edit)
    }

    public func submission(to target: MacComposerTarget, text: String? = nil) -> MacComposerSubmission {
        let draft = self[target]
        return MacComposerSubmission(
            target: target, text: text ?? draft.text, attachments: draft.attachments,
            textRevision: draft.textRevision, attachmentError: draft.attachmentError
        )
    }

    /// An acknowledged send can consume its own draft even after navigation.
    /// Preserve any edits or newly staged files made while that send was in flight.
    public mutating func didSend(_ submission: MacComposerSubmission, includeAttachments: Bool = true) {
        mutate(submission.target) { draft in
            if draft.textRevision == submission.textRevision && draft.text.utf8.elementsEqual(submission.text.utf8) {
                draft.text = ""
            }
            if includeAttachments {
                let sentIDs = Set(submission.attachments.map(\.id))
                draft.attachments.removeAll { sentIDs.contains($0.id) }
                if draft.attachmentError == submission.attachmentError { draft.attachmentError = nil }
            }
        }
    }

    /// The original host confirmed it took the message back out of its queue.
    public mutating func didTakeBack(_ target: MacComposerTarget, text: String, attachments: [PendingChatAttachment]) {
        mutate(target) { draft in
            draft.text = ComposerSendRecovery.restoredQueuedDraft(current: draft.text, restored: text)
            draft.attachments = ComposerSendRecovery.restoredQueuedAttachments(current: draft.attachments, restored: attachments)
        }
    }

    private mutating func mutate(_ target: MacComposerTarget, _ edit: (inout MacComposerDraft) -> Void) {
        var draft = self[target]
        edit(&draft)
        if draft.text.isEmpty, draft.attachments.isEmpty, draft.attachmentError == nil {
            drafts.removeValue(forKey: target.address)
        } else {
            drafts[target.address] = draft
        }
    }
}
