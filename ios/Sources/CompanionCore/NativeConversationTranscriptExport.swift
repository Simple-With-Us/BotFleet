import Foundation

/// The paired reader's chronological transcript, projected into an export with no live request or media data.
public enum NativeConversationTranscriptExport {
    public enum Format: String, Sendable {
        case markdown, json

        var contentType: String {
            switch self {
            case .markdown: "text/markdown; charset=utf-8"
            case .json: "application/json"
            }
        }

        var fileExtension: String {
            switch self {
            case .markdown: "md"
            case .json: "json"
            }
        }
    }

    struct Conversation: Sendable {
        var name: String
        var botName: String?
    }

    struct Snapshot: Sendable {
        var conversation: Conversation
        var records: [MessageRecord]
    }

    private struct Envelope: Encodable {
        var name: String
        var threadId: String
        var messages: [Message]
    }

    public enum ExportError: LocalizedError {
        case unavailable, incomplete, tooLarge

        public var errorDescription: String? {
            switch self {
            case .unavailable: "The current host couldn’t export this conversation."
            case .incomplete: "The complete conversation couldn’t be read."
            case .tooLarge: "This conversation is too large to save from the connected server."
            }
        }
    }

    /// Two owners or two task entries for one thread are ambiguous. Check
    /// the exact selected owner before starting and before writing a file.
    public static func isOwned(_ target: MacComposerTarget, in state: CompanionState) -> Bool {
        let threadID = target.threadId
        guard ConversationImage.isRouteID(threadID) else { return false }
        let bots = state.bots.filter { bot in
            bot.threadId.utf8.elementsEqual(threadID.utf8)
                || bot.tasks?.contains { $0.threadId.utf8.elementsEqual(threadID.utf8) } == true
        }
        let rooms = state.rooms.filter { room in
            room.threadId.utf8.elementsEqual(threadID.utf8)
                || room.tasks?.contains { $0.threadId.utf8.elementsEqual(threadID.utf8) } == true
        }
        guard bots.count + rooms.count == 1 else { return false }
        switch target.destination {
        case .bot(let id):
            guard let bot = bots.first, bot.id.utf8.elementsEqual(id.utf8),
                  state.bots.filter({ $0.id.utf8.elementsEqual(id.utf8) }).count == 1 else { return false }
            return (bot.tasks?.filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }.count ?? 0) <= 1
        case .room(let id):
            guard let room = rooms.first, room.id.utf8.elementsEqual(id.utf8),
                  state.rooms.filter({ $0.id.utf8.elementsEqual(id.utf8) }).count == 1 else { return false }
            return room.threadId.utf8.elementsEqual(threadID.utf8)
                && (room.tasks?.filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }.count ?? 0) <= 1
        }
    }

    public static func export(
        database: DatabaseService, for target: MacComposerTarget, format: Format
    ) async throws -> TranscriptExport {
        guard target.address.host == .nativeThisMac, ConversationImage.isRouteID(target.threadId),
              let snapshot = try await database.companionTranscriptExportSnapshot(
                  threadId: target.threadId, includeMessages: true, expectedOwner: target.destination
              ) else { throw ExportError.unavailable }
        return try await render(snapshot: snapshot, threadId: target.threadId, format: format)
    }

    private struct HostedEnvelope: Decodable {
        let name: String
        let threadId: String
        let messages: [Message]
        let hasMore: Bool?
    }

    @concurrent static func renderHosted(
        _ json: Data, threadId: String, botName: String?, expectedLeafID: String? = nil, format: Format
    ) async throws -> TranscriptExport {
        try Task.checkCancellation()
        guard let source = try? JSONDecoder().decode(HostedEnvelope.self, from: json),
              source.threadId.utf8.elementsEqual(threadId.utf8), source.hasMore == nil else { throw ExportError.incomplete }
        if let expectedLeafID, source.messages.last?.id.utf8.elementsEqual(expectedLeafID.utf8) != true {
            throw ExportError.incomplete
        }
        var seen = Set<Data>()
        let checksAncestry = source.messages.contains { $0.parentId != nil }
        var previous: Data?
        for row in source.messages {
            try Task.checkCancellation()
            let id = Data(row.id.utf8)
            guard !id.isEmpty, seen.insert(id).inserted, row.queued != true,
                  !checksAncestry || row.parentId.map({ Data($0.utf8) }) == previous else { throw ExportError.incomplete }
            previous = id
        }
        return try render(
            conversation: .init(name: source.name, botName: botName), messages: source.messages,
            threadId: threadId, format: format
        )
    }

    @concurrent static func render(
        snapshot: Snapshot, threadId: String, format: Format
    ) async throws -> TranscriptExport {
        try Task.checkCancellation()
        let messages = snapshot.records
            .sorted {
                $0.createdAt == $1.createdAt
                    ? $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
                    : $0.createdAt < $1.createdAt
            }
        let rows = try messages.map {
            try Task.checkCancellation()
            guard $0.threadId.utf8.elementsEqual(threadId.utf8),
                  let row = NativeDesktopFleetSource.message(from: $0) else { throw ExportError.incomplete }
            return row
        }
        return try render(conversation: snapshot.conversation, messages: rows, threadId: threadId, format: format)
    }

    private static func render(
        conversation: Conversation, messages: [Message], threadId: String, format: Format
    ) throws -> TranscriptExport {
        let name = label(conversation.name) ?? "Conversation"
        let messages = try messages.map {
            try Task.checkCancellation()
            return readableMessage($0)
        }
        let data: Data
        switch format {
        case .markdown:
            data = Data(markdown(name: name, botName: conversation.botName, messages: messages).utf8)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            data = try encoder.encode(Envelope(name: name, threadId: threadId, messages: messages))
        }
        let safeName = name
            .replacingOccurrences(of: #"[^A-Za-z0-9_ -]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let filename = String((safeName.isEmpty ? "conversation" : safeName).prefix(60))
        return TranscriptExport(data: data, filename: "\(filename).\(format.fileExtension)", contentType: format.contentType)
    }

    private static func readableMessage(_ message: Message) -> Message {
        // Construct a fresh value so media, internal request/grant IDs, and opaque details never ride along.
        var result = Message(id: message.id, role: message.role, kind: message.kind, at: message.at)
        if let sender = message.from, let name = label(sender.name) {
            result.from = Sender(
                botId: Redact.redactSecretsInText(sender.botId),
                name: name,
                color: Redact.redactSecretsInText(sender.color)
            )
        }
        result.automationSource = message.automationSource.map(Redact.redactSecretsInText)
        switch message.kind {
        case .text:
            result.text = (message.text ?? message.recording?.transcript).map(readableText)
        case .activity:
            if let tool = message.tool {
                result.tool = ToolActivity(
                    name: readableText(tool.name), ok: tool.ok,
                    spoken: tool.spoken.map(readableText), detail: tool.detail.map(readableText),
                    durationMs: tool.durationMs
                )
            }
        case .options:
            if let card = message.card {
                result.card = OptionCard(
                    title: readableText(card.title), subtitle: readableText(card.subtitle),
                    options: card.options.map(readableText), answered: card.answered.map(readableText),
                    dismissed: card.dismissed
                )
            }
        case .screen, .unknown:
            break
        }
        return result
    }

    private static func readableText(_ text: String) -> String {
        guard text.contains("<attached-") else { return Redact.redactSecretsInText(text) }
        let parts = ChatAttachments.split(text)
        let attachments = parts.images.map { _ in "[image attachment]" } + parts.files.map { _ in "[file attachment]" }
        guard !attachments.isEmpty else { return Redact.redactSecretsInText(text) }
        return ([Redact.redactSecretsInText(parts.display)] + attachments)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private static func label(_ value: String?) -> String? {
        guard let value else { return nil }
        let name = Redact.redactSecretsInText(value)
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private static func markdown(name: String, botName: String?, messages: [Message]) -> String {
        var lines = ["# \(markdownLabel(name))", ""]
        for message in messages {
            switch message.kind {
            case .text:
                if let text = message.text, !text.isEmpty {
                    let speaker: String
                    if message.automationSource == "delegation" {
                        speaker = "Delegated by @\(message.from?.name ?? "Peer Bot")"
                    } else {
                        switch message.role {
                        case .user: speaker = "User"
                        case .system: speaker = "Scheduled Run"
                        case .bot: speaker = message.from?.name ?? label(botName) ?? "Bot"
                        }
                    }
                    lines += ["**\(markdownLabel(speaker)):**", "", text, ""]
                }
            case .activity:
                if let name = label(message.tool?.name) { lines += ["> \(markdownLabel(name))", ""] }
            case .options:
                if let title = label(message.card?.title) {
                    let answer = label(message.card?.answered).map { " — answered: \(markdownLabel($0))" } ?? ""
                    lines += ["> \(markdownLabel(title))\(answer)", ""]
                }
            case .screen:
                lines += ["> [screen capture]", ""]
            case .unknown:
                break
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func markdownLabel(_ text: String) -> String {
        text.reduce(into: "") { result, character in
            if #"\`*_[]<>"#.contains(character) { result.append("\\") }
            result.append(character)
        }
    }
}
