import Foundation

/// A transcript marker can identify a stored file. The host checks ownership
/// again before reading it. Never send or open the path from the transcript.
public struct ConversationAttachment: Hashable, Sendable {
    public let threadID: String
    public let messageID: String
    public let filename: String
    public let contentType: String
    private let pathBytes: Data
    private let isReply: Bool

    static let contentTypes = [
        "txt": "text/plain", "md": "text/markdown", "csv": "text/csv", "json": "application/json",
        "pdf": "application/pdf", "zip": "application/zip", "gz": "application/gzip",
        "mp3": "audio/mpeg", "wav": "audio/wav", "ogg": "audio/ogg", "opus": "audio/opus",
        "m4a": "audio/mp4", "aac": "audio/aac", "webm": "audio/webm", "mp4": "video/mp4",
        "doc": "application/msword", "xls": "application/vnd.ms-excel",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ]

    public static func mime(for filename: String) -> String? {
        guard filename.utf8.count <= 42, filename.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let parts = filename.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              id.uuidString.lowercased().utf8.elementsEqual(parts[0].utf8) else { return nil }
        return contentTypes[String(parts[1])]
    }

    public init?(threadID: String, message: Message, path: String) {
        guard threadID.utf8.count <= 256, message.id.utf8.count <= 256,
              ConversationImage.isRouteID(threadID), ConversationImage.isRouteID(message.id),
              !path.unicodeScalars.contains(where: CharacterSet.newlines.contains),
              let name = MacChatFileItem.storedName(path), let mime = Self.mime(for: name) else { return nil }
        self.threadID = threadID
        messageID = message.id
        filename = name
        contentType = mime
        pathBytes = Data(path.utf8)
        isReply = message.role == .bot
        guard isReferenced(in: message) else { return nil }
    }

    public func isReferenced(in message: Message) -> Bool {
        guard message.id.utf8.elementsEqual(messageID.utf8), message.kind == .text,
              message.role == (isReply ? .bot : .user), message.queued != true, message.queueId != message.id,
              let text = message.text, text.utf8.count <= 256 * 1_024 else { return false }
        let named = ChatAttachments.split(text).files.filter {
            ChatAttachments.attachmentBasename($0).utf8.elementsEqual(filename.utf8)
        }
        guard named.count == 1, named[0].utf8.elementsEqual(pathBytes) else { return false }
        let encodedPath = ChatAttachments.escapeAttribute(named[0])
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var fence: Substring?
        var comment = false
        var inFileBlock = true
        var hasTarget = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if hasTarget { return true }
                inFileBlock = true
                continue
            }
            if let opening = fence {
                if trimmed.hasPrefix(opening), trimmed.allSatisfy({ $0 == opening.first }) { fence = nil }
                inFileBlock = false
                continue
            }
            if comment || line.contains("<!--") {
                if let start = line.range(of: "<!--", options: .backwards) {
                    comment = !line[start.upperBound...].contains("-->")
                } else {
                    comment = !line.contains("-->")
                }
                inFileBlock = false
                hasTarget = false
                continue
            }
            if trimmed.hasPrefix("~~~") || trimmed.hasPrefix("```") {
                fence = trimmed.prefix { $0 == trimmed.first }
                inFileBlock = false
                hasTarget = false
                continue
            }
            if inFileBlock, let tag = line.wholeMatch(of: #/<attached-file path="([^"<>]+)"[ \t]*/?>[ \t]*/#) {
                if tag.1.utf8.elementsEqual(encodedPath.utf8) { hasTarget = true }
            } else {
                inFileBlock = false
                hasTarget = false
            }
        }
        return hasTarget
    }

    public func isCurrent(in messages: [Message]) -> Bool {
        let matches = messages.filter { $0.id.utf8.elementsEqual(messageID.utf8) }
        return matches.count == 1 && isReferenced(in: matches[0])
    }

    public enum TranscriptScope: Sendable {
        case primary(activeLeafID: String?)
        case roomOrRetained

        /// A chronological fallback may show sibling replies while the
        /// selected branch loads.  Require a unique row on the active path
        /// before acting on a recording or file in that conversation.
        public func currentMessage(_ messageID: String, threadID: String, in state: CompanionState) -> Message? {
            let rows = state.transcript(forThread: threadID)
            guard state.conversationBranchesSupported, case let .primary(leaf) = self else {
                let matches = rows.filter { $0.id.utf8.elementsEqual(messageID.utf8) }
                return matches.count == 1 ? matches.first : nil
            }
            let row = Self.activeRows(rows, leaf: leaf, through: messageID)[messageID]
            return row?.id.utf8.elementsEqual(messageID.utf8) == true ? row : nil
        }

        static func activeRows(_ rows: [Message], leaf: String?, through stop: String? = nil) -> [String: Message] {
            guard let leaf, !leaf.isEmpty else { return [:] }
            var index: [String: Message] = [:]
            for row in rows {
                guard index.updateValue(row, forKey: row.id) == nil else { return [:] }
            }
            var next: String? = leaf
            var result: [String: Message] = [:]
            while let id = next, result[id] == nil,
                  let row = index[id], row.id.utf8.elementsEqual(id.utf8) {
                result[id] = row
                if let stop, id.utf8.elementsEqual(stop.utf8) { break }
                next = row.parentId
            }
            return result
        }
    }

    public func isCurrent(in state: CompanionState, scope: TranscriptScope) -> Bool {
        guard let row = scope.currentMessage(messageID, threadID: threadID, in: state) else { return false }
        return isReferenced(in: row)
    }

    var fetchPath: String { "/api/threads/\(threadID)/messages/\(messageID)/attachments/\(filename)" }

    /// A feedback document belongs to a user prompt, including its original
    /// path spelling. A bot reply or a different path with the same basename
    /// cannot authorize reading that document.
    func represents(_ document: DocumentFeedbackAttachment) -> Bool {
        !isReply && document.path.utf8.elementsEqual(pathBytes)
            && document.name.utf8.elementsEqual(filename.utf8) && document.acceptsContentType(contentType)
    }

    public func accepts(data: Data, mime: String) -> Bool {
        !data.isEmpty && data.count <= ChatAttachments.fileMaxBytes && mime.lowercased() == contentType
    }
}

public enum ConversationAttachmentError: LocalizedError {
    case unavailable
    public var errorDescription: String? { "This file is unavailable in the current conversation." }
}
