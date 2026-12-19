import Foundation

/// One index for the selected transcript, shared by playback and editing.
/// Rebuild it on reducer changes, never on a keystroke in the editor.
public struct MacRecordingTranscript: Sendable {
    public let target: MacComposerTarget
    private let recordings: [String: Message]
    private let editable: Bool
    private let editablePath: Set<Data>?

    public init?(target: MacComposerTarget, state: CompanionState) {
        let thread = target.threadId
        guard MacSavedRecording.isRouteID(thread) else { return nil }
        let tasks: [BotTask]
        let primary: Bool
        let leaf: String?
        switch target.destination {
        case .bot(let id):
            let bots = state.bots.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard MacSavedRecording.isRouteID(id), bots.count == 1, let bot = bots.first,
                  bot.hidden != true else { return nil }
            tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(thread.utf8) }
            primary = bot.threadId.utf8.elementsEqual(thread.utf8)
            guard primary || tasks.count == 1 else { return nil }
            leaf = bot.activeLeafId
        case .room(let id):
            let rooms = state.rooms.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard MacSavedRecording.isRouteID(id), rooms.count == 1, let room = rooms.first else { return nil }
            tasks = (room.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(thread.utf8) }
            guard room.threadId.utf8.elementsEqual(thread.utf8) || tasks.count == 1 else { return nil }
            primary = false
            leaf = nil
        }
        guard tasks.count <= 1 else { return nil }
        self.target = target
        let rows = state.transcript(forThread: thread)
        // Native playback is chronological. When a branch is known, only
        // its visible recordings can enter the editor.
        if target.address.host == .nativeThisMac, primary, let leaf {
            let path = ConversationAttachment.TranscriptScope.activeRows(rows, leaf: leaf)
            editablePath = Set(path.keys.map { Data($0.utf8) })
        } else {
            editablePath = nil
        }
        var canWrite = tasks.first?.archivedAt == nil
        if primary && state.conversationBranchesSupported && leaf != nil {
            recordings = ConversationAttachment.TranscriptScope.activeRows(rows, leaf: leaf)
                .filter { $0.value.recording != nil }
        } else {
            // Without a leaf, allow playback of a single linear page.  A
            // named leaf missing from this page must still fail closed.
            if state.conversationBranchesSupported {
                if primary { canWrite = false }
                for (previous, row) in zip(rows, rows.dropFirst()) {
                    if row.parentId?.utf8.elementsEqual(previous.id.utf8) != true {
                        if primary { return nil }
                        canWrite = false
                        break
                    }
                }
            }
            var seen = Set<String>()
            var index: [String: Message] = [:]
            for row in rows {
                guard seen.insert(row.id).inserted else { return nil }
                if row.recording != nil { index[row.id] = row }
            }
            recordings = index
        }
        editable = canWrite
    }

    public func message(for reference: MacSavedRecording, editing: Bool) -> Message? {
        guard target == reference.target, !editing || editable,
              !editing || editablePath?.contains(Data(reference.messageID.utf8)) != false,
              let row = recordings[reference.messageID],
              row.id.utf8.elementsEqual(reference.messageID.utf8) else { return nil }
        return row
    }
}

public enum NativeRecordingReviewError: Error, Sendable {
    case changed
    case importPending
}

/// An annotation captured from an existing recording on a specific host.
public struct MacRecordingEdit: Sendable {
    public let reference: MacSavedRecording
    public let correction: String
    public let comment: String
    public let transcript: String

    let expectedAt: Double
    let expectedReview: RecordingReview?
    let origin: URL?
    private let expectedText: String?
    private let expectedParent: String?

    private static let textLimit = 12_000

    public init?(message: Message, target: MacComposerTarget) {
        switch target.address.host {
        case .thisMac(let origin), .server(_, _, let origin):
            self.origin = origin
        case .nativeThisMac:
            self.origin = nil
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
        self.expectedText = message.text
        self.expectedParent = message.parentId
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
        if reference.target.address.host == .nativeThisMac {
            guard Self.sameText(expectedText, message.text),
                  Self.sameText(expectedParent, message.parentId) else { return false }
        }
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
