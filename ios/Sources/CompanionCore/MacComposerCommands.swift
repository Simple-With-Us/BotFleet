import Foundation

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
