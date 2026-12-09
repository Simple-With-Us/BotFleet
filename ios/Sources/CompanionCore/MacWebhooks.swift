#if os(macOS)
import Foundation

/// One webhook, as the harness keeps it.
///
/// A webhook receives another tool's events and starts a bot's work for
/// each one.  The harness owns the record, the deliveries and the running;
/// the window reads them, changes them, pauses them, removes them and sends
/// a test request.
///
/// The record is wider than the window's form.  The harness also keeps the
/// endpoint id, the delivery counters, the last run, the verification
/// sample and the filters a GitHub, Sentry or PagerDuty delivery is read
/// through.  They are decoded here, so a webhook reads whole, and the form
/// only ever sends the fields it edits.
public struct MacWebhook: Decodable, Identifiable, Equatable, Sendable {
    public var id: String
    /// The public half of the webhook's own address.  The secret half is
    /// handed out once, when the webhook is created or replaced, and the
    /// harness never reads it back out of its own record.
    public var endpointId: String
    public var name: String
    /// What the bot should do with each delivery.
    public var prompt: String
    public var botId: String
    /// Where the bot's work runs:  `bot` on the computer the window shows,
    /// `cloud` on the bot's cloud desktop.
    public var runOn: String
    public var enabled: Bool
    public var createdAt: Double
    public var updatedAt: Double
    /// When a delivery last arrived, in milliseconds since the epoch.
    public var lastReceivedAt: Double?
    /// The run the last delivery started.
    public var lastRunId: String?
    /// How many deliveries the harness has accepted for this webhook.
    public var deliveryCount: Int
    /// True while the harness waits for this webhook's first request.  A
    /// webhook in this state waits for a request to arrive before it runs.
    public var verificationPending: Bool?
    /// When the harness saw the request that verified this webhook.
    public var verifiedAt: Double?
    /// The request the harness captured while it waited.
    public var verificationSample: MacWebhookVerificationSample?
    /// The event names this webhook accepts.  Absent means every event.
    public var eventTypes: [String]?
    /// The payload actions this webhook accepts.  Absent means every one.
    public var actions: [String]?
    /// The GitHub labels a pull request or issue must carry.
    public var requiredLabels: [String]?
    /// The GitHub workflow conclusions this webhook runs for.
    public var conclusions: [String]?
    /// GitHub only:  run for the repository's default branch.
    public var defaultBranchOnly: Bool?
    /// Sentry only:  ignore issues and events below this level.
    public var minSentryLevel: String?
    /// Sentry only:  ignore every delivery from these projects.
    public var excludeSentryProjects: [String]?
    /// PagerDuty only:  the incident urgency this webhook requires.
    public var pagerdutyUrgency: String?
    /// GitHub only:  run for merged pull requests.
    public var mergedPullRequestsOnly: Bool?
    /// How many deliveries the harness filtered at ingress.
    public var ignoredCount: Int?
    /// When the harness last filtered a delivery.
    public var lastIgnoredAt: Double?
    /// The quiet period after a run, in minutes.
    public var minGapMinutes: Int?
    /// Whether each delivery runs on a fresh thread.
    public var oneShotWake: Bool?

