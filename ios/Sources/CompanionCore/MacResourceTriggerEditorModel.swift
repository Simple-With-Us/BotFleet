#if os(macOS)
import Foundation

/// The Mac window's resource trigger editor.
///
/// The rules here are the harness's own:  `ResourceTriggerManager.create`
/// and `.update` in `server/resource-triggers.ts` trim and cut the name and
/// the prompt, ask for a bot, ask for the metric, the comparison and a
/// number to compare it with, and keep one cooldown between 5 minutes and a
/// day.  The editor applies the same rules before it sends anything, so a
/// form the harness would refuse is caught in the window, in the harness's
/// own words.
///
/// The rules live in the core rather than in a view, so `swift test` can
/// hold them to the harness's answers.
public struct MacResourceTriggerEditorModel {
    /// The name the harness shows in the trigger list.
    public var name: String
    /// What the bot should do when the trigger fires.
    public var prompt: String
    /// The bot whose work starts.
    public var botId: String
    /// Where that work runs:  `bot` on the computer the window shows,
    /// `cloud` on the bot's cloud desktop.
    public var runOn: String
    /// The number the trigger watches.
    public var metric: String
    /// Whether the line is a floor (`below`) or a ceiling (`above`).
    public var cmp: String
    /// The line itself, as the person typed it.
    public var thresholdText: String
    /// How long the harness waits before it fires the trigger again, as the
    /// person typed it.
    public var cooldownMinutesText: String
    /// The name this form filled in for itself.  While `name` still
    /// equals it the person has not typed over it, so a bot change may
    /// replace it;  a name that came from the harness or from the person
    /// leaves this empty and is never replaced.
    public var autoFilledName: String?

    public init(
        name: String = "",
        prompt: String = "",
        botId: String = "",
        runOn: String = MacResourceTriggerEditorModel.botRunOn,
        metric: String = MacResourceTriggerEditorModel.defaultMetric,
        cmp: String = MacResourceTriggerEditorModel.defaultCmp,
        thresholdText: String = MacResourceTriggerEditorModel.defaultThresholdText,
        cooldownMinutesText: String = MacResourceTriggerEditorModel.defaultCooldownMinutesText,
        autoFilledName: String? = nil
    ) {
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.metric = metric
        self.cmp = cmp
        self.thresholdText = thresholdText
        self.cooldownMinutesText = cooldownMinutesText
        self.autoFilledName = autoFilledName
    }

    // MARK: - The harness's limits

