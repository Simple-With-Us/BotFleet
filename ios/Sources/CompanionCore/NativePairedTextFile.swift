import Foundation

/// A paired send carries only validated UTF-8 bytes from one selected text file.
public struct NativePairedTextFile: Sendable {
    public static let maxBytes = 131_072
    public let data: Data

    public init?(data: Data) {
        guard data.count <= Self.maxBytes, (try? DocumentFeedbackAttachment.decodeText(data)) != nil else { return nil }
        self.data = data
    }

    public init?(selection: PendingChatAttachment) {
        let name = selection.name
        guard selection.kind == .file, !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let isPlainText = ChatAttachments.normalizeMIME(selection.mime) == "text/plain"
            && (name as NSString).pathExtension.lowercased() == "txt"
        guard isPlainText || ChatAttachments.isSourceFile(named: name) else { return nil }
        self.init(data: selection.data)
    }
}

enum NativePairedTextFileInputError: LocalizedError {
    case invalidPrompt
    case promptTooLong
    case requestTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidPrompt: "Enter a message to send with this text file."
        case .promptTooLong: "The message is too long to send with this text file."
        case .requestTooLarge: "This message and text file are too large to send together."
        }
    }
}