    public init(
        id: String,
        endpointId: String = "",
        name: String,
        prompt: String = "",
        botId: String,
        runOn: String = "bot",
        enabled: Bool = true,
        createdAt: Double = 0,
        updatedAt: Double = 0,
        lastReceivedAt: Double? = nil,
        lastRunId: String? = nil,
        deliveryCount: Int = 0,
        verificationPending: Bool? = nil,
        verifiedAt: Double? = nil,
        verificationSample: MacWebhookVerificationSample? = nil,
        eventTypes: [String]? = nil,
        actions: [String]? = nil,
        requiredLabels: [String]? = nil,
        conclusions: [String]? = nil,
        defaultBranchOnly: Bool? = nil,
        minSentryLevel: String? = nil,
        excludeSentryProjects: [String]? = nil,
        pagerdutyUrgency: String? = nil,
        mergedPullRequestsOnly: Bool? = nil,
        ignoredCount: Int? = nil,
        lastIgnoredAt: Double? = nil,
        minGapMinutes: Int? = nil,
        oneShotWake: Bool? = nil
    ) {
        self.id = id
        self.endpointId = endpointId
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastReceivedAt = lastReceivedAt
        self.lastRunId = lastRunId
        self.deliveryCount = deliveryCount
        self.verificationPending = verificationPending
        self.verifiedAt = verifiedAt
        self.verificationSample = verificationSample
        self.eventTypes = eventTypes
        self.actions = actions
        self.requiredLabels = requiredLabels
        self.conclusions = conclusions
        self.defaultBranchOnly = defaultBranchOnly
        self.minSentryLevel = minSentryLevel
        self.excludeSentryProjects = excludeSentryProjects
        self.pagerdutyUrgency = pagerdutyUrgency
        self.mergedPullRequestsOnly = mergedPullRequestsOnly
        self.ignoredCount = ignoredCount
        self.lastIgnoredAt = lastIgnoredAt
        self.minGapMinutes = minGapMinutes
        self.oneShotWake = oneShotWake
    }
}

/// The request the harness captured while it waited for a webhook's first
/// request.
public struct MacWebhookVerificationSample: Decodable, Equatable, Sendable {
    public var receivedAt: Double
    public var eventName: String?
    public var contentType: String?
    public var preview: String

    public init(
        receivedAt: Double,
        eventName: String? = nil,
        contentType: String? = nil,
        preview: String = ""
    ) {
        self.receivedAt = receivedAt
        self.eventName = eventName
        self.contentType = contentType
        self.preview = preview
    }
}

/// One delivery the harness saw, and what it did with it.
public struct MacWebhookAttempt: Decodable, Identifiable, Equatable, Sendable {
    public var id: String
    /// The webhook the delivery arrived for.
    public var webhookId: String
    public var receivedAt: Double
    /// What the harness did with the request:  `accepted`, `captured`,
    /// `duplicate`, `ignored` or `rejected`.
    public var outcome: String
    public var statusCode: Int
    public var eventName: String?
    public var preview: String?
    public var deliveryId: String?
    /// The run the delivery started, when it started one.
    public var runId: String?
    /// Why the harness ignored or refused it.
    public var reason: String?

    public init(
        id: String,
        webhookId: String,
        receivedAt: Double,
        outcome: String,
        statusCode: Int = 202,
        eventName: String? = nil,
        preview: String? = nil,
        deliveryId: String? = nil,
        runId: String? = nil,
        reason: String? = nil
    ) {
        self.id = id
        self.webhookId = webhookId
        self.receivedAt = receivedAt
        self.outcome = outcome
        self.statusCode = statusCode
        self.eventName = eventName
        self.preview = preview
        self.deliveryId = deliveryId
        self.runId = runId
        self.reason = reason
    }
}

/// Whether the webhook receiver is up, and the base it is reached at.
public struct MacWebhookIngress: Decodable, Equatable, Sendable {
    public var available: Bool
    /// The public base the receiver answers on.  This is the receiver's
    /// address, not a webhook's own private URL.
    public var baseUrl: String
    /// Why the receiver is not ready, when it is not.
    public var error: String?

    public init(available: Bool, baseUrl: String, error: String? = nil) {
        self.available = available
        self.baseUrl = baseUrl
        self.error = error
    }
}

/// What the harness answers when the window asks for the webhooks.
public struct MacWebhookList: Decodable, Equatable, Sendable {
    public var webhooks: [MacWebhook]
    /// The deliveries the harness has seen, newest last.
    public var attempts: [MacWebhookAttempt]
    /// The receiver's own status, when the harness reports one.
    public var ingress: MacWebhookIngress?

    public init(
        webhooks: [MacWebhook],
        attempts: [MacWebhookAttempt] = [],
        ingress: MacWebhookIngress? = nil
    ) {
        self.webhooks = webhooks
        self.attempts = attempts
        self.ingress = ingress
    }

