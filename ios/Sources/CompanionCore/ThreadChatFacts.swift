import Foundation

/// What a native chat can honestly say about the conversation on screen.
///
/// The figures are the web chat's session and token chips (`src/lib/thread-stats.ts`).
/// A number the engine never reported is left out, never printed as zero.
public enum ThreadChatFacts {
    public struct Row: Equatable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public enum SendAvailability: String, Sendable {
        case available = "This Thread"
        case readOnly = "Read-Only"
        case unavailable = "Unavailable"
    }

    public static func matchesConversation(
        _ address: MacComposerDraftAddress?, threadID: String, botID: String?, roomID: String?
    ) -> Bool {
        guard let address, !threadID.isEmpty else { return false }
        let destination: MacComposerDestination
        switch (botID, roomID) {
        case (let id?, nil): destination = .bot(id)
        case (nil, let id?): destination = .room(id)
        default: return false
        }
        // The address compares opaque identifiers byte for byte.
        return address == MacComposerDraftAddress(host: address.host, destination: destination, threadId: threadID)
    }

    /// A known conversation can still lack a route while changing hosts.
    /// Room and bot tasks both carry their own archive state.
    public static func sendAvailability(
        task: BotTask?, showsComposer: Bool, hasRoute: Bool, connected: Bool, isOff: Bool
    ) -> SendAvailability {
        guard showsComposer, task?.archivedAt == nil else { return .readOnly }
        return hasRoute && connected && !isOff ? .available : .unavailable
    }

    public static func destinationDetails(
        hostName: String?,
        chatName: String?,
        threadID: String?,
        threadTitle: String?,
        bot: Bot?,
        room: Room? = nil,
        roomBots: [Bot] = [],
        driverKinds: [String: String],
        usesNativeMacEngine: Bool = false,
        sending: SendAvailability
    ) -> [Row] {
        // A retained task can inherit the saved bot default. Its active
        // selection describes a turn and may differ from that configuration.
        let selection = bot.flatMap { bot -> ModelSelection? in
            guard let threadID else { return nil }
            if let task = task(in: bot.tasks, threadId: threadID) {
                return task.modelSelection ?? bot.modelSelection
            }
            return threadID.utf8.elementsEqual(bot.threadId.utf8) ? bot.modelSelection : nil
        }
        let engine = selection.flatMap { selection -> String? in
            if usesNativeMacEngine {
                return MacBotProfileDerivation.matrixEngine(forInstanceId: selection.instanceId)
                    .map { EngineMatrixRegistry.descriptor(for: $0).displayName }
            }
            return cleaned(driverKinds[selection.instanceId]).map { ProviderMarkRouting.displayName(for: $0) }
        }
        let fields: [(String, String?)] = [
            ("Host", safeHostName(hostName)),
            ("Chat", chatName),
            ("Thread", threadTitle),
            ("Thread ID", threadID),
            ("Send To", sending.rawValue),
            ("Configured Model", selection?.model),
            ("Configured Engine", engine)
        ]
        var rows = fields.compactMap { label, value in
            cleaned(value).map { Row(label: label, value: $0) }
        }
        if let threadID {
            rows.append(contentsOf: roomDetails(room: room, bots: roomBots, threadID: threadID))
        }
        return rows
    }

