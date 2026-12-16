import Foundation

/// File picks and sends share a draft identity scoped to the exact host and
/// conversation. A late picker cannot fill the shelf of a later draft.
public struct MacComposerAttachmentShelf<Scope: Hashable> {
    public struct Ticket: Equatable {
        public let scope: Scope
        fileprivate let draftID: UUID
    }

    public struct Submission {
        public let ticket: Ticket
        public let attachments: [PendingChatAttachment]
    }

    private struct Draft {
        let id = UUID()
        var attachments: [PendingChatAttachment] = []
    }

    private var drafts: [Scope: Draft] = [:]

    public init() {}

    public func attachments(in scope: Scope) -> [PendingChatAttachment] {
        drafts[scope]?.attachments ?? []
    }

    public mutating func ticket(for scope: Scope) -> Ticket {
        let draft = drafts[scope] ?? Draft()
        drafts[scope] = draft
        return Ticket(scope: scope, draftID: draft.id)
    }

    public func isCurrent(_ ticket: Ticket) -> Bool {
        drafts[ticket.scope]?.id == ticket.draftID
    }

    @discardableResult
    public mutating func append(_ item: PendingChatAttachment, for ticket: Ticket) -> Bool {
        guard isCurrent(ticket) else { return false }
        drafts[ticket.scope]?.attachments.append(item)
        return true
    }

    public mutating func remove(_ attachment: PendingChatAttachment, in scope: Scope) {
        drafts[scope]?.attachments.removeAll { $0.id == attachment.id }
    }

    public mutating func restore(_ items: [PendingChatAttachment], in scope: Scope) {
        let attachments = ComposerSendRecovery.restoredQueuedAttachments(current: attachments(in: scope), restored: items)
        drafts[scope] = Draft(attachments: attachments)
    }

    public mutating func submission(for scope: Scope) -> Submission {
        Submission(ticket: ticket(for: scope), attachments: attachments(in: scope))
    }

    public func matches(_ submission: Submission) -> Bool {
        isCurrent(submission.ticket) && attachments(in: submission.ticket.scope) == submission.attachments
    }

    /// Retire the exact accepted draft. A changed shelf stays with its own
    /// conversation, and an older completion cannot clear a new one.
    public mutating func accept(_ submission: Submission) {
        guard isCurrent(submission.ticket) else { return }
        let sent = Set(submission.attachments.map(\.id))
        let remaining = attachments(in: submission.ticket.scope).filter { !sent.contains($0.id) }
        drafts[submission.ticket.scope] = remaining.isEmpty ? nil : Draft(attachments: remaining)
    }

    public mutating func removeAll() {
        drafts.removeAll()
    }
}