    private enum CodingKeys: String, CodingKey {
        case webhooks, attempts, ingress
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        webhooks = try container.decode([MacWebhook].self, forKey: .webhooks)
        //  A harness that reports no deliveries yet says so with an empty
        //  list;  one that does not report them at all says nothing.
        attempts = try container.decodeIfPresent([MacWebhookAttempt].self, forKey: .attempts) ?? []
        ingress = try container.decodeIfPresent(MacWebhookIngress.self, forKey: .ingress)
    }
}

/// The answer a test request gets back.
public struct MacWebhookTestResult: Decodable, Equatable, Sendable {
    /// The run the test request started, when it started one.
    public var runId: String?
    public var deliveryId: String
    public var duplicate: Bool
    /// True when the harness captured the request as the webhook's first
    /// one, rather than running it.
    public var captured: Bool?
    /// True when the harness filtered the request away.
    public var ignored: Bool?

    public init(
        runId: String? = nil,
        deliveryId: String = "",
        duplicate: Bool = false,
        captured: Bool? = nil,
        ignored: Bool? = nil
    ) {
        self.runId = runId
        self.deliveryId = deliveryId
        self.duplicate = duplicate
        self.captured = captured
        self.ignored = ignored
    }
}

/// The body a webhook is changed with.
///
/// Every field here is one the window's form edits, and none is one it
/// leaves alone:  the harness's schema names them `name`, `prompt`,
/// `botId`, `runOn`, `eventTypes` and `minGapMinutes`.  A field the form
/// does not edit is left out entirely, so the harness keeps the value it
/// already had.
public struct MacWebhookInput: Equatable, Sendable {
    public var name: String
    public var prompt: String
    public var botId: String
    public var runOn: String
    /// The event names this webhook accepts.  Empty means every event.
    public var eventTypes: [String]
    /// The quiet period after a run, in minutes.
    public var minGapMinutes: Int

    public init(
        name: String,
        prompt: String,
        botId: String,
        runOn: String = "bot",
        eventTypes: [String] = [],
        minGapMinutes: Int = 0
    ) {
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.eventTypes = eventTypes
        self.minGapMinutes = minGapMinutes
    }

    /// The bytes the harness reads, key for key.
    public func body() -> [String: Any] {
        [
            "name": name,
            "prompt": prompt,
            "botId": botId,
            "runOn": runOn,
            "eventTypes": eventTypes,
            "minGapMinutes": minGapMinutes,
        ]
    }
}

