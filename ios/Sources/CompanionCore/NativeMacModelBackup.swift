import Foundation

/// A saved alternative offered for one foreground send from a bot's main thread.
public struct NativeMacModelBackup: Hashable, Sendable {
    public let primaryModel: String
    public let model: String
    public var botID: String { String(decoding: botIDBytes, as: UTF8.self) }
    public var threadID: String { String(decoding: threadIDBytes, as: UTF8.self) }

    private let botIDBytes: [UInt8]
    private let threadIDBytes: [UInt8]
    // Include every slot in order so any edit to the saved chain invalidates the choice.
    private let savedSelection: Data

    public static func choices(for bot: Bot, threadID: String) -> [NativeMacModelBackup] {
        let primary = bot.modelSelection
        guard bot.hidden != true, !bot.isOff,
              !bot.id.isEmpty, !bot.id.utf8.contains(0),
              !threadID.isEmpty, !threadID.utf8.contains(0),
              bot.threadId.utf8.elementsEqual(threadID.utf8),
              isPlainCodexSelection(primary),
              let slots = primary.fallbacks, !slots.isEmpty else { return [] }

        let mainTasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }
        guard mainTasks.count <= 1, mainTasks.first?.archivedAt == nil,
              mainTasks.first?.modelSelection == nil else { return [] }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let snapshot = try? encoder.encode(primary) else { return [] }

        let codexSlots = slots.filter { $0.instanceId.utf8.elementsEqual("codex".utf8) }
        let slotsByModel = Dictionary(grouping: codexSlots) { Array($0.model.utf8) }
        let choices = codexSlots.compactMap { slot -> NativeMacModelBackup? in
            guard slot.fallbacks == nil, isPlainCodexSelection(slot),
                  !slot.model.utf8.elementsEqual(primary.model.utf8),
                  slotsByModel[Array(slot.model.utf8)]?.count == 1 else { return nil }
            return NativeMacModelBackup(
                primaryModel: primary.model,
                model: slot.model,
                botIDBytes: Array(bot.id.utf8),
                threadIDBytes: Array(threadID.utf8),
                savedSelection: snapshot
            )
        }
        return Array(choices.prefix(MacModelSettings.maximumFallbacks))
    }

    private static func isPlainCodexSelection(_ selection: ModelSelection) -> Bool {
        guard selection.instanceId.utf8.elementsEqual("codex".utf8),
              selection.latest == nil, selection.effort == nil,
              selection.contextCap == nil, selection.maxOutputTokens == nil else { return false }

        let model = selection.model
        guard model.utf8.count <= 256, let first = model.utf8.first, isASCIIAlphanumeric(first),
              model.utf8.allSatisfy({ isASCIIAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 })
        else { return false }
        let lower = model.lowercased()
        return lower != "default" && lower != "auto" && lower != "latest"
            && !lower.hasSuffix("-latest") && ModelLineage.detectAlias(from: model) == nil
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