    /// The longest name the harness keeps.
    public static let maximumNameLength = 80
    /// The longest prompt the harness keeps.
    public static let maximumPromptLength = 20_000
    /// The prompt limit as a person reads it, grouped the way the rest of
    /// the window writes numbers.
    public static let maximumPromptLengthText: String = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: MacResourceTriggerEditorModel.maximumPromptLength))
            ?? "\(MacResourceTriggerEditorModel.maximumPromptLength)"
    }()
    /// The shortest wait the harness keeps.
    public static let minimumCooldownMinutes = 5
    /// The longest wait the harness keeps.
    public static let maximumCooldownMinutes = 24 * 60
    /// The longest wait as a person reads it.
    public static let maximumCooldownMinutesText: String = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: MacResourceTriggerEditorModel.maximumCooldownMinutes))
            ?? "\(MacResourceTriggerEditorModel.maximumCooldownMinutes)"
    }()
    /// Where a trigger may run.  The harness accepts these three and refuses
    /// anything else.  The window offers only the first two, but a
    /// trigger the harness already holds may carry the third, and editing
    /// it must not be refused.
    public static let allowedRunOnValues = ["bot", "cloud", "maus"]
    /// The local destination, in the harness's own word.
    public static let botRunOn = "bot"
    /// The cloud desktop destination, in the harness's own word.
    public static let cloudRunOn = "cloud"
    /// The comparisons the harness accepts.
    public static let allowedCmpValues = ["below", "above"]
    /// The metric a new trigger watches until the person chooses another.
    public static let defaultMetric = "disk_free_gb"
    /// The comparison a new trigger uses until the person chooses another.
    public static let defaultCmp = "below"
    /// The line as the form shows it.
    public static let defaultThresholdText = "80"
    /// The wait a new trigger keeps until the person writes another.
    public static let defaultCooldownMinutes = 45
    /// The wait as the form shows it.
    public static let defaultCooldownMinutesText = "45"

    // MARK: - The form

    /// A trigger that does not exist yet:  free disk under 80 gigabytes,
    /// waiting 45 minutes between runs, on the computer the window shows.
    public static func blank() -> MacResourceTriggerEditorModel {
        MacResourceTriggerEditorModel()
    }

    /// The form for a trigger that already exists.
    public static func editing(_ trigger: MacResourceTrigger) -> MacResourceTriggerEditorModel {
        MacResourceTriggerEditorModel(
            name: trigger.name,
            prompt: trigger.prompt,
            botId: trigger.botId,
            runOn: trigger.runOn,
            metric: trigger.metric,
            cmp: trigger.cmp,
            thresholdText: MacResourceTrigger.numberText(trigger.threshold),
            cooldownMinutesText: String(trigger.cooldownMinutes)
        )
    }

    /// The name the window offers when the person has not written one.
    public func suggestedName(botName: String) -> String {
        let trimmed = botName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Resource Watch" : "\(trimmed) Resource Watch"
    }

    /// The form with the suggested name filled in, unless the person has
    /// written one.
    ///
    /// The window names a new trigger after the bot it starts, the way the
    /// desktop does, and follows the bot when the person picks another one.  It
    /// never replaces a name the person typed:  a name of only spaces counts
    /// as not written yet, and a name the form filled in for itself counts
    /// as still the form's own.
    public func withSuggestedName(botName: String) -> MacResourceTriggerEditorModel {
        let blank = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard blank || name == autoFilledName else { return self }
        var filled = self
        filled.name = suggestedName(botName: botName)
        filled.autoFilledName = filled.name
        return filled
    }

    // MARK: - The rules

    /// The line the trigger fires on, as a number, or nil when the person
    /// has not written one the harness would accept.
    public var thresholdValue: Double? {
        let trimmed = thresholdText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// The wait between runs, as the number the person wrote, or nil when
    /// there is no number at all.
    public var cooldownNumber: Double? {
        let trimmed = cooldownMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// The wait between runs, as a whole number of minutes, or nil when
    /// the number is too large to be one.  The harness rounds it too.
    public var cooldownMinutesValue: Int? {
        guard let value = cooldownNumber,
              value >= Double(Int32.min), value <= Double(Int32.max) else { return nil }
        return Int(value.rounded())
    }

    /// What the form still needs, in the harness's own words.  `nil` means
    /// the harness will accept this form.
    public var problem: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Give the trigger a name" }
        if trimmedName.count > MacResourceTriggerEditorModel.maximumNameLength {
            return "Name must be \(MacResourceTriggerEditorModel.maximumNameLength) characters or fewer"
        }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty { return "Tell the bot what to do." }
        if trimmedPrompt.count > MacResourceTriggerEditorModel.maximumPromptLength {
            return "Prompt must be \(MacResourceTriggerEditorModel.maximumPromptLengthText) characters or fewer"
        }
        if botId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Choose a Bot" }
        if !MacResourceMetric.isKnown(metric) { return "Choose a metric" }
        if !MacResourceTriggerEditorModel.allowedCmpValues.contains(cmp) { return "Choose when the trigger fires" }
        if thresholdValue == nil { return "Threshold must be a number" }
        if cooldownNumber == nil { return "Cooldown must be a number of minutes" }
        guard let cooldown = cooldownMinutesValue,
              cooldown >= MacResourceTriggerEditorModel.minimumCooldownMinutes,
              cooldown <= MacResourceTriggerEditorModel.maximumCooldownMinutes else {
            return "Allow between \(MacResourceTriggerEditorModel.minimumCooldownMinutes) and \(MacResourceTriggerEditorModel.maximumCooldownMinutesText) minutes"
        }
        if !MacResourceTriggerEditorModel.allowedRunOnValues.contains(runOn) { return "Choose where this trigger runs" }
        return nil
    }

    /// The request the editor sends.  The name and the prompt are trimmed
    /// and cut to the harness's limits, and the wait is kept inside the
    /// range the harness keeps it in.
    public func input() -> MacResourceTriggerInput {
        MacResourceTriggerInput(
            name: String(
                name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacResourceTriggerEditorModel.maximumNameLength)
            ),
            prompt: String(
                prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacResourceTriggerEditorModel.maximumPromptLength)
            ),
            botId: botId.trimmingCharacters(in: .whitespacesAndNewlines),
            runOn: runOn,
            //  The editor does not change whether a trigger is live;  the
            //  list's own button does that, one field at a time.
            enabled: nil,
            metric: metric,
            cmp: cmp,
            threshold: thresholdValue ?? 0,
            cooldownMinutes: min(
                max(
                    cooldownMinutesValue ?? MacResourceTriggerEditorModel.defaultCooldownMinutes,
                    MacResourceTriggerEditorModel.minimumCooldownMinutes
                ),
                MacResourceTriggerEditorModel.maximumCooldownMinutes
            )
        )
    }
}
#endif
