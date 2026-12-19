import Foundation

/// One image occurrence in the displayed transcript.  The same attachment
/// can appear in more than one message, so a path alone is not its identity.
public struct ConversationImage: Hashable, Identifiable, Sendable {
    public enum Origin: Hashable, Sendable {
        case screenshot
        case attachment(position: Int, path: String)
    }

    public struct ID: Hashable, Sendable {
        public let messageID: String
        public let origin: Origin

        public init(messageID: String, origin: Origin) {
            self.messageID = messageID
            self.origin = origin
        }
    }

    public let id: ID

    public static func ordered(in transcript: [Message], includesHostedImages: Bool) -> [Self] {
        transcript.flatMap { references(in: $0, includesHostedImages: includesHostedImages) }
    }

    public static func references(in message: Message, includesHostedImages: Bool) -> [Self] {
        guard message.queued != true, message.queueId != message.id, isRouteID(message.id) else { return [] }
        if message.kind == .screen,
           message.png?.isEmpty == false || includesHostedImages && message.hasImage == true {
            return [Self(id: ID(messageID: message.id, origin: .screenshot))]
        }
        guard includesHostedImages, message.kind == .text, let text = message.text,
              text.contains("<attached-image") else { return [] }
        return ChatAttachments.split(text).images.enumerated().compactMap { position, path in
            guard attachmentFetchPath(path) != nil else { return nil }
            return Self(id: ID(messageID: message.id, origin: .attachment(position: position, path: path)))
        }
    }

    public func isCurrentOriginal(
        in state: CompanionState, threadID: String, scope: ConversationAttachment.TranscriptScope
    ) -> Bool {
        guard case let .attachment(position, path) = id.origin,
              Self.isRouteID(threadID),
              let row = scope.currentMessage(id.messageID, threadID: threadID, in: state) else { return false }
        return Self.references(in: row, includesHostedImages: true).contains { candidate in
            guard case let .attachment(candidatePosition, candidatePath) = candidate.id.origin else { return false }
            return candidatePosition == position && candidatePath.utf8.elementsEqual(path.utf8)
        }
    }

    /// Fetch only the registered basename through the attachment store.
    /// Restrict new previews to stored attachment paths rather than letting a
    /// URL or an unrelated disk path name an image with the same basename.
    public static func attachmentFetchPath(_ path: String) -> String? {
        guard !path.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || [0x85, 0x2028, 0x2029].contains($0.value)
        }) else { return nil }
        let normalized: String
        if path.hasPrefix("/"), !path.contains("\\") {
            normalized = path
        } else {
            let prefix = Array(path.utf8.prefix(3))
            guard prefix.count == 3, (65...90).contains(prefix[0]) || (97...122).contains(prefix[0]),
                  prefix[1] == 58, prefix[2] == 47 || prefix[2] == 92 else { return nil }
            normalized = path.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        }
        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        guard components.first == "", components.count >= 3,
              components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.dropLast().last == "attachments", let name = components.last,
              UUID(uuidString: String(name.split(separator: ".").first ?? "")) != nil else { return nil }
        return ChatAttachments.fetchPath(forDiskPath: normalized)
    }

    public static func isRouteID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
