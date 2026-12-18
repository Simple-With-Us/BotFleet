import Foundation

/// A host capability and an exact active leaf are required before these writes.
public enum ScopedConversationActions {
    public enum Kind: String, Encodable, Hashable, Sendable {
        case edit, retry, regenerate
    }

    public struct Action: Hashable, Sendable {
        public let kind: Kind
        public let sourceID: String
        public let anchorID: String

        fileprivate init(_ kind: Kind, source: Message, anchor: Message) {
            self.kind = kind
            sourceID = source.id
            anchorID = anchor.id
        }
    }

    public struct Branch: Sendable {
        private let visible: [String: Message]
        public let retry: Action?
        public let regenerate: Action?

        public init?(visible: [Message], expectedLeafID: String) {
            let saved = visible.filter { $0.queued != true && $0.queueId != $0.id }
            guard saved.last?.id == expectedLeafID,
                  saved.allSatisfy({ ScopedConversationActions.isID($0.id) }) else { return nil }
            var byID: [String: Message] = [:]
            for (index, row) in saved.enumerated() {
                guard byID.updateValue(row, forKey: row.id) == nil,
                      index == 0 || row.parentId == saved[index - 1].id else { return nil }
            }
            if let parent = saved.first?.parentId, byID[parent] != nil { return nil }
            self.visible = byID

            let lastFailure = saved.last.flatMap { row in
                row.role == .bot && row.kind == .activity && row.tool?.name.hasPrefix("error:") == true ? row : nil
            }
            let lastConversationRow = saved.last { Self.isStarter($0) || ($0.role == .bot && $0.kind == .text) }
            let anchor = lastFailure ?? lastConversationRow
            if let anchor, let index = saved.lastIndex(where: { $0.id == anchor.id }),
               let source = saved.prefix(index).last(where: Self.isStarter),
               Self.isWritable(source, in: byID) {
                retry = lastFailure != nil && lastConversationRow?.id == source.id && anchor.command == nil
                    ? Action(.retry, source: source, anchor: anchor) : nil
                regenerate = lastFailure == nil && anchor.role == .bot && anchor.kind == .text && anchor.command == nil
                    && anchor.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? Action(.regenerate, source: source, anchor: anchor) : nil
            } else {
                retry = nil
                regenerate = nil
            }
        }

        public func edit(_ id: String) -> Action? {
            guard let row = visible[id], Self.isWritable(row, in: visible) else { return nil }
            return Action(.edit, source: row, anchor: row)
        }

        public func contains(_ action: Action) -> Bool {
            switch action.kind {
            case .edit: edit(action.anchorID) == action
            case .retry: retry == action
            case .regenerate: regenerate == action
            }
        }

        public func canSwitchVersion(from sourceID: String, to destination: Message) -> Bool {
            guard sourceID != destination.id, ScopedConversationActions.isID(destination.id),
                  visible[destination.id] == nil, let source = visible[sourceID],
                  Self.isStarter(source), Self.isStarter(destination),
                  source.command == nil, destination.command == nil else { return false }
            return source.role == destination.role && source.parentId == destination.parentId
        }

        private static func isStarter(_ row: Message) -> Bool {
            (row.role == .user || row.role == .system) && row.kind == .text
                && row.queued != true && row.queueId != row.id
        }

        private static func isWritable(_ row: Message, in branch: [String: Message]) -> Bool {
            guard ScopedConversationActions.isPlainStarter(row) else { return false }
            guard let replyID = row.replyToId else { return true }
            var parent = row.parentId
            while let id = parent, let ancestor = branch[id] {
                if id == replyID { return ancestor.kind == .text }
                parent = ancestor.parentId
            }
            return false
        }
    }

    public static func isID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 200 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public static func editedText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 * 1024, !trimmed.utf8.contains(0),
              !hasMarkup(trimmed) else { return nil }
        return trimmed
    }

    public static func hasAttachmentPayload(_ row: Message) -> Bool {
        row.recording != nil || row.recordingReview != nil || row.hasImage == true || row.png != nil
            || row.mime != nil || row.audio?.isEmpty == false
            || row.fileComments?.isEmpty == false || row.text.map(hasMarkup) == true
    }

    private static func hasMarkup(_ text: String) -> Bool {
        text.range(of: #"<\s*/?\s*(?:attached[-_]|file[-_]comments|pasted[-_]text)|/api/attachments/"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isPlainStarter(_ row: Message) -> Bool {
        guard row.role == .user, row.kind == .text, row.queueId == nil, row.steered != true, row.command == nil,
              row.automationSource == nil, row.comm == nil, row.from == nil, row.card == nil, row.tool == nil,
              !hasAttachmentPayload(row), let text = row.text,
              WebhookMessageView.parse(text) == nil, ImessageMessageView.parse(text) == nil else { return false }
        return text.utf8.count <= 64 * 1024 && editedText(text) != nil
    }

    struct RerunBody: Encodable {
        let scope: Scope

        struct Scope: Encodable {
            let threadId: String
            let expectedActiveLeafId: String
            let requestId: String
            let action: Kind
            let anchorMessageId: String
            let text: String?
        }
    }

    struct VersionBody: Encodable {
        let scope: Scope

        struct Scope: Encodable {
            let threadId: String
            let expectedActiveLeafId: String
            let requestId: String
            let messageId: String
        }
    }

    struct Receipt: Decodable {
        let ok: Bool
        let threadId: String
        let messageId: String?
        let activeLeafId: String

        func confirmedLeaf(for threadID: String, previousLeaf: String, startsTurn: Bool) -> String? {
            guard ok, threadId.utf8.elementsEqual(threadID.utf8), ScopedConversationActions.isID(activeLeafId),
                  activeLeafId != previousLeaf else { return nil }
            if startsTurn {
                guard messageId == activeLeafId else { return nil }
            }
            return activeLeafId
        }
    }
}

/// Persisted comment metadata is decoded together with the row so scoped
/// actions never replace a document prompt with only its visible bubble text.
public struct MessageFileComment: Codable, Hashable, Sendable {
    public struct Anchor: Codable, Hashable, Sendable {
        public enum Boundary: Codable, Hashable, Sendable {
            case number(Int)
            case cell(String)

            public init(from decoder: any Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let number = try? value.decode(Int.self) { self = .number(number) }
                else { self = .cell(try value.decode(String.self)) }
            }

            public func encode(to encoder: any Encoder) throws {
                var value = encoder.singleValueContainer()
                switch self {
                case let .number(number): try value.encode(number)
                case let .cell(cell): try value.encode(cell)
                }
            }
        }

        public let kind: String?
        public let start: Boundary?
        public let end: Boundary?
        public let page: Int?
        public let sheet: String?
        public let offset: Int?
        public let length: Int?
    }

    // Older exported rows can carry only selectedText. Any comment,
    // including an incomplete one, still blocks a plain-text rewrite.
    public let kind: String?
    public let path: String?
    public let name: String?
    public let anchor: Anchor?
    public let quote: String?
    public let selectedText: String?
    public let before: String?
    public let after: String?
    public let note: String?
}
