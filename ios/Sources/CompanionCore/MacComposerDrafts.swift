import Foundation

public enum MacComposerHost: Hashable, Sendable {
    case thisMac(origin: URL)
    case nativeThisMac
    case server(recordID: String, hostID: String, origin: URL)

    /// Server and record IDs are opaque and can have distinct Unicode spellings.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.nativeThisMac, .nativeThisMac): return true
        case (.thisMac(let a), .thisMac(let b)): return a == b
        case (.server(let record, let id, let url), .server(let otherRecord, let otherID, let otherURL)):
            return url == otherURL && record.utf8.elementsEqual(otherRecord.utf8) && id.utf8.elementsEqual(otherID.utf8)
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .nativeThisMac: hasher.combine(0)
        case .thisMac(let url):
            hasher.combine(1)
            hasher.combine(url)
        case .server(let record, let id, let url):
            hasher.combine(2)
            hasher.combine(Data(record.utf8))
            hasher.combine(Data(id.utf8))
            hasher.combine(url)
        }
    }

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

    /// The copy action is bound to the exact conversation that imported the file.
    /// Length-prefix the opaque fields so delimiters in an ID cannot alias it.
    public var attachmentCopyContext: String {
        let hostParts: [String]
        switch host {
        case .nativeThisMac: hostParts = ["native"]
        case .thisMac(let origin): hostParts = ["local-harness", origin.absoluteString]
        case .server(let record, let id, let origin): hostParts = ["server", record, id, origin.absoluteString]
        }
        let ownerParts: [String]
        switch destination {
        case .bot(let id): ownerParts = ["bot", id]
        case .room(let id): ownerParts = ["room", id]
        }
        return (hostParts + ownerParts + [threadId]).map { "\($0.utf8.count):\($0)" }.joined()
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
    fileprivate var draftID: UUID?
    // Each drop or picker finishes independently, even on the same draft.
    fileprivate var pendingImports: [UUID: UUID] = [:]
    fileprivate var textRevision: UUID?
}

public struct MacComposerAttachmentImport: Sendable {
    public let target: MacComposerTarget
    fileprivate let attachmentImportID: UUID
}

public struct MacComposerSubmission: Sendable {
    public let target: MacComposerTarget
    public let text: String
    public let attachments: [PendingChatAttachment]
    fileprivate let pendingImportIDs: Set<UUID>
    public var hasPendingAttachmentImport: Bool { !pendingImportIDs.isEmpty }
    fileprivate let draftID: UUID?
    fileprivate let textRevision: UUID?
    fileprivate let attachmentError: String?
    fileprivate let capturesDraft: Bool

    public func matchesDraft(of other: Self) -> Bool {
        capturesDraft && other.capturesDraft && target.address == other.target.address
            && draftID == other.draftID && textRevision == other.textRevision
            && pendingImportIDs == other.pendingImportIDs
            && text.utf8.elementsEqual(other.text.utf8) && attachments == other.attachments
    }
}

public struct MacComposerDrafts: Sendable {
    private var drafts: [MacComposerDraftAddress: MacComposerDraft] = [:]
    private var inFlight: Set<MacComposerDraftAddress> = []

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

    public mutating func beginImport(
        to target: MacComposerTarget, whileCurrent current: MacComposerTarget?
    ) -> MacComposerAttachmentImport? {
        guard target == current else { return nil }
        var draft = self[target]
        let importID = UUID()
        draft.draftID = draft.draftID ?? UUID()
        draft.pendingImports[importID] = target.generation
        drafts[target.address] = draft
        return MacComposerAttachmentImport(target: target, attachmentImportID: importID)
    }

    public func canAcceptImport(_ ticket: MacComposerAttachmentImport, whileCurrent current: MacComposerTarget?) -> Bool {
        ticket.target == current && self[ticket.target].pendingImports[ticket.attachmentImportID] == ticket.target.generation
    }

