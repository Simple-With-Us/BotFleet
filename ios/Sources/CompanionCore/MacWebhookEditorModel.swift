#if os(macOS)
import Foundation

/// The Mac window's webhook editor.
///
/// The rules here are the harness's own:  `WebhookManager.update` in
/// `server/webhooks.ts` trims and cuts the name and the handling rule,
/// asks for a bot, asks where the work runs, keeps at most twenty event
/// types, and keeps the quiet period between zero and a day.  The editor
/// applies the same rules before it sends anything, so a form the harness
/// would refuse is caught in the window, in the harness's own words.
///
/// The rules live in the core rather than in a view, so `swift test` can
/// hold them to the harness's answers.
public struct MacWebhookEditorModel {
    /// The name the harness shows in the webhook list.
    public var name: String
    /// What the bot should do with each delivery.  A request may carry its
    /// own task instead, so the harness does not insist on this one.
    public var prompt: String
    /// The bot whose work starts.
    public var botId: String
    /// Where that work runs:  `bot` on the computer the window shows,
    /// `cloud` on the bot's cloud desktop.
    public var runOn: String
    /// The event names this webhook accepts, separated by commas, as the
    /// person typed them.
    public var eventTypesText: String
    /// The quiet period after a run, in minutes, as the person typed it.
    public var minGapMinutesText: String

    public init(
        name: String = "",
        prompt: String = "",
        botId: String = "",
        runOn: String = MacWebhookEditorModel.botRunOn,
        eventTypesText: String = "",
        minGapMinutesText: String = MacWebhookEditorModel.defaultMinGapMinutesText
    ) {
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.eventTypesText = eventTypesText
        self.minGapMinutesText = minGapMinutesText
    }

    // MARK: - The harness's limits

    /// The longest name the harness keeps.
    public static let maximumNameLength = 80
    /// The longest handling rule the harness keeps.
    public static let maximumPromptLength = 20_000
    /// The most event types the harness accepts.  Its own schema refuses a
    /// twenty-first one.
    public static let maximumEventTypes = 20
    /// The longest event type the harness keeps.
    public static let maximumEventTypeLength = 200
    /// The shortest quiet period the harness keeps.
    public static let minimumMinGapMinutes = 0
    /// The longest quiet period the harness keeps:  a day.
    public static let maximumMinGapMinutes = 24 * 60
    /// The longest quiet period as a person reads it.
    public static let maximumMinGapMinutesText: String = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: MacWebhookEditorModel.maximumMinGapMinutes))
            ?? "\(MacWebhookEditorModel.maximumMinGapMinutes)"
    }()
    /// Where a webhook may run.  The harness accepts these three and
    /// refuses anything else.  The window offers only the first two, but a
    /// webhook the harness already holds may carry the third, and editing
    /// it must not be refused.
    public static let allowedRunOnValues = ["bot", "cloud", "maus"]
    /// The local destination, in the harness's own word.
    public static let botRunOn = "bot"
    /// The cloud desktop destination, in the harness's own word.
    public static let cloudRunOn = "cloud"
    /// The quiet period a webhook keeps until the person writes another.
    public static let defaultMinGapMinutes = 0
    /// The quiet period as the form shows it.
    public static let defaultMinGapMinutesText = "0"

    // MARK: - The form

    /// The form for a webhook that already exists.
    public static func editing(_ webhook: MacWebhook) -> MacWebhookEditorModel {
        MacWebhookEditorModel(
            name: webhook.name,
            prompt: webhook.prompt,
            botId: webhook.botId,
            runOn: webhook.runOn,
            eventTypesText: (webhook.eventTypes ?? []).joined(separator: ", "),
            minGapMinutesText: String(
                webhook.minGapMinutes ?? MacWebhookEditorModel.defaultMinGapMinutes
            )
        )
    }

    /// The name the window offers when the person has not written one.
    ///
    /// The desktop app names a webhook after the first sentence of its
    /// handling rule, and after the bot when there is none.
    public func suggestedName(botName: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let sentence = firstLine
            .split(whereSeparator: { $0 == "." || $0 == "!" || $0 == "?" })
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        if !sentence.isEmpty { return String(sentence.prefix(60)) }
        let bot = botName.trimmingCharacters(in: .whitespacesAndNewlines)
        return bot.isEmpty ? "Webhook" : "\(bot) Webhook"
    }

    // MARK: - The rules

    /// The event names the form keeps, as the harness reads them:  trimmed,
    /// cut to its length, and each one kept once.  This is the harness's own
    /// list before its cap, so a form with too many names can be refused.
    public var distinctEventTypes: [String] {
        var kept: [String] = []
        for piece in eventTypesText.split(separator: ",") {
            let value = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let cut = String(value.prefix(MacWebhookEditorModel.maximumEventTypeLength))
            if !kept.contains(cut) { kept.append(cut) }
        }
        return kept
    }

    /// The event names this webhook accepts, as the harness reads them:  the
    /// distinct names, kept to the most the harness takes.
    public var eventTypes: [String] {
        Array(distinctEventTypes.prefix(MacWebhookEditorModel.maximumEventTypes))
    }

    /// The quiet period, as a number, or nil when the person has not
    /// written one the harness would accept.
    public var minGapNumber: Double? {
        let trimmed = minGapMinutesText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// The quiet period, as a whole number of minutes, or nil when the
    /// number is too large to be one.  The harness rounds it too.
    public var minGapMinutesValue: Int? {
        guard let value = minGapNumber,
              value >= Double(Int32.min), value <= Double(Int32.max) else { return nil }
        return Int(value.rounded())
    }

    /// What the form still needs, in the harness's own words.  `nil` means
    /// the harness will accept this form.
    public var problem: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Give the webhook a name" }
        if trimmedName.count > MacWebhookEditorModel.maximumNameLength {
            return "Name must be \(MacWebhookEditorModel.maximumNameLength) characters or fewer"
        }
        if botId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Choose a Bot" }
        if !MacWebhookEditorModel.allowedRunOnValues.contains(runOn) {
            return "Choose where this webhook runs"
        }
        if distinctEventTypes.count > MacWebhookEditorModel.maximumEventTypes {
            return "Use up to \(MacWebhookEditorModel.maximumEventTypes) event types"
        }
        if minGapNumber == nil || minGapMinutesValue == nil {
            return "Wait between activations must be a number of minutes"
        }
        return nil
    }

    /// The request the editor sends.  The name and the handling rule are
    /// trimmed and cut to the harness's limits, the event types are the
    /// harness's own list, and the quiet period is kept inside the range
    /// the harness keeps it in.
    public func input() -> MacWebhookInput {
        MacWebhookInput(
            name: String(
                name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacWebhookEditorModel.maximumNameLength)
            ),
            prompt: String(
                prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacWebhookEditorModel.maximumPromptLength)
            ),
            botId: botId.trimmingCharacters(in: .whitespacesAndNewlines),
            runOn: runOn,
            eventTypes: eventTypes,
            minGapMinutes: min(
                max(
                    minGapMinutesValue ?? MacWebhookEditorModel.defaultMinGapMinutes,
                    MacWebhookEditorModel.minimumMinGapMinutes
                ),
                MacWebhookEditorModel.maximumMinGapMinutes
            )
        )
    }
}
#endif
