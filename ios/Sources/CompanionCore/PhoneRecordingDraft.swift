import Foundation

/// Both Apple clients use the same conditional write on capable servers.
struct RecordingEditRequest: Encodable, Sendable {
    struct Payload: Encodable, Sendable {
        let expectedAt: Double
        let expectedPath: String
        let expectedReview: RecordingReview?
        let correction: String
        let comment: String
    }
    let recordingEdit: Payload
}

/// A sheet edits one saved recording.  The host can return an updated message
/// before or after its stream delivers the same annotation.
public struct PhoneRecordingDraft: Sendable {
    public let threadID: String
    public let messageID: String
    public let transcript: String
    public var correction: String
    public var comment: String

    private let recording: IncomingRecording
    private let sentAt: Double
    private let original: RecordingReview?
    public static let limit = 12_000

    public init?(threadID: String, message: Message) {
        guard ConversationImage.isRouteID(threadID), ConversationImage.isRouteID(message.id),
              message.role == .user, message.kind == .text, message.queued != true, message.queueId != message.id,
              let recording = message.recording, recording.mime == "audio/wav",
              message.at.isFinite, !recording.path.isEmpty else { return nil }
        self.threadID = threadID
        messageID = message.id
        sentAt = message.at
        self.recording = recording
        transcript = recording.transcript
        original = message.recordingReview
        correction = original?.correction ?? ""
        comment = original?.comment ?? ""
    }

    public var withinLimit: Bool {
        correction.utf16.count <= Self.limit && comment.utf16.count <= Self.limit
    }

    public var hasChanges: Bool {
        !correction.utf8.elementsEqual((original?.correction ?? "").utf8) ||
            !comment.utf8.elementsEqual((original?.comment ?? "").utf8)
    }

    var scopedRequest: RecordingEditRequest? {
        guard withinLimit, hasChanges, MacRecordingEdit.validTimestamp(sentAt),
              MacRecordingEdit.isSafePath(recording.path),
              original.map(MacRecordingEdit.validExpectedReview) != false else { return nil }
        return RecordingEditRequest(recordingEdit: .init(
            expectedAt: sentAt, expectedPath: recording.path, expectedReview: original,
            correction: correction, comment: comment
        ))
    }

    public func matches(_ message: Message) -> Bool {
        sameRecording(message) && sameReview(original, message.recordingReview)
    }

    public func verifiedMessage(from response: Message, current: Message) -> Message? {
        guard withinLimit, hasChanges, sameRecording(response), sameRecording(current),
              let receipt = response.recordingReview, receipt.updatedAt.isFinite, receipt.updatedAt >= 0,
              receipt.correction?.utf8.elementsEqual(correction.utf8) == true,
              receipt.comment?.utf8.elementsEqual(comment.utf8) == true,
              sameReview(current.recordingReview, original) || sameReview(current.recordingReview, receipt)
        else { return nil }
        // Keep newer unrelated message changes that arrived during the request.
        var updated = current
        updated.recordingReview = receipt
        return updated
    }

    private func sameRecording(_ row: Message) -> Bool {
        guard row.id.utf8.elementsEqual(messageID.utf8), row.at == sentAt, row.kind == .text,
              row.role == .user, row.queued != true, row.queueId != row.id, let candidate = row.recording
        else { return false }
        return candidate.path.utf8.elementsEqual(recording.path.utf8) &&
            candidate.mime.utf8.elementsEqual(recording.mime.utf8) &&
            candidate.engine.utf8.elementsEqual(recording.engine.utf8) &&
            candidate.transcript.utf8.elementsEqual(transcript.utf8)
    }

    private func sameReview(_ left: RecordingReview?, _ right: RecordingReview?) -> Bool {
        func bytes(_ text: String?) -> Data? { text.map { Data($0.utf8) } }
        return left?.updatedAt == right?.updatedAt && bytes(left?.comment) == bytes(right?.comment) &&
            bytes(left?.correction) == bytes(right?.correction)
    }
}
