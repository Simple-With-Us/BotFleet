// Composer send recovery — when an optimistic clear should come back.
//
// ChatView clears the draft as soon as the user sends.  If the transport
// fails after the harness already folded the user line, restoring on `!ok`
// alone puts the text back even though the bubble is already in the
// transcript.  Gate restore on whether that outgoing line actually landed.
import Foundation

public enum SendDelivery: Equatable, Sendable {
    case accepted(queueID: String?, requiresExactReceipt: Bool = false)
    case rejected
    case unconfirmed
    case ignored(String)

    public init(receipt: SendMessageResult, threadID: String, clientNonce: UUID) {
        guard receipt.ok != false,
              receipt.threadId == nil || receipt.threadId == threadID,
              receipt.clientNonce == nil || receipt.clientNonce == clientNonce else {
            self = .unconfirmed
            return
        }
        let requiresExactReceipt = receipt.clientNonce != nil
        if let ignored = receipt.ignored, !ignored.isEmpty {
            self = .ignored(ignored)
        } else if receipt.queued == true {
            if let id = receipt.queueId, !id.isEmpty {
                self = .accepted(queueID: id, requiresExactReceipt: requiresExactReceipt)
            } else {
                self = .unconfirmed
            }
        } else {
            self = receipt.ok == true || receipt.steered == true
                ? .accepted(queueID: nil, requiresExactReceipt: requiresExactReceipt) : .unconfirmed
        }
    }

    public init(failure: Error) {
        // A timeout or gateway error can follow an accepted POST.
        switch failure {
        case APIError.badURL:
            self = .rejected
        case let APIError.status(code, _) where [400, 401, 403, 404, 409, 413, 415, 422].contains(code):
            self = .rejected
        default:
            self = .unconfirmed
        }
    }

    public var accepted: Bool {
        if case .accepted = self { return true }
        return false
    }
}

public enum ComposerSendRecovery {
    /// Whether to put a cleared draft back after `send` reports failure.
    public static func shouldRestoreClearedDraft(
        sendSucceeded: Bool,
        clientNonce: String,
        sentText: String,
        priorUserMessageIDs: Set<String>,
        transcript: [Message]
    ) -> Bool {
        if sendSucceeded { return false }
        return !outgoingLineLanded(
            clientNonce: clientNonce,
            sentText: sentText,
            priorUserMessageIDs: priorUserMessageIDs,
            transcript: transcript
        )
    }

    /// True when the outgoing user line is already in the held transcript.
    public static func outgoingLineLanded(
        clientNonce: String,
        sentText: String,
        priorUserMessageIDs: Set<String>,
        transcript: [Message],
        allowLegacyText: Bool = true
    ) -> Bool {
        let nonce = UUID(uuidString: clientNonce)
        for message in transcript where message.role == .user {
            if matchesReceipt(message, pendingID: clientNonce, clientNonce: nonce) { return true }
            if allowLegacyText, message.clientNonce == nil, message.queueId == nil,
               !priorUserMessageIDs.contains(message.id), message.text == sentText { return true }
        }
        return false
    }

    static func matchesReceipt(
        _ message: Message, pendingID: String, clientNonce: UUID?, queueID: String? = nil
    ) -> Bool {
        guard message.role == .user else { return false }
        if let reported = message.clientNonce, let clientNonce { return reported == clientNonce }
        if message.id == pendingID || message.id == clientNonce?.uuidString { return true }
        guard let deliveredQueueID = message.queueId else { return false }
        return deliveredQueueID == pendingID || deliveredQueueID == queueID || deliveredQueueID == clientNonce?.uuidString
    }

    /// Draft text when opening slash commands from the + sheet.
    ///
    /// An empty field becomes `/`.  Non-empty text that does not already
    /// start with `/` keeps what the user typed and prefixes `/` so the
    /// command HUD can open without discarding the prompt.
    public static func slashCommandDraft(from draft: String) -> String {
        if draft.hasPrefix("/") { return draft }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "/" }
        return "/" + draft
    }

    /// Whether + sheet dismissal should return focus to the composer field.
    public static func shouldReassertComposerFocusAfterPlusDismisses(
        wasShowingPlus: Bool,
        isShowingPlus: Bool,
        focusAfterDismiss: Bool
    ) -> Bool {
        focusAfterDismiss && wasShowingPlus && !isShowingPlus
    }
}
