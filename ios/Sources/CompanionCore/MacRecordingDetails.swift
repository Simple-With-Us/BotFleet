import Foundation

/// Saved recording text for display in a transcript row.
public struct MacRecordingDetails: Equatable, Sendable {
    public let transcript: String?
    public let correction: String?
    public let note: String?
    public let translation: String?
    public let language: String?

    public init?(message: Message) {
        guard !message.id.isEmpty, message.role == .user, message.kind == .text,
              message.queued != true, message.queueId != message.id,
              message.command == nil, message.card == nil, message.tool == nil,
              let recording = message.recording else { return nil }

        transcript = Self.nonblank(recording.transcript)
        correction = Self.nonblank(message.recordingReview?.correction)
        note = Self.nonblank(message.recordingReview?.comment)
        translation = Self.nonblank(message.translation?.text)
        language = translation == nil ? nil : Self.nonblank(message.translation?.language)
    }

    private static func nonblank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
