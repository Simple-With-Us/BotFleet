#if os(macOS)
import Foundation

/// The numbers a resource trigger can watch.
///
/// The harness reads these six and refuses any other, so the list here is
/// the list the harness keeps.  The labels are the window's own words.
public enum MacResourceMetric {
    /// The harness's metrics, in the harness's order.
    public static let all = [
        "disk_free_gb", "disk_used_pct", "ram_used_pct",
        "swap_used_pct", "swap_used_gb", "load_1m",
    ]

    /// What each metric is called in the window.
    public static let labels: [String: String] = [
        "disk_free_gb": "Disk Free (GB)",
        "disk_used_pct": "Disk Used (%)",
        "ram_used_pct": "Memory Used (%)",
        "swap_used_pct": "Swap Used (%)",
        "swap_used_gb": "Swap Used (GB)",
        "load_1m": "Processor Load (1 min)",
    ]

    /// The name a metric is shown under.
    public static func label(_ metric: String) -> String { labels[metric] ?? metric }

    /// Whether the harness would accept this metric.
    public static func isKnown(_ metric: String) -> Bool { all.contains(metric) }
}

/// One sample of the computer's resources, as the harness recorded it.
///
/// The harness takes a sample every thirty seconds and keeps the last one
/// with the trigger, so the window can show what the trigger last saw.
public struct MacResourceSample: Codable, Equatable, Sendable {
    public var at: Double
    public var diskFreeGb: Double
    public var diskUsedPct: Double
    public var ramUsedPct: Double
    public var swapUsedPct: Double?
    public var swapUsedGb: Double?
    public var swapTotalGb: Double?
    public var load1m: Double

    public init(
        at: Double,
        diskFreeGb: Double,
        diskUsedPct: Double,
        ramUsedPct: Double,
        swapUsedPct: Double? = nil,
        swapUsedGb: Double? = nil,
        swapTotalGb: Double? = nil,
        load1m: Double
    ) {
        self.at = at
        self.diskFreeGb = diskFreeGb
        self.diskUsedPct = diskUsedPct
        self.ramUsedPct = ramUsedPct
        self.swapUsedPct = swapUsedPct
        self.swapUsedGb = swapUsedGb
        self.swapTotalGb = swapTotalGb
        self.load1m = load1m
    }
}

/// One resource trigger, as the harness keeps it.
///
/// A trigger watches one number on the computer and starts a bot's work when
/// that number crosses the line the person set.  The harness owns the
/// definitions and the running;  the window reads them, changes them, pauses
/// them and removes them.
public struct MacResourceTrigger: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var prompt: String
    public var botId: String
    /// Where the bot's work runs:  `bot` on the computer the window shows,
    /// `cloud` on the bot's cloud desktop.  The harness still accepts the
    /// older `maus` for the local destination.
    public var runOn: String
    public var enabled: Bool
    /// The number the trigger watches.
    public var metric: String
    /// Whether the line is a floor (`below`) or a ceiling (`above`).
    public var cmp: String
    public var threshold: Double
    /// How long the harness waits before it fires this trigger again.
    public var cooldownMinutes: Int
    /// How many breaching samples in a row the trigger needs before it
    /// fires.
    public var sustainSamples: Int
    /// When it last fired, in milliseconds since the epoch.
    public var lastFiredAt: Double?
    /// The last sample the harness took.
    public var lastSample: MacResourceSample?
    /// The value of the watched number in that sample.
    public var lastValue: Double?
    public var fireCount: Int
    public var createdAt: Double
    public var updatedAt: Double

    public init(
        id: String,
        name: String,
        prompt: String,
        botId: String,
        runOn: String,
        enabled: Bool,
        metric: String,
        cmp: String,
        threshold: Double,
        cooldownMinutes: Int,
        sustainSamples: Int = 1,
        lastFiredAt: Double? = nil,
        lastSample: MacResourceSample? = nil,
        lastValue: Double? = nil,
        fireCount: Int = 0,
        createdAt: Double = 0,
        updatedAt: Double = 0
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.enabled = enabled
        self.metric = metric
        self.cmp = cmp
        self.threshold = threshold
        self.cooldownMinutes = cooldownMinutes
        self.sustainSamples = sustainSamples
        self.lastFiredAt = lastFiredAt
        self.lastSample = lastSample
        self.lastValue = lastValue
        self.fireCount = fireCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, prompt, botId, runOn, enabled, metric, cmp, threshold
        case cooldownMinutes, sustainSamples, lastFiredAt, lastSample, lastValue
        case fireCount, createdAt, updatedAt
    }

    /// The harness's own reader, key for key.
    ///
    /// `sustainSamples` is the one field the harness fills in itself:  a
    /// trigger stored before the field existed reads as one, exactly as the
    /// harness's stored schema defaults it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        prompt = try container.decode(String.self, forKey: .prompt)
        botId = try container.decode(String.self, forKey: .botId)
        runOn = try container.decode(String.self, forKey: .runOn)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        metric = try container.decode(String.self, forKey: .metric)
        cmp = try container.decode(String.self, forKey: .cmp)
        threshold = try container.decode(Double.self, forKey: .threshold)
        cooldownMinutes = try container.decode(Int.self, forKey: .cooldownMinutes)
        sustainSamples = try container.decodeIfPresent(Int.self, forKey: .sustainSamples) ?? 1
        lastFiredAt = try container.decodeIfPresent(Double.self, forKey: .lastFiredAt)
        lastSample = try container.decodeIfPresent(MacResourceSample.self, forKey: .lastSample)
        lastValue = try container.decodeIfPresent(Double.self, forKey: .lastValue)
        fireCount = try container.decode(Int.self, forKey: .fireCount)
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
    }
}

