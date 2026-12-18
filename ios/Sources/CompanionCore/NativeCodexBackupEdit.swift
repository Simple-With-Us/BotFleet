import Foundation

/// A deliberate change to the plain model IDs in one local bot's profile.
/// Kept out of Codable and BotProfilePatch so a remote edit cannot opt in.
public struct NativeCodexBackupEdit: Sendable {
    public let selection: ModelSelection
    private let botID: String
    private let threadID: String
    private let previous: ModelSelection

    public static func canEdit(_ bot: Bot) -> Bool {
        let saved = bot.modelSelection
        let backups = saved.fallbacks ?? []
        guard !bot.id.isEmpty, !bot.id.utf8.contains(0), !bot.threadId.isEmpty, !bot.threadId.utf8.contains(0),
              bot.hidden != true, !bot.isOff, plain(saved), backups.count <= MacModelSettings.maximumFallbacks,
              backups.allSatisfy({ $0.fallbacks == nil && plain($0) }),
              Set([saved.model] + backups.map(\.model)).count == backups.count + 1 else { return false }
        let tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(bot.threadId.utf8) }
        return tasks.count <= 1 && tasks.first?.archivedAt == nil && tasks.first?.modelSelection == nil
    }

    public static func validationMessage(bot: Bot, primaryModel: String, models: [String]) -> String? {
        guard canEdit(bot) else { return "This saved setup can’t be edited on this Mac." }
        guard models.count <= MacModelSettings.maximumFallbacks else { return "Choose up to three backup models." }
        let primary = primaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard valid(primary) else { return "Enter a specific Codex model ID for the primary model." }
        for (index, model) in models.enumerated() {
            if model.isEmpty { return "Enter a model ID for backup \(index + 1) or remove it." }
            guard valid(model) else {
                return "Backup \(index + 1) needs a specific model ID of up to 256 letters, digits, dots, underscores or dashes.\u{00A0} Start with a letter or digit."
            }
        }
        if models.contains(primary) { return "Choose a backup different from the primary model." }
        if Set(models).count != models.count { return "Each backup needs a different model ID." }
        return nil
    }

    public init?(bot: Bot, primaryModel: String, models: [String]) {
        guard Self.validationMessage(bot: bot, primaryModel: primaryModel, models: models) == nil,
              var next = MacModelSettings.nativeSelection(primaryModel, from: bot.modelSelection) else { return nil }
        next.fallbacks = models.isEmpty ? nil : models.map { ModelSelection(instanceId: "codex", model: $0) }
        selection = next
        botID = bot.id
        threadID = bot.threadId
        previous = bot.modelSelection
    }

    func matches(_ profile: MacBotExecutionProfile) -> Bool {
        botID.utf8.elementsEqual(profile.id.utf8) && threadID.utf8.elementsEqual(profile.threadId.utf8)
            && profile.engineId == "codex" && profile.modelId?.utf8.elementsEqual(previous.model.utf8) == true
    }

    /// The typed decoder ignores newer options. Compare the original JSON as
    /// well so replacing the array can never discard one of those options.
    func matchesStored(_ bot: Bot, thread: String?, rawJSON: String) throws -> Bool {
        guard botID.utf8.elementsEqual(bot.id.utf8), threadID.utf8.elementsEqual(bot.threadId.utf8),
              thread?.utf8.elementsEqual(threadID.utf8) == true,
              Self.canEdit(bot), bot.modelSelection == previous,
              let root = try JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any],
              let original = root["modelSelection"] as? [String: Any] else { return false }
        let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous))
        return try JSONSerialization.data(withJSONObject: original, options: .sortedKeys)
            == JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
    }

    private static func plain(_ model: ModelSelection) -> Bool {
        model.instanceId == "codex" && model.latest == nil && model.effort == nil && model.contextCap == nil
            && model.maxOutputTokens == nil && valid(model.model)
    }

    private static func valid(_ model: String) -> Bool {
        guard model.utf8.count <= 256, let first = model.utf8.first, alphanumeric(first),
              model.utf8.allSatisfy({ alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else { return false }
        let lower = model.lowercased()
        return !["default", "auto", "latest"].contains(lower) && !lower.hasSuffix("-latest")
            && ModelLineage.detectAlias(from: model) == nil
    }

    private static func alphanumeric(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
    }
}
