// Composer send recovery — when an optimistic clear should come back.
//
// ChatView clears the draft as soon as the user sends.  If the transport
// fails after the harness already folded the user line, restoring on `!ok`
// alone puts the text back even though the bubble is already in the
// transcript.  Gate restore on whether that outgoing line actually landed.
import Foundation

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
        transcript: [Message]
    ) -> Bool {
        for message in transcript where message.role == .user {
            if message.id == clientNonce || message.queueId == clientNonce { return true }
            if !priorUserMessageIDs.contains(message.id), message.text == sentText { return true }
        }
        return false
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

    /// The draft to show after a queued message is taken back to the composer.
    ///
    /// The phone replaces an empty draft with the message that was taken
    /// back. The desktop app puts the restored text first and keeps
    /// what was typed since after it, so nothing the person wrote while the
    /// message waited is lost. The Mac follows the desktop's order.
    public static func restoredQueuedDraft(current: String, restored: String) -> String {
        if restored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return current }
        if current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return restored }
        return trimmingTrailingWhitespace(restored) + "\n\n" + current
    }

    /// The attachment shelf after a queued message is taken back to the composer.
    ///
    /// The message's own files come back first, in the order they were sent,
    /// and a file already on the shelf is not added twice.  Anything
    /// the person picked while the message waited stays after them.
    public static func restoredQueuedAttachments(
        current: [PendingChatAttachment],
        restored: [PendingChatAttachment]
    ) -> [PendingChatAttachment] {
        guard !restored.isEmpty else { return current }
        let returning = Set(restored.map(\.id))
        return restored + current.filter { !returning.contains($0.id) }
    }

    /// The text without the whitespace that ends it, the way the desktop
    /// app trims a restored draft before it joins two of them.
    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        var result = text
        while let last = result.last, last == " " || last == "\n" || last == "\t" || last == "\r" {
            result.removeLast()
        }
        return result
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