    /// Describes configured Room membership and fallback reply policy. These
    /// are configuration facts; explicit mentions and @everyone can override
    /// the fallback when a message is sent.
    static func roomDetails(room: Room?, bots: [Bot], threadID: String) -> [Row] {
        guard let room, !threadID.isEmpty else { return [] }
        // The active task also appears in the server's task list. Only
        // repeated records in that list make its identity ambiguous.
        let matchingTasks = room.tasks?.filter { $0.threadId.utf8.elementsEqual(threadID.utf8) }.count ?? 0
        guard matchingTasks <= 1, matchingTasks == 1 || room.threadId.utf8.elementsEqual(threadID.utf8) else { return [] }

        let memberIDs = room.memberIds
        let uniqueMemberIDs = uniqueUTF8(memberIDs)
        guard uniqueMemberIDs.count == memberIDs.count else {
            return [
                Row(label: "Current Room Members", value: "Unavailable (duplicate membership)"),
                Row(label: "Current Default Reply Policy", value: "Unavailable (duplicate membership)")
            ]
        }

        let byID = Dictionary(grouping: bots, by: { Data($0.id.utf8) })
        let resolved = uniqueMemberIDs.map { id -> String? in
            guard !id.isEmpty, let matches = byID[Data(id.utf8)], matches.count == 1 else { return nil }
            return cleaned(matches[0].name)
        }
        let displayLimit = 6
        let foldedNames = resolved.compactMap { $0.map(normalizedMemberName) }
        let nameCounts = Dictionary(grouping: foldedNames, by: { $0 }).mapValues(\.count)
        var names = resolved.prefix(displayLimit).map { member in
            guard let name = member else { return "Unavailable member" }
            let key = normalizedMemberName(name)
            return nameCounts[key, default: 0] > 1 ? "Ambiguous member name" : name
        }
        if resolved.count > displayLimit { names.append("+\(resolved.count - displayLimit) more") }
        let membersValue = names.isEmpty ? "None configured" : names.joined(separator: ", ")

        let reply: String
        switch room.defaultResponder.kind {
        case "everyone":
            reply = "Everyone (available members)"
        case "member", "agent":
            guard let id = room.defaultResponder.botId,
                  let index = uniqueMemberIDs.firstIndex(where: { $0.utf8.elementsEqual(id.utf8) }) else {
                reply = "Unavailable configured member"
                break
            }
            if let name = resolved[index] {
                reply = nameCounts[normalizedMemberName(name), default: 0] == 1
                    ? "\(name) (when available)"
                    : "Ambiguous configured member"
            } else {
                reply = "Unavailable configured member"
            }
        case "mentions":
            reply = "Mentioned available members"
        default:
            reply = "Unrecognized reply configuration"
        }
        return [
            Row(label: "Current Room Members", value: membersValue),
            Row(label: "Current Default Reply Policy", value: reply)
        ]
    }

    private static func uniqueUTF8(_ values: [String]) -> [String] {
        var seen = Set<Data>()
        return values.filter { seen.insert(Data($0.utf8)).inserted }
    }

    private static func normalizedMemberName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func safeHostName(_ value: String?) -> String? {
        // An imported or user-entered name can accidentally contain an
        // endpoint, including embedded credentials.
        guard let name = cleaned(value), !name.contains("/"), !name.contains("?"),
              !name.contains(":"), !name.contains("@") else { return nil }
        return name
    }

    /// The session chip. Nil when the task has no timing at all.
    public struct SessionStats: Equatable, Sendable {
        public var turns: String
        public var steps: String?
        public var rate: String?
        public var rows: [Row]
        public var note: String?
    }

    /// The token chip. Nil until something was spent.
    public struct TokenUsage: Equatable, Sendable {
        public var total: String
        public var cacheHit: String?
        public var cost: String?
        public var headline: String
        public var rows: [Row]
    }

    /// Lines the thread strip shows. Empty fields are omitted on screen.
    public struct Strip: Equatable, Sendable {
        public var headline: String?
        public var summaryLine: String?
        /// The always-visible facts, in the decided order: total tokens,
        /// context fill, messages, turns, steps, rate, cost, cache hit.
        /// Each fact appears here or in `details`, never in both.
        public var factsLine: String?
        public var context: String?
        public var sessionLine: String?
        public var sessionAccessibility: String?
        public var timingNote: String?
        public var tokenLine: String?
        public var tokenAccessibility: String?
        public var details: [Row]
        /// The turn state alone ("Working", "Replying"), without the model:
        /// a surface that hosts the model somewhere else reads this instead
        /// of splitting `headline`. Nil when the state is Idle or absent.
        public var statusText: String?
        /// The model (or engine) the headline names, on its own.
        public var modelText: String?
        /// The started text on its own, for a surface that places the date
        /// beside the model rather than in the details.
        public var startedText: String?

