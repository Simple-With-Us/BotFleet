import Foundation

/// The paired reader's chronological transcript, projected into an export with no live request or media data.
enum NativeConversationTranscriptExport {
    enum Format: String, Sendable {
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

    @concurrent static func render(
        snapshot: Snapshot, threadId: String, format: Format
    ) async throws -> TranscriptExport {
        try Task.checkCancellation()
        let name = label(snapshot.conversation.name) ?? "Conversation"
        let messages = snapshot.records
            .sorted {
                $0.createdAt == $1.createdAt
                    ? $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
                    : $0.createdAt < $1.createdAt
            }
            .compactMap(readableMessage)
        let data: Data
        switch format {
        case .markdown:
            data = Data(markdown(name: name, botName: snapshot.conversation.botName, messages: messages).utf8)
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

    private static func readableMessage(_ record: MessageRecord) -> Message? {
        guard let message = NativeDesktopFleetSource.message(from: record) else { return nil }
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
