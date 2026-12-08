// The rules the native Mac app's model settings follow: how many fallbacks a
// bot may be given, how many tokens a ceiling may name, and why a choice
// cannot be saved.
//
// The rules live here, beside the phone's own model rules,  so they can be
// unit-tested without an app or a harness.

import Foundation

/// The rules for one bot's model settings.
public enum MacModelSettings {
    /// The most fallback models a bot may be given,  the same number the
    /// harness allows (`shared/model-limits.ts`).
    public static let maximumFallbacks = 3

    /// The most tokens a ceiling may name,  the same bound the harness
    /// allows (`server/index.ts`).
    public static let maximumTokens = 10_000_000

    /// The effort levels the harness recognizes (`server/contracts.ts`).
    public static let effortLevels = ["none", "low", "medium", "high", "xhigh", "max"]

    /// Why a model choice cannot be saved,  or nil when it can.
    ///
    /// The rules are the harness's own,  so a choice the Mac accepts is a
    /// choice the harness accepts too.
    ///
    /// `storedFallbacks` is how many fallbacks the bot already has:  a chain
    /// that predates the cap keeps working,  so it is judged against what it
    /// has rather than against the cap alone.
    public static func problem(
        selection: ModelSelection,
        roster: [Instance],
        storedFallbacks: Int = 0
    ) -> String? {
        let instanceId = selection.instanceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instanceId.isEmpty else { return "Choose an engine for this bot." }
        let model = selection.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return "Choose a model for this bot." }
        if let instance = roster.first(where: { $0.instanceId == instanceId }),
           !instance.models.options.contains(where: { $0.id == model }) {
            return "\(instance.settingsDisplayName) does not offer \(model)."
        }
        if let effort = selection.effort, !effortLevels.contains(effort) {
            return "\(effort) is not an effort level this fleet knows."
        }
        if let cap = selection.contextCap, !(1...maximumTokens).contains(cap) {
            return "The input ceiling must be between 1 and \(maximumTokens) tokens."
        }
        if let out = selection.maxOutputTokens, !(1...maximumTokens).contains(out) {
            return "The output ceiling must be between 1 and \(maximumTokens) tokens."
        }
        let fallbacks = selection.fallbacks ?? []
        if fallbacks.count > max(maximumFallbacks, storedFallbacks) {
            return "A bot may have at most \(maximumFallbacks) fallback models."
        }
        if fallbacks.contains(where: { !($0.fallbacks ?? []).isEmpty }) {
            return "A fallback model cannot have fallbacks of its own."
        }
        return nil
    }
}
