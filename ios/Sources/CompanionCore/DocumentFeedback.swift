import Foundation

/// A text attachment named by a stored prompt. Keep the original value for
/// the comment contract and use only its generated basename for the read.
public struct DocumentFeedbackAttachment: Hashable, Identifiable, Sendable {
    public let path: String
    public let name: String
    public var id: String { path }
    public var fetchPath: String { "/api/attachments/\(name)" }

    private static let contentTypes = [
        "txt": "text/plain", "md": "text/markdown", "csv": "text/csv", "json": "application/json",
    ]

    public static let maxBytes = 256 * 1_024

    private init?(path: String) {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf16.count <= 4_096,
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains)
        else { return nil }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, components.dropLast().last == "attachments",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let name = components.last else { return nil }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              id.uuidString.lowercased() == parts[0].lowercased(),
              Self.contentTypes[String(parts[1])] != nil else { return nil }
        self.path = path
        self.name = String(name)
    }

    static func acceptsSourceUpload(path: String) -> Bool {
        guard let document = Self(path: path) else { return false }
        return document.name.hasSuffix(".txt")
    }

    public static func referenced(in prompt: String) -> [Self] {
        var seen = Set<Data>()
        return ChatAttachments.split(prompt).files.compactMap { path in
            guard seen.insert(Data(path.utf8)).inserted else { return nil }
            return Self(path: path)
        }
    }

    public func isReferenced(in prompt: String) -> Bool {
        Self.referenced(in: prompt).contains { $0.path.utf8.elementsEqual(path.utf8) }
    }

    public func isReferenced(in message: Message) -> Bool {
        guard message.role == .user, message.kind == .text, message.queued != true, message.queueId != message.id,
              let prompt = message.text else { return false }
        return isReferenced(in: prompt)
    }

    func acceptsContentType(_ mime: String?) -> Bool {
        guard let mime, let ext = name.split(separator: ".").last else { return false }
        return Self.contentTypes[String(ext)] == ChatAttachments.normalizeMIME(mime)
    }

    static func decodeText(_ data: Data) throws -> String {
        guard data.count <= maxBytes else { throw DocumentFeedbackError.tooLarge }
        let text = String(decoding: data, as: UTF8.self)
        guard !text.isEmpty, text.utf8.elementsEqual(data),
              !text.unicodeScalars.contains(where: {
                  // Tabs and line terminators belong in plain text. Other
                  // low control bytes can indicate binary data with a text extension.
                  ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127
              }) else { throw DocumentFeedbackError.notText }
        return text
    }
}

public enum DocumentFeedbackDestination: Hashable, Sendable {
    case activeBot(String)
    case retainedBot(String)
    case room(String)
}

public struct DocumentFeedbackComment: Encodable, Equatable, Sendable {
    public struct Anchor: Encodable, Equatable, Sendable {
        public let kind = "passage"
        public let offset: Int
        public let length: Int
    }

    public static let maxQuote = 4_000
    public static let maxNote = 2_000

    public let kind = "file"
    public let path: String
    public let name: String
    public let anchor: Anchor
    public let quote: String
    public let note: String

    public init(attachment: DocumentFeedbackAttachment, text: String, selection: NSRange, note: String) throws {
        guard let quote = Self.selectedPassage(in: text, selection: selection) else {
            throw DocumentFeedbackError.selectText
        }
        guard selection.length <= Self.maxQuote else { throw DocumentFeedbackError.quoteTooLong }
        guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DocumentFeedbackError.enterNote
        }
        guard note.utf16.count <= Self.maxNote else { throw DocumentFeedbackError.noteTooLong }
        path = attachment.path
        name = attachment.name
        anchor = Anchor(offset: selection.location, length: selection.length)
        self.quote = quote
        self.note = note
    }

    /// TextKit gives UTF-16 offsets. Walk Swift Character boundaries so an
    /// index inside a surrogate pair or grapheme cannot be rounded silently.
    public static func selectedPassage(in text: String, selection: NSRange) -> String? {
        let length = text.utf16.count
        guard selection.location >= 0, selection.location < length,
              selection.length > 0, selection.length <= length - selection.location else { return nil }
        let endOffset = selection.location + selection.length
        var index = text.startIndex
        var offset = 0
        var start: String.Index?
        while offset < endOffset {
            if offset == selection.location { start = index }
            let next = text.index(after: index)
            offset += text[index..<next].utf16.count
            index = next
        }
        guard let start, offset == endOffset else { return nil }
        return String(text[start..<index])
    }
}

/// Keep one idempotency key for an unchanged draft across failed responses.
public struct DocumentFeedbackDraft: Sendable {
    public struct Submission: Sendable {
        public let comment: DocumentFeedbackComment
        public let idempotencyKey: String
    }

    public var selection = NSRange(location: NSNotFound, length: 0)
    public var note = ""
    private var lastSubmission: Submission?

    public init() {}

    public mutating func prepare(attachment: DocumentFeedbackAttachment, text: String) throws -> Submission {
        let comment = try DocumentFeedbackComment(attachment: attachment, text: text, selection: selection, note: note)
        if let lastSubmission, lastSubmission.comment == comment,
           lastSubmission.comment.path.utf8.elementsEqual(comment.path.utf8),
           lastSubmission.comment.quote.utf8.elementsEqual(comment.quote.utf8),
           lastSubmission.comment.note.utf8.elementsEqual(comment.note.utf8) { return lastSubmission }
        let next = Submission(comment: comment, idempotencyKey: UUID().uuidString)
        lastSubmission = next
        return next
    }
}

public enum DocumentFeedbackError: LocalizedError {
    case notText, tooLarge, selectText, enterNote, quoteTooLong, noteTooLong

    public var errorDescription: String? {
        switch self {
        case .notText: return "This attachment is not a supported UTF-8 text document."
        case .tooLarge: return "This document is larger than 256 KB."
        case .selectText: return "Select the passage you want to comment on."
        case .enterNote: return "Enter your feedback before sending."
        case .quoteTooLong: return "Select a shorter passage, up to 4,000 characters."
        case .noteTooLong: return "Shorten your feedback to 2,000 characters or fewer."
        }
    }
}

/// Even a same-origin redirect cannot choose a different attachment or send target.
final class DocumentFeedbackRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
