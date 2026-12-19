import Foundation

/// A standalone Mac has no server command parser to handle a typed /new.
public enum MacNewConversationCommand: Equatable, Sendable {
    case checking, ready, importing, attachments, unavailable, readFailed, busy, empty

    /// A delayed read must still describe the same visit and exact draft.
    public struct Check: Equatable, Sendable {
        public let submission: MacComposerSubmission
        let navigation: UUID

        public init?(submission: MacComposerSubmission, navigation: UUID) {
            guard submission.matchesDraft(of: submission), !submission.hasPendingAttachmentImport,
                  submission.attachments.isEmpty,
                  MacNewConversationCommand.matches(submission.text, for: submission.target) else { return nil }
            self.submission = submission
            self.navigation = navigation
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.navigation == rhs.navigation
                && lhs.submission.target == rhs.submission.target
                && lhs.submission.matchesDraft(of: rhs.submission)
        }
    }

    /// Return can reserve an in-progress check, but only a ready result permits insertion.
    public var canSubmit: Bool { self == .checking || self == .ready }

    public static func historyFailure(_ error: any Error) -> Self {
        switch error {
        case NativeDesktopChatError.threadNotOwned, NativeDesktopChatError.threadArchived:
            return .unavailable
        default:
            return .readFailed
        }
    }

    public static func matches(_ text: String, for target: MacComposerTarget) -> Bool {
        guard target.address.host == .nativeThisMac, case .bot = target.destination else { return false }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.utf8.count == 4 && token.lowercased() == MacComposerCommand.newConversation.alias
    }

    public static func evaluate(
        _ submission: MacComposerSubmission, isAvailable: Bool, isBusy: Bool, hasMessages: Bool?
    ) -> Self? {
        guard matches(submission.text, for: submission.target) else { return nil }
        guard !submission.hasPendingAttachmentImport else { return .importing }
        guard submission.attachments.isEmpty else { return .attachments }
        guard isAvailable else { return .unavailable }
        guard !isBusy else { return .busy }
        guard let hasMessages else { return .checking }
        return hasMessages ? .ready : .empty
    }

    public var hint: String {
        switch self {
        case .checking: return "Checking this conversation…"
        case .ready: return "Start a new conversation with this bot and keep the current one in history."
        case .importing: return "Wait for the files to finish loading before starting a new conversation."
        case .attachments: return "Remove attachments before starting a new conversation."
        case .unavailable: return "Choose a connected, writable bot conversation on This Mac."
        case .readFailed: return "Couldn’t read this conversation.\u{00A0} Try checking again."
        case .busy: return "Wait for this bot and its queued messages to finish first."
        case .empty: return "This conversation is already empty."
        }
    }
}

public enum MacComposerCommand: String, Identifiable, Sendable {
    case newConversation = "new"
    case find
    case sideQuestion = "btw"
    case reviewSkills = "refine"

    public var id: String { rawValue }
    public var alias: String { "/\(rawValue)" }

    public var title: String {
        switch self {
        case .newConversation: return "New Conversation"
        case .find: return "Find in Conversation"
        case .sideQuestion: return "Ask Side Question"
        case .reviewSkills: return "Review Conversation for Skills"
        }
    }

    public func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.hasPrefix("/") { return alias.hasPrefix(query) }
        return query.isEmpty || rawValue.hasPrefix(query) || title.lowercased().contains(query)
    }

    public static func available(canCreate: Bool, canFind: Bool, canAsk: Bool, canReview: Bool = false) -> [Self] {
        var commands: [Self] = []
        if canCreate { commands.append(.newConversation) }
        if canFind { commands.append(.find) }
        if canAsk { commands.append(.sideQuestion) }
        if canReview { commands.append(.reviewSkills) }
        return commands
    }

    /// Only a whole, bare slash token seeds the separate command search.
    public static func searchSeed(from draft: String) -> String {
        guard draft.hasPrefix("/"), draft.utf8.dropFirst().allSatisfy({
            (65...90).contains($0) || (97...122).contains($0)
        }) else { return "" }
        return draft
    }

    /// Imported skills in the host's available prompt index are references.
    public static func indexedSkills(_ response: SkillsResponse) -> [SkillListing] {
        var seen = Set<String>()
        let omitted = Set(response.notIndexed)
        return response.skills.filter {
            $0.enabled && isSkillName($0.name) && !omitted.contains($0.name) && seen.insert($0.name).inserted
        }.sorted { $0.name < $1.name }
    }

    private static func isSkillName(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        }
    }
}

/// One window connection and its exact conversation, including owner kind.
public struct MacComposerCommandScope: Equatable, Sendable {
    public enum Destination: Equatable, Sendable { case bot, room }

    private let generation: UUID
    private let destination: Destination
    private let owner: Data
    private let thread: Data

    public init(generation: UUID, destination: Destination, ownerID: String, threadID: String) {
        self.generation = generation
        self.destination = destination
        owner = Data(ownerID.utf8)
        thread = Data(threadID.utf8)
    }
}