extension CompanionClient {
    /// Every webhook the host keeps, with its recent deliveries and the
    /// receiver's own status.
    ///
    /// The route belongs to the computer, so it goes by the computer-only
    /// transport and the paired phone never builds it.
    public func webhooks() async throws -> MacWebhookList {
        let answer = try await computerRoute("GET", "/api/webhooks")
        do {
            return try JSONDecoder().decode(MacWebhookList.self, from: answer)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Saves the changes to one webhook.
    public func updateWebhook(id: String, input: MacWebhookInput) async throws -> MacWebhook {
        struct Answer: Decodable { let webhook: MacWebhook }
        let body = try JSONSerialization.data(withJSONObject: input.body())
        let answer = try await computerRoute("PATCH", "/api/webhooks/\(id)", body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: answer).webhook
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Pauses a webhook, or lets it run again.
    ///
    /// The harness reads the pause from `enabled` alone, and clears the
    /// verification wait with it:  the window sends both, the way the
    /// desktop app does.
    public func setWebhookEnabled(id: String, enabled: Bool) async throws -> MacWebhook {
        struct Answer: Decodable { let webhook: MacWebhook }
        let body = try JSONSerialization.data(
            withJSONObject: ["enabled": enabled, "verificationPending": false]
        )
        let answer = try await computerRoute("PATCH", "/api/webhooks/\(id)", body: body)
        do {
            return try JSONDecoder().decode(Answer.self, from: answer).webhook
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Removes a webhook.  Its delivery log goes with it.
    public func deleteWebhook(id: String) async throws {
        _ = try await computerRoute("DELETE", "/api/webhooks/\(id)")
    }

    /// Sends a test request to one webhook.
    ///
    /// The payload is the harness's own test event, the one
    /// `WebhookManager.test` sends when the caller gives it none.
    public func testWebhook(id: String) async throws -> MacWebhookTestResult {
        let body = try JSONSerialization.data(
            withJSONObject: ["event": "botfleet.test", "message": "Test webhook delivery"]
        )
        let answer = try await computerRoute("POST", "/api/webhooks/\(id)/test", body: body)
        do {
            return try JSONDecoder().decode(MacWebhookTestResult.self, from: answer)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }
}

extension MacWebhook {
    /// What the window calls this webhook's state.
    ///
    /// The words are the desktop app's, in the window's own caps.
    public var statusText: String {
        if verificationPending == true { return "Waiting For Test" }
        if verifiedAt != nil && !enabled { return "Ready To Enable" }
        if enabled { return "Active" }
        return "Paused"
    }

    /// Whether the window may turn this webhook on.
    ///
    /// A webhook the harness has not seen a request from yet waits for one:
    /// the harness captures the first authenticated request and shows what
    /// arrived before the webhook runs anything.
    public var canBeEnabled: Bool { verificationPending != true }

    /// Whether a test request sent from the window can start work.
    ///
    /// The harness sends a test request down the same path a delivery takes,
    /// and that path refuses a webhook that is not on.  A paused webhook has
    /// nothing to test, and a webhook waiting for its first request is off.
    public var canSendTest: Bool { enabled }

    /// The sentence the window gives when a webhook must not be turned on
    /// yet.  The desktop app says the same thing.
    public static let waitingForARequest = "Send a request before turning this webhook on"

    /// When a delivery last arrived, in the window's words.
    public func lastReceivedText(now: Date = Date()) -> String {
        macAgoText(at: lastReceivedAt, now: now)
    }
}

extension MacWebhookVerificationSample {
    /// When the harness captured this request, in the window's words.
    public func receivedText(now: Date = Date()) -> String {
        macAgoText(at: receivedAt, now: now)
    }

    /// The event the captured request carried, or what it was instead.
    public var eventText: String {
        if let eventName, !eventName.isEmpty { return eventName }
        return "Webhook Event"
    }
}

extension MacWebhookAttempt {
    /// What the window calls this delivery.
    public var outcomeText: String {
        switch outcome {
        case "accepted": return "Accepted"
        case "captured": return "Test Received"
        case "duplicate": return "Duplicate"
        case "ignored": return "Ignored"
        case "rejected": return "Rejected"
        default: return "Accepted"
        }
    }

    /// The event the delivery carried, or what it was instead.
    public var eventText: String {
        if let eventName, !eventName.isEmpty { return eventName }
        return outcome == "rejected" ? "Rejected Request" : "Webhook Event"
    }

    /// When the delivery arrived, in the window's words.
    public func receivedText(now: Date = Date()) -> String {
        macAgoText(at: receivedAt, now: now)
    }
}

extension MacWebhookTestResult {
    /// What the window says after a test request.
    public var summaryText: String {
        if captured == true { return "The request was captured as the first one." }
        if ignored == true { return "The request was ignored." }
        if duplicate { return "The request was a duplicate." }
        return "The request was accepted."
    }
}

/// How long ago a moment was, in the window's words.
private func macAgoText(at milliseconds: Double?, now: Date) -> String {
    guard let milliseconds else { return "Never" }
    let elapsed = max(0, now.timeIntervalSince1970 * 1_000 - milliseconds)
    if elapsed < 60_000 { return "Just Now" }
    if elapsed < 3_600_000 { return "\(Int(elapsed / 60_000))m Ago" }
    if elapsed < 86_400_000 { return "\(Int(elapsed / 3_600_000))h Ago" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "MMM d"
    return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1_000))
}
#endif