        public var hasContent: Bool {
            headline != nil || summaryLine != nil || context != nil || sessionLine != nil || tokenLine != nil || timingNote != nil || !details.isEmpty
        }

        public var accessibilityLabel: String {
            let summary = [headline, summaryLine, sessionAccessibility, tokenAccessibility]
                .compactMap { $0 }
            let detailRows = details.map { "\($0.label): \($0.value)" }
            return (summary + detailRows).joined(separator: ", ")
        }
    }

    public static func turnLabel(streaming: Bool, busy: Bool) -> String {
        if streaming { return "Replying" }
        return busy ? "Working" : "Idle"
    }

    public static func task(in tasks: [BotTask]?, threadId: String) -> BotTask? {
        tasks?.first { $0.threadId.utf8.elementsEqual(threadId.utf8) }
    }

    /// `startedAt` when the payload has one, otherwise `createdAt`. Nil when
    /// neither is a real timestamp.
    public static func startedDate(of task: BotTask?) -> Date? {
        guard let task else { return nil }
        let ms: Double
        if let started = task.startedAt, started.isFinite, started > 0 {
            ms = started
        } else if task.createdAt.isFinite, task.createdAt > 0 {
            ms = task.createdAt
        } else {
            return nil
        }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Speaker, clock time, and the tool this message ran, when those exist.
    /// The tool's log stays out of this line.
    public static func messageCaption(
        role: Message.Role,
        speakerName: String?,
        time: String?,
        toolName: String?,
        toolDuration: String?
    ) -> String {
        let speaker: String
        switch role {
        case .user:
            speaker = "You"
        case .system:
            speaker = "System"
        case .bot:
            let trimmed = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            speaker = trimmed.isEmpty ? "Bot" : trimmed
        }
        var parts = [speaker]
        if let time = cleaned(time) { parts.append(time) }
        if let tool = cleaned(toolName) { parts.append(tool) }
        if let toolDuration = cleaned(toolDuration) { parts.append(toolDuration) }
        return parts.joined(separator: " · ")
    }

    public static func make(
        status: String?,
        model: String?,
        engine: String?,
        task: BotTask?,
        startedText: String?,
        startedFullText: String? = nil,
        contextText: String? = nil,
        destinationDetails: [Row] = []
    ) -> Strip {
        let session = deriveSessionStats(task?.stats, usage: task?.usage)
        let tokens = deriveTokenUsage(task?.usage)
        let statusText = cleaned(status).flatMap {
            $0.caseInsensitiveCompare("Idle") == .orderedSame ? nil : $0
        }
        let modelText = identity(model: model, engine: engine)
        var headlineParts: [String] = []
        if let statusText { headlineParts.append(statusText) }
        if let modelText { headlineParts.append(modelText) }
        var contextParts: [String] = []
        if let startedText = cleaned(startedText) { contextParts.append("Started: \(startedText)") }
        if let count = task?.messageCount, count >= 0 {
            contextParts.append(plural(count, "message"))
        }
        let sessionBits = [session?.turns, session?.steps, session?.rate].compactMap { $0 }
        let tokenPart = tokens.map(tokenLine)
        let summaryParts = [tokenPart, sessionBits.isEmpty ? nil : sessionBits.joined(separator: " · ")].compactMap { $0 }

        var detailRows = destinationDetails
        if destinationDetails.isEmpty, let cleanedModel = cleaned(model), let cleanedEngine = cleaned(engine),
           cleanedModel.caseInsensitiveCompare(cleanedEngine) != .orderedSame {
            detailRows.append(Row(label: "Engine", value: cleanedEngine))
        }
        if let started = cleaned(startedFullText) ?? cleaned(startedText) {
            detailRows.append(Row(label: "Started", value: started))
        }
        if let note = session?.note {
            let timingValue = note.hasPrefix("Timing covers ") ? String(note.dropFirst("Timing covers ".count)) : note
            detailRows.append(Row(label: "Timing Coverage", value: timingValue))
        }
        detailRows.append(contentsOf: session?.rows ?? [])
        detailRows.append(contentsOf: tokens?.rows ?? [])

        var factsParts: [String] = []
        if let tokens { factsParts.append(tokens.total) }
        if let contextText = cleaned(contextText) { factsParts.append(contextText) }
        if let count = task?.messageCount, count >= 0 {
            factsParts.append(plural(count, "message"))
        }
        if let session {
            factsParts.append(session.turns)
            if let steps = session.steps { factsParts.append(steps) }
            if let rate = session.rate { factsParts.append(rate) }
        }
        if let cost = tokens?.cost { factsParts.append(cost) }
        if let cacheHit = tokens?.cacheHit { factsParts.append("\(cacheHit) cache hit") }

        return Strip(
            headline: headlineParts.isEmpty ? nil : headlineParts.joined(separator: " · "),
            summaryLine: summaryParts.isEmpty ? nil : summaryParts.joined(separator: " · "),
            factsLine: factsParts.isEmpty ? nil : factsParts.joined(separator: " · "),
            context: contextParts.isEmpty ? nil : contextParts.joined(separator: " · "),
            sessionLine: sessionBits.isEmpty ? nil : sessionBits.joined(separator: " · "),
            sessionAccessibility: sessionBits.isEmpty ? nil : "Session Statistics: \(sessionBits.joined(separator: ", "))",
            timingNote: session?.note,
            tokenLine: tokenPart,
            tokenAccessibility: tokens.map(tokenAccessibility),
            details: detailRows,
            statusText: statusText,
            modelText: modelText,
            startedText: cleaned(startedText)
        )
    }

    /// "850ms", "7.3s", "42s", "4m40s", "22m16s", "1h05m". Nil for a value that is not a duration.
    public static func formatDuration(_ ms: Double?) -> String? {
        guard let ms, ms.isFinite, ms >= 0, ms.rounded() < Double(Int.max) else { return nil }
        let whole = Int(ms.rounded())
        if whole < 1000 { return "\(whole)ms" }
        if ms < 10_000 {
            let seconds = (ms / 100).rounded() / 10
            if seconds < 10 { return "\(trimTenths(seconds))s" }
        }
        let total = Int((ms / 1000).rounded())
        if total < 60 { return "\(total)s" }
        let seconds = total % 60
        let minutes = (total / 60) % 60
        let hours = total / 3600
        if hours > 0 { return String(format: "%dh%02dm", hours, minutes) }
        return String(format: "%dm%02ds", minutes, seconds)
    }

    /// "92 tok/s". One decimal below 10. A rate that would print as 0 is left out.
    public static func formatRate(_ tokPerSec: Double?) -> String? {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec >= 0.1, tokPerSec.rounded() < Double(Int.max) else { return nil }
        if tokPerSec < 10 { return "\(trimTenths(tokPerSec)) tok/s" }
        return "\(Int(tokPerSec.rounded())) tok/s"
    }

    public static func deriveSessionStats(_ stats: TaskStats?, usage: TaskUsage?) -> SessionStats? {
        guard let stats, stats.turns > 0 else { return nil }
        let banked = usage?.turns ?? 0
        let covers = stats.turns >= banked
        let turns = max(stats.turns, banked)
        let rate = stats.tpsTokens.flatMap { tokens in
            stats.tpsMs.flatMap { ms -> Double? in
                guard tokens > 0, ms > 0 else { return nil }
                return tokens / (ms / 1000)
            }
        }
        var rows: [Row] = []
        func add(_ label: String, _ value: String?) {
            if let value { rows.append(Row(label: label, value: value)) }
        }
        if stats.modelMs > 0 { add("Model Time", formatDuration(stats.modelMs)) }
        if stats.steps > 0 || stats.toolMs > 0 { add("Tool Time", formatDuration(stats.toolMs)) }
        if let samples = stats.ttftSamples, samples > 0, let sum = stats.ttftMsSum,
           let duration = formatDuration(sum / Double(samples)) {
            add("First Output", "\(duration) avg · \(plural(samples, "sample"))")
        }
        let rateText = formatRate(rate)
        return SessionStats(
            turns: plural(turns, "turn"),
            steps: covers && stats.steps > 0 ? plural(stats.steps, "step") : nil,
            rate: rateText,
            rows: rows,
            note: covers ? nil : "Timing covers \(stats.turns) of \(turns) turns"
        )
    }

    /// Cached share of input, as a whole percent. A partial hit never rounds up to 100.
    public static func cacheHitPercent(_ usage: TaskUsage) -> Int? {
        guard let cached = usage.cachedInput, UsageMath.hasFiniteCost(Double(cached)), usage.input > 0 else {
            return nil
        }
        let clamped = UsageMath.cachedInput(UsageTotals(usage))
        let pct = Int((clamped / Double(usage.input) * 100).rounded())
        return clamped < Double(usage.input) ? min(pct, 99) : pct
    }

    public static func deriveTokenUsage(_ usage: TaskUsage?) -> TokenUsage? {
        guard let usage else { return nil }
        let input = usage.input > 0 ? usage.input : 0
        let output = usage.output > 0 ? usage.output : 0
        let total = input + output
        guard total > 0 else { return nil }
        let totalText = UsageMath.formatTokens(Double(total))
        let pct = cacheHitPercent(usage)
        var rows: [Row] = []
        if let pct {
            let cached = UsageMath.cachedInput(UsageTotals(usage))
            rows.append(Row(label: "Uncached Input", value: "\(UsageMath.formatTokens(Double(usage.input) - cached)) tokens"))
            rows.append(Row(label: "Cached Input", value: "\(UsageMath.formatTokens(cached)) tokens"))
        } else if usage.input > 0 {
            rows.append(Row(label: "Input", value: "\(UsageMath.formatTokens(Double(usage.input))) tokens"))
        }
        if usage.output > 0 {
            rows.append(Row(label: "Output", value: "\(UsageMath.formatTokens(Double(usage.output))) tokens"))
        }
        return TokenUsage(
            total: "\(totalText) tokens used",
            cacheHit: pct.map { "\($0)%" },
            cost: UsageMath.hasFiniteCost(usage.costUsd) ? UsageMath.formatUsd(usage.costUsd ?? 0) : nil,
            headline: "\(totalText) tokens",
            rows: rows
        )
    }

    private static func tokenLine(_ usage: TokenUsage) -> String {
        var parts = [usage.total]
        if let cacheHit = usage.cacheHit { parts.append("\(cacheHit) cache hit") }
        if let cost = usage.cost { parts.append(cost) }
        return parts.joined(separator: " · ")
    }

    private static func tokenAccessibility(_ usage: TokenUsage) -> String {
        var parts = [usage.total]
        if let cacheHit = usage.cacheHit { parts.append("cache hit \(cacheHit)") }
        if let cost = usage.cost { parts.append("cost \(cost)") }
        return "Token Usage: \(parts.joined(separator: ", "))"
    }

    private static func identity(model: String?, engine: String?) -> String? {
        if let model = cleaned(model) {
            return model
        }
        return cleaned(engine)
    }

    private static func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func plural(_ count: Int, _ word: String) -> String {
        "\(count) \(word)\(count == 1 ? "" : "s")"
    }

    /// One decimal, half away from zero. `String(format:)` rounds 4.25 to 4.2.
    private static func trimTenths(_ value: Double) -> String {
        let tenths = Int((value * 10).rounded())
        if tenths >= 100 || tenths % 10 == 0 { return String(tenths / 10) }
        return "\(tenths / 10).\(abs(tenths % 10))"
    }
}