    /// Retire the captured ticket even if the person left its conversation.
    public mutating func finishImport(_ ticket: MacComposerAttachmentImport) {
        guard canAcceptImport(ticket, whileCurrent: ticket.target) else { return }
        mutate(ticket.target) { $0.pendingImports[ticket.attachmentImportID] = nil }
    }

    public func submission(to target: MacComposerTarget) -> MacComposerSubmission {
        let draft = self[target]
        return MacComposerSubmission(
            target: target, text: draft.text, attachments: draft.attachments,
            pendingImportIDs: Set(draft.pendingImports.compactMap { id, generation in
                generation == target.generation ? id : nil
            }), draftID: draft.draftID,
            textRevision: draft.textRevision, attachmentError: draft.attachmentError, capturesDraft: true
        )
    }

    public func textOnlySubmission(_ text: String, to target: MacComposerTarget) -> MacComposerSubmission {
        MacComposerSubmission(
            target: target, text: text, attachments: [], pendingImportIDs: [],
            draftID: nil, textRevision: nil,
            attachmentError: nil, capturesDraft: false
        )
    }

    public func isCurrent(_ submission: MacComposerSubmission, whileCurrent current: MacComposerTarget?) -> Bool {
        guard submission.target == current else { return false }
        return !submission.capturesDraft || submission.matchesDraft(of: self.submission(to: submission.target))
    }

    public func hasSendInFlight(to target: MacComposerTarget) -> Bool {
        inFlight.contains(target.address)
    }

    public mutating func beginSend(_ submission: MacComposerSubmission, whileCurrent current: MacComposerTarget?) -> Bool {
        guard isCurrent(submission, whileCurrent: current) else { return false }
        return inFlight.insert(submission.target.address).inserted
    }

    public mutating func finishSend(_ submission: MacComposerSubmission) {
        inFlight.remove(submission.target.address)
    }

    /// An acknowledged send can consume its own draft even after navigation.
    /// Preserve any edits or newly staged files made while that send was in flight.
    public mutating func didSend(_ submission: MacComposerSubmission, includeAttachments: Bool = true) {
        guard submission.capturesDraft, self[submission.target].draftID == submission.draftID else { return }
        mutate(submission.target) { draft in
            if draft.textRevision == submission.textRevision && draft.text.utf8.elementsEqual(submission.text.utf8) {
                draft.text = ""
            }
            if includeAttachments {
                let sentIDs = Set(submission.attachments.map(\.id))
                draft.attachments.removeAll { sentIDs.contains($0.id) }
                if draft.attachmentError == submission.attachmentError { draft.attachmentError = nil }
                draft.draftID = UUID()
                // Later reads, including those started after reconnecting, belong to the next draft.
                for id in submission.pendingImportIDs where draft.pendingImports[id] == submission.target.generation {
                    draft.pendingImports.removeValue(forKey: id)
                }
            }
        }
    }

    /// The original host confirmed it took the message back out of its queue.
    public mutating func didTakeBack(_ target: MacComposerTarget, text: String, attachments: [PendingChatAttachment]) {
        mutate(target) { draft in
            draft.text = ComposerSendRecovery.restoredQueuedDraft(current: draft.text, restored: text)
            draft.attachments = ComposerSendRecovery.restoredQueuedAttachments(current: draft.attachments, restored: attachments)
            // A prior send acknowledgement cannot consume the recovered
            // draft. The picker still belongs to the same attachment shelf.
            draft.draftID = UUID()
        }
    }

    private mutating func mutate(_ target: MacComposerTarget, _ edit: (inout MacComposerDraft) -> Void) {
        var draft = self[target]
        if draft.draftID == nil { draft.draftID = UUID() }
        edit(&draft)
        if draft.text.isEmpty, draft.attachments.isEmpty, draft.attachmentError == nil, draft.pendingImports.isEmpty {
            drafts.removeValue(forKey: target.address)
        } else {
            drafts[target.address] = draft
        }
    }
}
