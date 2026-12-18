import Foundation

/// A read-only view of the historical paths recorded in a local conversation.
public struct NativeConversationVersions: Sendable {
    public struct Version: Identifiable, Sendable {
        public let id: Data
        public let isSaved: Bool
        public let preview: String
        fileprivate let snapshotID: UUID
    }

    public struct Line: Identifiable, Sendable {
        public let id: Data
        public let role: Message.Role
        public let text: String
    }

    private enum Parent: Sendable {
        case linked(Data)
        case explicitRoot
        case unspecified
    }

    private struct Node: Sendable {
        let line: Line
        let parent: Parent
        let at: Double
        let hasSavedMarker: Bool
    }

    private enum Resolution {
        case visiting, valid, invalid
    }

    private static let maximumRows = 10_000
    private static let maximumBytes = 32 * 1_024 * 1_024
    private let snapshotID: UUID
    private let nodes: [Data: Node]
    public let versions: [Version]

    @concurrent public static func load(database: DatabaseService, for target: MacComposerTarget) async throws -> Self {
        guard target.address.host == .nativeThisMac, case .bot(let botID) = target.destination,
              ConversationImage.isRouteID(botID), ConversationImage.isRouteID(target.threadId),
              let snapshot = try await database.companionTranscriptExportSnapshot(
                  threadId: target.threadId, includeMessages: true, expectedOwner: target.destination,
                  maximumRecords: maximumRows + 1, maximumBytes: maximumBytes
              ) else { throw NativeConversationTranscriptExport.ExportError.unavailable }
        try Task.checkCancellation()
        guard snapshot.records.count <= maximumRows else { throw NativeConversationTranscriptExport.ExportError.tooLarge }
        return try Self(records: snapshot.records, threadID: target.threadId)
    }

    public func messages(for version: Version) -> [Line] {
        guard version.snapshotID == snapshotID else { return [] }
        var lines: [Line] = []
        var current: Data? = version.id
        while let id = current, let node = nodes[id] {
            guard !Task.isCancelled else { return [] }
            lines.append(node.line)
            if case .linked(let parent) = node.parent { current = parent } else { current = nil }
        }
        return lines.reversed()
    }

    private init(records: [MessageRecord], threadID: String) throws {
        let snapshotID = UUID()
        self.snapshotID = snapshotID
        var candidates: [Data: Node] = [:]
        var linkedParents: Set<Data> = []
        var savedIDs: Set<Data> = []
        for record in records {
            try Task.checkCancellation()
            guard record.threadId.utf8.elementsEqual(threadID.utf8) else {
                throw NativeConversationTranscriptExport.ExportError.incomplete
            }
            guard let node = Self.node(from: record) else { continue }
            let id = node.line.id
            guard candidates.updateValue(node, forKey: id) == nil else {
                throw NativeConversationTranscriptExport.ExportError.incomplete
            }
            if case .linked(let parent) = node.parent { linkedParents.insert(parent) }
            if node.hasSavedMarker { savedIDs.insert(id) }
        }

        // A missing root marker is supported for older imports with one unambiguous linked root.
        // Standalone chronological appends carry neither links nor explicit root markers.
        let inferredRoots = linkedParents.filter { id in
            if case .unspecified? = candidates[id]?.parent { return true }
            return false
        }
        let inferredRoot = inferredRoots.count == 1 ? inferredRoots.first : nil
        let valid = try Self.validNodes(in: candidates, inferredRoot: inferredRoot)
        var ancestors: Set<Data> = []
        for id in valid {
            try Task.checkCancellation()
            if case .linked(let parent)? = candidates[id]?.parent { ancestors.insert(parent) }
        }
        var tips = valid.subtracting(ancestors)
        guard tips.count > 1 else {
            versions = []
            nodes = [:]
            return
        }

        let savedID = savedIDs.count == 1 ? savedIDs.first : nil
        if let savedID, valid.contains(savedID) { tips.insert(savedID) }
        var versions: [Version] = []
        for id in tips {
            try Task.checkCancellation()
            guard let node = candidates[id] else { continue }
            versions.append(Version(
                id: id, isSaved: id == savedID,
                preview: String(node.line.text.prefix(160)), snapshotID: snapshotID
            ))
        }
        self.versions = versions.sorted { lhs, rhs in
            if lhs.isSaved != rhs.isSaved { return lhs.isSaved }
            let lhsDate = candidates[lhs.id]?.at ?? 0
            let rhsDate = candidates[rhs.id]?.at ?? 0
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.id.lexicographicallyPrecedes(rhs.id)
        }
        try Task.checkCancellation()
        nodes = candidates.filter { valid.contains($0.key) }
    }

