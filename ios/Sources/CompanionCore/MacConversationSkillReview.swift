#if os(macOS)
import Foundation

/// A one-off review bound to the conversation and host visible when it opened.
public struct MacConversationSkillReview: Identifiable, Sendable {
    public enum Command: Equatable, Sendable {
        case review
        case hasArguments
    }

    public struct Prompt: Identifiable, Equatable, Sendable {
        public let id: Data
        public let text: String
    }

    public enum Source: Sendable {
        case local([Prompt])
        case paired([Prompt])
    }

    public enum PairedSuggestion: Equatable, Sendable {
        case draft(String)
        case insufficientContext
        case unavailable
    }

    public let id = UUID()
    public let target: MacComposerTarget
    public let source: Source
    public let activeLeafID: String?

    public init(target: MacComposerTarget, source: Source, activeLeafID: String? = nil) {
        self.target = target
        self.source = source
        self.activeLeafID = activeLeafID
    }

    public func isCurrent(target: MacComposerTarget?, presentedID: UUID?, activeLeafID: String? = nil) -> Bool {
        target == self.target && presentedID == id
            && activeLeafID.map { Data($0.utf8) } == self.activeLeafID.map { Data($0.utf8) }
    }

    /// The composer reserves the exact command word, never a similar prefix.
    public static func command(in text: String) -> Command? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard words.first?.lowercased() == "/refine" else { return nil }
        return words.count == 1 ? .review : .hasArguments
    }

    private static let maxPrompts = 3
    private static let maxPromptSourceBytes = 8_000
    private static let maxPromptPreviewBytes = 400
    private static let maxSuggestionBytes = 20_000
    private static let pairedWindowSize = 10

    public static func activeLeaf(for target: MacComposerTarget, in state: CompanionState) -> String? {
        guard target.address.host != .nativeThisMac, state.conversationBranchesSupported,
              case .bot(let id) = target.destination, let bot = state.bot(id),
              bot.id.utf8.elementsEqual(id.utf8), bot.threadId.utf8.elementsEqual(target.threadId.utf8)
        else { return nil }
        return bot.activeLeafId
    }

    /// Use the known active branch for harness bots. Native history and rooms
    /// have chronological transcripts. A missing harness leaf must not reveal siblings.
    public static func transcript(for target: MacComposerTarget, in state: CompanionState) -> [Message] {
        let all = state.transcript(forThread: target.threadId)
        guard target.address.host != .nativeThisMac, state.conversationBranchesSupported,
              case .bot = target.destination else { return all }
        guard let leaf = activeLeaf(for: target, in: state),
              all.contains(where: { $0.id.utf8.elementsEqual(leaf.utf8) }) else { return [] }
        let visible = state.visibleTranscript(forThread: target.threadId, activeLeafId: leaf)
        return Array(visible.dropLast(state.pendingQueued[target.threadId]?.count ?? 0))
    }

    private static func isSavedUserPrompt(_ row: Message) -> Bool {
        guard row.role == .user, row.kind == .text, row.tool == nil, row.command == nil,
              row.queued != true, row.queueId != row.id, row.recording == nil,
              row.automationSource == nil, row.comm == nil, let text = row.text,
              text.utf8.count <= maxPromptSourceBytes else { return false }
        return WebhookMessageView.parse(text) == nil && ImessageMessageView.parse(text) == nil
    }

    /// Preview only recent, saved user text. Drop rows with recognized secrets
    /// before clipping, so a partially shown credential cannot evade the check.
    public static func recentPrompts(in messages: [Message]) -> [Prompt] {
        var prompts: [Prompt] = []
        var seen = Set<Data>()
        for row in messages.suffix(32).reversed() {
            guard isSavedUserPrompt(row), let text = row.text,
                  text.utf8.elementsEqual(Redact.redactSecretsInText(text).utf8),
                  !text.localizedCaseInsensitiveContains("<file-comments")
            else { continue }
            let display = ChatAttachments.split(text).display
            let id = Data(row.id.utf8)
            guard !display.isEmpty, !display.localizedCaseInsensitiveContains("<attached-"),
                  command(in: display) == nil,
                  seen.insert(id).inserted
            else { continue }
            prompts.append(Prompt(id: id, text: preview(display)))
            if prompts.count == maxPrompts { break }
        }
        return Array(prompts.reversed())
    }

    static func isPairedPromptText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxPromptPreviewBytes && !text.utf8.contains(0)
            && text.utf8.elementsEqual(Redact.jsTrim(text).utf8)
            && text.utf8.elementsEqual(Redact.redactSecretsInText(text).utf8)
            && !text.hasPrefix("/") && !text.contains("<") && !text.contains(">")
    }

    static func isPairedID(_ value: String) -> Bool { (1...200).contains(value.utf16.count) }

    /// The server counts nonblank user and bot text before filtering selections.
    public static func pairedPrompts(in messages: [Message]) -> [Prompt] {
        let window = messages.reversed().lazy.filter {
            $0.kind == .text && $0.role != .system && $0.queued != true && $0.queueId != $0.id
                && $0.text.map { !Redact.jsTrim($0).isEmpty } == true
        }.prefix(pairedWindowSize)
        var prompts: [Prompt] = []
        var seen = Set<Data>()
        for row in window {
            guard isSavedUserPrompt(row), row.card == nil, let text = row.text, isPairedPromptText(text),
                  isPairedID(row.id), seen.insert(Data(row.id.utf8)).inserted else { continue }
            prompts.append(Prompt(id: Data(row.id.utf8), text: text))
            if prompts.count == maxPrompts { break }
        }
        return Array(prompts.reversed())
    }

    public func selectedPairedPrompts(_ ids: Set<Data>, in currentMessages: [Message]) -> [Prompt]? {
        guard case .paired(let shown) = source, (1...Self.maxPrompts).contains(ids.count) else { return nil }
        let selected = shown.filter { ids.contains($0.id) }
        let current = Self.pairedPrompts(in: currentMessages)
        guard selected.count == ids.count, selected.allSatisfy({ prompt in
            current.contains { $0.id == prompt.id && $0.text.utf8.elementsEqual(prompt.text.utf8) }
        }) else { return nil }
        return selected
    }

    /// The local path assembles examples for editing. It performs no inference.
    public static func localDraft(from prompts: [Prompt], selecting selected: Set<Data>) -> String? {
        let chosen = prompts.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return nil }
        let examples = chosen.map { "- \($0.text)" }.joined(separator: "\n")
        return """
            Skill Title

            When To Use

            Steps And Checks

            Selected Examples
            \(examples)
            """
    }

    public static func pairedSuggestion(in text: String) -> PairedSuggestion {
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "NO_REUSABLE_SKILL" {
            return .insufficientContext
        }
        guard let draft = sanitizedSuggestion(text) else { return .unavailable }
        return .draft(draft)
    }

    /// Plain text only. Mask recognized secrets in both returned and edited text.
    public static func sanitizedSuggestion(_ text: String) -> String? {
        guard text.utf8.count <= maxSuggestionBytes else { return nil }
        let ready = Redact.redactSecretsInText(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ready.isEmpty, ready.utf8.count <= maxSuggestionBytes else { return nil }
        return ready
    }

    private static func preview(_ text: String) -> String {
        guard text.utf8.count > maxPromptPreviewBytes else { return text }
        var result = ""
        var remaining = maxPromptPreviewBytes - "…".utf8.count
        for character in text {
            let piece = String(character)
            guard piece.utf8.count <= remaining else { break }
            result.append(character)
            remaining -= piece.utf8.count
        }
        return result + "…"
    }
}
#endif