/// The body a resource trigger is made or changed with.
///
/// Every field here is one the harness reads, and none is one it refuses:
///  the harness's schema names them `name`, `prompt`, `botId`, `runOn`,
/// `enabled`, `metric`, `cmp`, `threshold`, `cooldownMinutes` and
/// `sustainSamples`.
public struct MacResourceTriggerInput: Equatable, Sendable {
    public var name: String
    public var prompt: String
    public var botId: String
    public var runOn: String
    /// Left out when the editor does not change it, so the harness keeps
    /// what it had.
    public var enabled: Bool?
    public var metric: String
    public var cmp: String
    public var threshold: Double
    public var cooldownMinutes: Int
    /// Left out when the editor does not change it, so the harness applies
    /// its own default.
    public var sustainSamples: Int?

    public init(
        name: String,
        prompt: String,
        botId: String,
        runOn: String = "bot",
        enabled: Bool? = nil,
        metric: String,
        cmp: String,
        threshold: Double,
        cooldownMinutes: Int,
        sustainSamples: Int? = nil
    ) {
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.enabled = enabled
        self.metric = metric
        self.cmp = cmp
        self.threshold = threshold
        self.cooldownMinutes = cooldownMinutes
        self.sustainSamples = sustainSamples
    }

    /// The bytes the harness reads, key for key.
    ///
    /// A field the editor did not change is left out entirely, so the
    /// harness keeps the value it already had.
    public func body() -> [String: Any] {
        var body: [String: Any] = [
            "name": name,
            "prompt": prompt,
            "botId": botId,
            "runOn": runOn,
            "metric": metric,
            "cmp": cmp,
            "threshold": threshold,
            "cooldownMinutes": cooldownMinutes,
        ]
        if let enabled { body["enabled"] = enabled }
        if let sustainSamples { body["sustainSamples"] = sustainSamples }
        return body
    }
}

extension CompanionClient {
    /// Every resource trigger the host keeps.
    ///
    /// The route belongs to the computer, so it goes by the computer-only
    /// transport and the paired phone never builds it.
    public func resourceTriggers() async throws -> [MacResourceTrigger] {
        struct List: Decodable { let triggers: [MacResourceTrigger] }
        let answer = try await computerRoute("GET", "/api/resource-triggers")
        do {
            return try JSONDecoder().decode(List.self, from: answer).triggers
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Makes a resource trigger.
    public func createResourceTrigger(_ input: MacResourceTriggerInput) async throws -> MacResourceTrigger {
        struct Answer: Decodable { let trigger: MacResourceTrigger }
        let body = try JSONSerialization.data(withJSONObject: input.body())
        let answer = try await computerRoute("POST", "/api/resource-triggers", body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: answer).trigger
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Saves the changes to one resource trigger.
    public func updateResourceTrigger(
        id: String,
        input: MacResourceTriggerInput
    ) async throws -> MacResourceTrigger {
        struct Answer: Decodable { let trigger: MacResourceTrigger }
        let body = try JSONSerialization.data(withJSONObject: input.body())
        let answer = try await computerRoute("PATCH", "/api/resource-triggers/\(id)", body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: answer).trigger
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Pauses a resource trigger, or lets it fire again.
    public func setResourceTriggerEnabled(
        id: String,
        enabled: Bool
    ) async throws -> MacResourceTrigger {
        struct Answer: Decodable { let trigger: MacResourceTrigger }
        let body = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        let answer = try await computerRoute("PATCH", "/api/resource-triggers/\(id)", body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: answer).trigger
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Removes a resource trigger.  Its past run receipts stay in the
    /// harness.
    public func deleteResourceTrigger(id: String) async throws {
        _ = try await computerRoute("DELETE", "/api/resource-triggers/\(id)")
    }
}

extension MacResourceTrigger {
    /// A number as the window shows it:  no trailing zeros, so a threshold
    /// of 80 reads as 80 and not as 80.0.
    public static func numberText(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 1_000_000_000_000 {
            return String(Int(value))
        }
        return String(value)
    }

    /// Whether the line is a floor or a ceiling, in the window's words.
    public static func comparisonText(_ cmp: String) -> String {
        switch cmp {
        case "above": return "Rises To Or Above"
        case "below": return "Drops To Or Below"
        default: return "Crosses"
        }
    }

    /// The line the trigger fires on, in the window's words.
    public var conditionText: String {
        "\(MacResourceMetric.label(metric)) \(MacResourceTrigger.comparisonText(cmp)) \(MacResourceTrigger.numberText(threshold))"
    }

    /// When the trigger last fired, in the window's words.
    public func lastRunText(now: Date = Date()) -> String {
        guard let lastFiredAt else { return "Never" }
        let elapsed = max(0, now.timeIntervalSince1970 * 1_000 - lastFiredAt)
        if elapsed < 60_000 { return "Just Now" }
        if elapsed < 3_600_000 { return "\(Int(elapsed / 60_000))m Ago" }
        if elapsed < 86_400_000 { return "\(Int(elapsed / 3_600_000))h Ago" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter.string(from: Date(timeIntervalSince1970: lastFiredAt / 1_000))
    }
}
#endif