    /// Resolve each ancestry chain once, even when many versions share a long history.
    private static func validNodes(in nodes: [Data: Node], inferredRoot: Data?) throws -> Set<Data> {
        var resolved: [Data: Resolution] = [:]
        var valid: Set<Data> = []
        for id in nodes.keys where resolved[id] == nil {
            var path: [Data] = []
            var current = id
            var resolution: Resolution = .invalid
            ancestry: while let node = nodes[current] {
                try Task.checkCancellation()
                if let prior = resolved[current] {
                    if case .valid = prior { resolution = .valid }
                    break
                }
                resolved[current] = .visiting
                path.append(current)
                switch node.parent {
                case .linked(let parent): current = parent
                case .explicitRoot:
                    resolution = .valid
                    break ancestry
                case .unspecified:
                    if current == inferredRoot { resolution = .valid }
                    break ancestry
                }
            }
            for id in path {
                resolved[id] = resolution
                if case .valid = resolution { valid.insert(id) }
            }
        }
        return valid
    }

    private static func node(from record: MessageRecord) -> Node? {
        guard !record.id.isEmpty, !record.id.utf8.contains(0), record.createdAt.isFinite else { return nil }
        let payload = StoredTranscriptMessage(record)
        let metadata = payload.metadata
        if let json = record.metadataJSON, metadata.isEmpty, StoredTranscriptMessage.object(json) == nil { return nil }
        guard metadata["queued"] as? Bool != true,
              (metadata["queueId"] as? String)?.utf8.elementsEqual(record.id.utf8) != true else { return nil }
        let parent: Parent
        switch metadata["parentId"] {
        case nil: parent = .unspecified
        case is NSNull: parent = .explicitRoot
        case let id as String where !id.isEmpty && !id.utf8.contains(0): parent = .linked(Data(id.utf8))
        default: return nil
        }
        let id = Data(record.id.utf8)
        let role = Message.Role(rawValue: record.role) ?? .bot
        let text = lineText(record: record, payload: payload, role: role)
        return Node(
            line: Line(id: id, role: role, text: text), parent: parent, at: record.createdAt,
            hasSavedMarker: record.activeLeafId?.utf8.elementsEqual(record.id.utf8) == true
        )
    }

    private static func lineText(record: MessageRecord, payload: StoredTranscriptMessage, role: Message.Role) -> String {
        switch Message.Kind(rawValue: record.kind.isEmpty ? "text" : record.kind) ?? .unknown {
        case .activity: return "[Tool Activity]"
        case .options: return "[Approval or Options]"
        case .screen: return "[Screen Capture]"
        case .unknown: return "[Message]"
        case .text:
            if let recording = payload.metadata["recording"], !(recording is NSNull) {
                return "[Audio Recording]"
            }
            if let audio = payload.metadata["audio"], !(audio is NSNull), payload.text == nil {
                return "[Audio Recording]"
            }
            let message = Message(id: record.id, role: role, kind: .text, at: record.createdAt, text: payload.text)
            let text = NativeConversationTranscriptExport.readableMessage(message).text ?? ""
            if text.contains("<attached-") { return "[Attachment]" }
            return text.isEmpty ? "[Empty Message]" : text
        }
    }
}
