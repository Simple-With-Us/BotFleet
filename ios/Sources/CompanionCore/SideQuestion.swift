#if os(macOS)
import Foundation

/// One line of a side conversation: the person's question or the bot's answer.
public struct SideTurn: Codable, Equatable, Sendable {
    /// Who said it. A side conversation holds the person and the bot, and nobody else.
    public enum Role: String, Codable, Equatable, Sendable {
        case user
        case bot
    }

    public let role: Role
    public let text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

/// The answer a side question comes back with, and the name it is filed under.
public struct SideQuestionAnswer: Codable, Equatable, Sendable {
    /// Names this side conversation in a follow-up and in a dismissal.
    public let sideId: String
    public let text: String

    public init(sideId: String, text: String) {
        self.sideId = sideId
        self.text = text
    }
}

/// The body a side question asks with.  The harness reads it strictly, so it
/// carries nothing else.
public struct SideQuestionRequest: Encodable, Equatable, Sendable {
    /// The bot whose conversation the question is asked beside.
    public let botId: String
    /// The conversation the question reads.
    public let threadId: String
    public let text: String
    /// The side conversation a follow-up belongs to. It is left out when the question starts one.
    public let sideId: String?

    public init(botId: String, threadId: String, text: String, sideId: String? = nil) {
        self.botId = botId
        self.threadId = threadId
        self.text = text
        self.sideId = sideId
    }

    private enum CodingKeys: String, CodingKey {
        case botId
        case threadId
        case text
        case sideId
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(botId, forKey: .botId)
        try container.encode(threadId, forKey: .threadId)
        try container.encode(text, forKey: .text)
        if let sideId { try container.encode(sideId, forKey: .sideId) }
    }
}

/// The body a dismissal carries: the side id travels in the path, the owner in the body.
public struct SideQuestionOwner: Encodable, Equatable, Sendable {
    public let botId: String
    public let threadId: String

    public init(botId: String, threadId: String) {
        self.botId = botId
        self.threadId = threadId
    }
}

/// The rules the harness keeps a side conversation by, mirrored here so the
/// window can hold the same line without asking.
public enum SideQuestion {
    /// The most a question may be.
    public static let maxCharacters = 4_000
    /// How many questions and answers one side conversation holds.
    public static let maxExchanges = 20

    /// What names a side conversation: letters, digits, a dash and an underscore.
    ///
    /// The harness's own pattern, letter for letter. Its word characters are ASCII ones, so a name written in another script is refused there and here.
    public static func isValidSideId(_ value: String) -> Bool {
        guard (1...100).contains(value.count) else { return false }
        return value.allSatisfy { sideIdCharacters.contains($0) }
    }

    private static let sideIdCharacters: Set<Character> = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
    )
}

/// The command a person types to ask beside a conversation instead of in it.
public enum SideQuestionCommand {
    /// The word itself, in any case.
    public static let word = "/btw"

    /// The question a `/btw ` line carries, or nil when the line is ordinary
    /// text.  The command word is matched in any case; the rest of the line is the question, trimmed.
    public static func question(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = word + " "
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        let question = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? nil : question
    }
}

/// Why a side question never left this Mac.
public enum SideQuestionError: Error, Equatable, Sendable, LocalizedError {
    /// A question with no words in it.
    case emptyQuestion

    public var errorDescription: String? {
        switch self {
        case .emptyQuestion:
            return "There is no question to ask."
        }
    }
}

extension CompanionClient {
    /// Asks a question beside a conversation.  The answer never reaches that
    /// conversation: the harness keeps the side conversation apart from it and answers on the bot's own engine.
    ///
    /// The route belongs to the computer, so it goes by the computer-only
    /// transport and the paired phone never builds it.
    public func askSideQuestion(
        botId: String,
        threadId: String,
        text: String,
        sideId: String? = nil
    ) async throws -> SideQuestionAnswer {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw SideQuestionError.emptyQuestion }
        let body = try JSONEncoder().encode(
            SideQuestionRequest(botId: botId, threadId: threadId, text: question, sideId: sideId)
        )
        // The harness gives an answer two minutes to come back, so the wait
        // here is longer than that: a slow answer is still an answer.
        let answer = try await computerRoute("POST", "/api/side-question", body: body, timeout: 130)
        do {
            return try JSONDecoder().decode(SideQuestionAnswer.self, from: answer)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// A one-shot review sends only prompts selected on the Mac. It cannot
    /// fall back to a side question, which would read additional context.
    public func reviewSelectedSkillPrompts(
        botId: String, threadId: String, prompts: [MacConversationSkillReview.Prompt]
    ) async throws -> String {
        struct Selection: Encodable {
            let id: String
            let text: String
        }
        struct Request: Encodable {
            let botId: String
            let threadId: String
            let text = "Review selected prompts"
            let skillReview: [Selection]
        }
        let selection = prompts.compactMap { prompt -> Selection? in
            guard let id = String(data: prompt.id, encoding: .utf8), MacConversationSkillReview.isPairedID(id),
                  MacConversationSkillReview.isPairedPromptText(prompt.text) else { return nil }
            return Selection(id: id, text: prompt.text)
        }
        guard MacConversationSkillReview.isPairedID(botId), MacConversationSkillReview.isPairedID(threadId),
              (1...3).contains(prompts.count), selection.count == prompts.count,
              Set(prompts.map(\.id)).count == prompts.count
        else { throw APIError.transport("The selected prompts cannot be reviewed.") }
        let body = try JSONEncoder().encode(Request(botId: botId, threadId: threadId, skillReview: selection))
        let answer = try await computerRoute("POST", "/api/side-question", body: body, timeout: 130)
        guard let result = try? JSONDecoder().decode([String: String].self, from: answer),
              result.count == 1, let text = result["text"] else {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
        return text
    }

    /// Ends a side conversation.  Its answers go with it, and the
    /// conversation it was asked beside is left as it was.
    public func dropSideQuestion(botId: String, threadId: String, sideId: String) async throws {
        let body = try JSONEncoder().encode(SideQuestionOwner(botId: botId, threadId: threadId))
        _ = try await computerRoute("DELETE", "/api/side-question/\(sideId)", body: body, timeout: 20)
    }
}
#endif
