import Foundation

/// An annotation captured from an existing recording on a connected harness.
public struct MacRecordingEdit: Sendable {
    public let reference: MacSavedRecording
    public let correction: String
    public let comment: String
    public let transcript: String

    let expectedAt: Double
    let expectedReview: RecordingReview?
    let origin: URL

    private static let textLimit = 12_000

    public init?(message: Message, target: MacComposerTarget) {
        switch target.address.host {
        case .thisMac(let origin), .server(_, _, let origin):
            self.origin = origin
        case .nativeThisMac:
            return nil
        }
        guard let reference = MacSavedRecording(message: message, target: target),
              target.threadId.utf8.count <= 128, message.id.utf8.count <= 128,
              Self.isSafePath(reference.recording.path),
              reference.recording.engine == "apple-on-device",
              Self.validTimestamp(message.at),
              message.recordingReview.map(Self.validExpectedReview) != false
        else { return nil }
        self.reference = reference
        self.correction = message.recordingReview?.correction ?? ""
        self.comment = message.recordingReview?.comment ?? ""
        self.transcript = reference.recording.transcript
        self.expectedAt = message.at
        self.expectedReview = message.recordingReview
    }

    public func matches(target: MacComposerTarget?, message: Message?) -> Bool {
        guard let target, let message,
              target.generation == reference.target.generation,
              target.address.attachmentCopyContext.utf8.elementsEqual(reference.target.address.attachmentCopyContext.utf8),
              matchesRecording(message)
        else { return false }
        return Self.sameReview(message.recordingReview, expectedReview)
    }

    public func canSave(correction: String, comment: String) -> Bool {
        correction.utf16.count <= Self.textLimit && comment.utf16.count <= Self.textLimit &&
            (!correction.utf8.elementsEqual(self.correction.utf8) || !comment.utf8.elementsEqual(self.comment.utf8))
    }

    func matchesRecording(_ message: Message) -> Bool {
        guard let candidate = MacSavedRecording(message: message, target: reference.target),
              candidate.messageID.utf8.elementsEqual(reference.messageID.utf8), message.at == expectedAt
        else { return false }
        let recording = reference.recording
        return candidate.recording.path.utf8.elementsEqual(recording.path.utf8) &&
            candidate.recording.mime.utf8.elementsEqual(recording.mime.utf8) &&
            candidate.recording.transcript.utf8.elementsEqual(recording.transcript.utf8) &&
            candidate.recording.engine.utf8.elementsEqual(recording.engine.utf8)
    }

    func accepts(_ review: RecordingReview) -> Bool {
        guard let correction = review.correction, let comment = review.comment else { return false }
        return Self.validTimestamp(review.updatedAt) && canSave(correction: correction, comment: comment)
    }

    static func sameReview(_ lhs: RecordingReview?, _ rhs: RecordingReview?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (let lhs?, let rhs?):
            return lhs.updatedAt == rhs.updatedAt && sameText(lhs.correction, rhs.correction) &&
                sameText(lhs.comment, rhs.comment)
        default: return false
        }
    }

    private static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (let lhs?, let rhs?): return lhs.utf8.elementsEqual(rhs.utf8)
        default: return false
        }
    }

    private static func validTimestamp(_ value: Double) -> Bool {
        (0...9_007_199_254_740_991).contains(value)
    }

    private static func validExpectedReview(_ review: RecordingReview) -> Bool {
        validTimestamp(review.updatedAt) && (review.correction?.utf16.count ?? 0) <= textLimit &&
            (review.comment?.utf16.count ?? 0) <= textLimit
    }

    private static func isSafePath(_ path: String) -> Bool {
        let prefix = "/api/attachments/"
        let suffix = ".wav"
        guard path.utf8.count <= 256, path.hasPrefix(prefix), path.hasSuffix(suffix) else { return false }
        return MacSavedRecording.isRouteID(String(path.dropFirst(prefix.count).dropLast(suffix.count)))
    }
}
