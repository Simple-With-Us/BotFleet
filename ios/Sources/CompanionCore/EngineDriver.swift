import Foundation

// MARK: - Turn Input & Event Contracts

/// Canonical input for a single conversational or routine turn dispatched to a native engine driver.
/// Carries thread and bot identity, user prompt, model selection, resume cursor, working directory,
/// child environment overrides, and engine-specific session config options.
public struct TurnInput: Equatable, Sendable, Codable {
    public let threadId: String
    public let botId: String
    public let prompt: String
    public let modelId: String?
    public let resumeSessionId: String?
    public let workingDirectory: String?
    public let environment: [String: String]
    public let configOptions: [String: String]
    /// Trusted in-process preparation is never accepted from or exported to serialized turn input.
    public let toolPreparation: NativeTurnToolPreparation?

    // In-process consent for a single foreground submission. A serialized turn,
    // a paired request or a saved queue entry cannot opt into a backup.
    private(set) var macBackup: NativeMacModelBackup?
    private(set) var requiresConfirmedModel = false
    // A runtime registration cannot be supplied by a serialized caller.
    var macCodexRegistration: UUID?

    func continuingMacCodex(_ providerID: String) -> TurnInput {
        TurnInput(threadId: threadId, botId: botId, prompt: prompt, modelId: modelId,
                  resumeSessionId: providerID, workingDirectory: workingDirectory,
                  environment: environment, configOptions: configOptions, toolPreparation: toolPreparation)
    }

    func choosingMacBackup(_ backup: NativeMacModelBackup) -> TurnInput {
        var copy = self
        copy.macBackup = backup
        return copy
    }

    func requiringConfirmedModel() -> TurnInput {
        var copy = self
        copy.requiresConfirmedModel = true
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case threadId, botId, prompt, modelId, resumeSessionId, workingDirectory, environment, configOptions
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try values.decode(String.self, forKey: .threadId)
        botId = try values.decode(String.self, forKey: .botId)
        prompt = try values.decode(String.self, forKey: .prompt)
        modelId = try values.decodeIfPresent(String.self, forKey: .modelId)
        resumeSessionId = try values.decodeIfPresent(String.self, forKey: .resumeSessionId)
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory)
        environment = try values.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        configOptions = try values.decodeIfPresent([String: String].self, forKey: .configOptions) ?? [:]
        toolPreparation = nil
    }

    public init(
        threadId: String,
        botId: String,
        prompt: String,
        modelId: String? = nil,
        resumeSessionId: String? = nil,
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        configOptions: [String: String] = [:],
        toolPreparation: NativeTurnToolPreparation? = nil
    ) {
        self.threadId = threadId
        self.botId = botId
        self.prompt = prompt
        self.modelId = modelId
        self.resumeSessionId = resumeSessionId
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.configOptions = configOptions
        self.toolPreparation = toolPreparation
    }

    public func withToolPreparation(_ preparation: NativeTurnToolPreparation?) throws -> TurnInput {
        try preparation?.validate(forBot: botId)
        var copy = TurnInput(threadId: threadId, botId: botId, prompt: prompt, modelId: modelId,
            resumeSessionId: resumeSessionId, workingDirectory: workingDirectory, environment: environment,
            configOptions: configOptions, toolPreparation: preparation)
        copy.macBackup = macBackup
        copy.requiresConfirmedModel = requiresConfirmedModel
        copy.macCodexRegistration = macCodexRegistration
        return copy
    }
}

/// Canonical normalized event emitted by all native engine drivers during a turn.
/// Maps engine-specific wire frames (Claude stream-json, ACP JSON-RPC 2.0, Codex app-server)
/// into a single strongly-typed stream for persistence and UI rendering.
public enum TurnEvent: Equatable, Sendable, Codable {
    case sessionStarted(sessionId: String)
    case textDelta(String)
    case reasoningDelta(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case toolResult(id: String, output: String, isError: Bool)
    case permissionRequest(id: String, tool: String, description: String)
    case questionPresented
    case questionResolved
    case configUpdated(key: String, value: String)
    case completed(stopReason: String, inputTokens: Int?, outputTokens: Int?)
    case error(code: String, message: String)

    /// True when the event represents user-visible output or side-effects that must not be duplicated by a blind retry or failover.
    public var producesVisibleOutput: Bool {
        switch self {
        case .textDelta(let text):
            return !text.isEmpty
        case .reasoningDelta(let text):
            return !text.isEmpty
        case .toolCall, .toolResult, .permissionRequest, .questionPresented:
            return true
        case .sessionStarted, .configUpdated, .completed, .error, .questionResolved:
            return false
        }
    }

    /// True when the event terminates a turn stream.
    public var isTerminal: Bool {
        switch self {
        case .completed:
            return true
        default:
            return false
        }
    }
}

/// Protocol implemented by all native CLI engine runners (Claude Code, Grok ACP, MiniMax mcode, Muse ACP, Codex app-server).
public protocol EngineDriver: Sendable {
    var engineId: String { get }
    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent>
    func cancelTurn(threadId: String) async
}

// MARK: - Process Transport Abstractions

/// Exit disposition of a supervised child CLI process.
public enum ProcessExitReason: Equatable, Sendable, Codable {
    case exited(code: Int32)
    case signaled(signal: Int32)
    case cancelled
    case spawnFailed(message: String)
}

/// Specification for launching a native CLI engine subprocess.
public struct EngineSpawnSpec: Equatable, Sendable, Codable {
    public let executable: String
    public let arguments: [String]
    public let workingDirectory: String?
    public let environment: [String: String]
    /// Environment keys that must NOT reach the child process, even when the parent process carries them.
    ///
    /// `environment` is an overlay on the parent's environment, so dropping a key from it cannot express
    /// "the child must not see this key" — the parent still carries it.  A runner that must not hand an
    /// ambient API key to a CLI (so the CLI uses its subscription login instead of pay-as-you-go billing)
    /// states the key here.
    public let unsetEnvironmentKeys: [String]

    public init(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        unsetEnvironmentKeys: [String] = []
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.unsetEnvironmentKeys = unsetEnvironmentKeys
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.executable = try container.decode(String.self, forKey: .executable)
        self.arguments = try container.decode([String].self, forKey: .arguments)
        self.workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.unsetEnvironmentKeys = try container.decodeIfPresent([String].self, forKey: .unsetEnvironmentKeys) ?? []
    }
}

/// Direction of a native wire frame for diagnostic teeing.
public enum NativeProtocolDirection: String, Equatable, Sendable, Codable {
    case inbound = "in"
    case outbound = "out"
}

/// Redacted diagnostic record of a line sent to or received from a native CLI process.
public struct NativeProtocolRecord: Equatable, Sendable, Codable {
    public let engineId: String
    public let threadId: String
    public let direction: NativeProtocolDirection
    public let redactedLine: String
    public let timestamp: Double

    public init(
        engineId: String,
        threadId: String,
        direction: NativeProtocolDirection,
        line: String,
        timestamp: Double = Date().timeIntervalSince1970
    ) {
        self.engineId = engineId
        self.threadId = threadId
        self.direction = direction
        self.redactedLine = Self.redactSecrets(in: line)
        self.timestamp = timestamp
    }

    /// Redacts bearer tokens, API keys, and credential-shaped JSON fields before diagnostic logging.
    public static func redactSecrets(in raw: String) -> String {
        var result = raw
        // The first pattern keeps the JSON field name and quotes so the redacted line still reads as
        // the shape the CLI sent; every other pattern replaces the credential itself.
        let patterns: [(pattern: String, template: String)] = [
            (#"("?(?:api_key|apiKey|token|secret|password|authorization)"?\s*:\s*")([^"]+)(")"#, "$1[REDACTED]$3"),
            (#"(?i)(bearer\s+)([A-Za-z0-9._~+/=-]{8,})"#, "$1[REDACTED]"),
            (#"(sk-[A-Za-z0-9_-]{12,})"#, "[REDACTED]"),
            (#"(xai-[A-Za-z0-9_-]{12,})"#, "[REDACTED]"),
            (#"(gsk_[A-Za-z0-9_-]{12,})"#, "[REDACTED]"),
            (#"(AIza[A-Za-z0-9_-]{20,})"#, "[REDACTED]")
        ]
        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: entry.template)
        }
        return result
    }
}

/// Live handle to a spawned or scripted CLI session with line-delimited stdout, chunked stderr, and stdin writer.
public struct EngineProcessSession: Sendable {
    public let pid: Int32
    public let stdoutLines: AsyncStream<String>
    public let stderrChunks: AsyncStream<String>
    public let writeStdinLine: @Sendable (String) async throws -> Void
    public let closeStdin: @Sendable () async -> Void
    public let cancel: @Sendable () async -> Void
    public let waitForExit: @Sendable () async -> ProcessExitReason
    private(set) var isRoomProcess = false

    public init(
        pid: Int32,
        stdoutLines: AsyncStream<String>,
        stderrChunks: AsyncStream<String>,
        writeStdinLine: @escaping @Sendable (String) async throws -> Void,
        closeStdin: @escaping @Sendable () async -> Void,
        cancel: @escaping @Sendable () async -> Void,
        waitForExit: @escaping @Sendable () async -> ProcessExitReason
    ) {
        self.pid = pid
        self.stdoutLines = stdoutLines
        self.stderrChunks = stderrChunks
        self.writeStdinLine = writeStdinLine
        self.closeStdin = closeStdin
        self.cancel = cancel
        self.waitForExit = waitForExit
    }

    func cancelAndWaitForExit() async {
        await cancel()
        _ = await waitForExit()
    }

    func ownedByRoom(
        writeStdinLine: @escaping @Sendable (String) async throws -> Void,
        cancel: @escaping @Sendable () async -> Void,
        waitForExit: @escaping @Sendable () async -> ProcessExitReason
    ) -> Self {
        var session = Self(
            pid: pid, stdoutLines: stdoutLines, stderrChunks: stderrChunks,
            writeStdinLine: writeStdinLine, closeStdin: closeStdin, cancel: cancel, waitForExit: waitForExit
        )
        session.isRoomProcess = true
        return session
    }
}

/// Protocol abstracting child process spawning so engine runners work identically over
/// `ProcessSupervisorActor` (real POSIX processes) and `EngineReplayHarness` (deterministic fixtures).
public protocol EngineProcessLauncher: Sendable {
    func launch(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String
    ) async throws -> EngineProcessSession

    /// The launch that names the bot that owns the process.
    ///
    /// A room's thread belongs to the room and carries no bot of its own, so
    /// a launcher that records process ownership needs the answering bot
    /// named here.  A launcher that does not care about ownership keeps the
    /// default.
    func launch(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String,
        botId: String
    ) async throws -> EngineProcessSession
}

extension EngineProcessLauncher {
    public func launch(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String,
        botId: String
    ) async throws -> EngineProcessSession {
        try await launch(spec: spec, threadId: threadId, engineId: engineId)
    }

    func launchTurn(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String,
        botId: String
    ) async throws -> EngineProcessSession {
        guard let authority = NativeRoomLaunchAuthority.current else {
            return try await launch(spec: spec, threadId: threadId, engineId: engineId, botId: botId)
        }
        guard threadId.utf8.elementsEqual(authority.invocationId.utf8),
              botId.utf8.elementsEqual(authority.responderBotId.utf8) else {
            throw EngineDriverError.cancelled(threadId: threadId)
        }
        try authority.lifetime.promptGate.check()
        let session = try await launch(spec: spec, threadId: threadId, engineId: engineId, botId: botId)
        let tracked = authority.lifetime.track(session)
        do {
            try authority.lifetime.promptGate.check()
        } catch {
            await tracked.cancelAndWaitForExit()
            throw error
        }
        return tracked
    }
}

// MARK: - Errors & Retry / Failover Classification

/// Errors thrown by engine drivers and the turn dispatcher.
public enum EngineDriverError: LocalizedError, Equatable, Sendable {
    case turnAlreadyActive(threadId: String)
    case noEnginesConfigured(botId: String)
    case spawnFailed(String)
    case stdinWriteFailed(String)
    case protocolError(code: String, message: String)
    case stallTimedOut(threadId: String, timeoutSeconds: Double)
    case cancelled(threadId: String)

    public var errorDescription: String? {
        switch self {
        case .turnAlreadyActive(let threadId):
            return "A turn is already active on thread \(threadId)."
        case .noEnginesConfigured(let botId):
            return "No engines are configured for bot \(botId)."
        case .spawnFailed(let msg):
            return "Failed to spawn CLI process: \(msg)"
        case .stdinWriteFailed(let msg):
            return "Failed to write to child stdin: \(msg)"
        case .protocolError(let code, let message):
            return "Engine protocol error (\(code)): \(message)"
        case .stallTimedOut(let threadId, let timeoutSeconds):
            return "Turn on thread \(threadId) stalled for more than \(timeoutSeconds)s."
        case .cancelled(let threadId):
            return "Turn on thread \(threadId) was cancelled."
        }
    }
}

/// Verdict returned by `TurnRetryClassifier` for an engine error.
public struct TurnErrorVerdict: Equatable, Sendable {
    public let reason: String
    public let isTransient: Bool
    public let isFailoverEligible: Bool

    public init(reason: String, isTransient: Bool, isFailoverEligible: Bool) {
        self.reason = reason
        self.isTransient = isTransient
        self.isFailoverEligible = isFailoverEligible
    }
}

/// Classifies engine error events to decide retry and fallback-chain advancement.
/// Matches `server/drivers/retry.ts` semantics: transient transport/rate-limit errors may retry
/// before output is produced, while model/quota/provider errors advance the fallback chain.
public enum TurnRetryClassifier {
    static func classify(
        code: String, message: String, sawVisibleOutput: Bool, awaitingResume: Bool
    ) -> TurnErrorVerdict {
        let verdict = classify(code: code, message: message, sawVisibleOutput: sawVisibleOutput)
        guard awaitingResume else { return verdict }
        return TurnErrorVerdict(reason: verdict.reason, isTransient: verdict.isTransient, isFailoverEligible: false)
    }

    public static func classify(code: String, message: String, sawVisibleOutput: Bool) -> TurnErrorVerdict {
        // Once visible output or a tool call has been emitted, automatic retry or failover
        // is forbidden because re-running the prompt would duplicate text or side-effects.
        guard !sawVisibleOutput else {
            return TurnErrorVerdict(reason: code, isTransient: false, isFailoverEligible: false)
        }

        let lowerCode = code.lowercased()
        let lowerMsg = message.lowercased()

        // A provider that failed to confirm the conversation cannot authorize a different recipient.
        if lowerCode == "codex_resume_unconfirmed" || lowerCode == "resume_failed" {
            return TurnErrorVerdict(reason: lowerCode, isTransient: false, isFailoverEligible: false)
        }

        if lowerCode == "cancelled" || lowerCode == "interrupted" {
            return TurnErrorVerdict(reason: "cancelled", isTransient: false, isFailoverEligible: false)
        }

        if lowerCode == "rate_limited" || lowerCode == "overloaded" || lowerCode == "server_error" ||
            lowerCode == "connection_reset" || lowerCode == "stall_timeout" ||
            lowerCode == "acp_timeout" ||
            lowerMsg.contains("429") || lowerMsg.contains("rate limit") ||
            lowerMsg.contains("overloaded") || lowerMsg.contains("econnreset") ||
            lowerMsg.contains("503") || lowerMsg.contains("502") {
            return TurnErrorVerdict(reason: lowerCode, isTransient: true, isFailoverEligible: true)
        }

        if lowerCode == "unknown_model" || lowerCode == "model_not_found" ||
            lowerCode == "auth_required" || lowerCode == "invalid_credentials" ||
            lowerCode == "quota_exceeded" || lowerCode == "spawn_error" ||
            lowerCode == "process_signal" || lowerCode == "process_exit" ||
            lowerMsg.contains("model_not_found") || lowerMsg.contains("unknown model") {
            return TurnErrorVerdict(reason: lowerCode, isTransient: false, isFailoverEligible: true)
        }

        return TurnErrorVerdict(reason: lowerCode, isTransient: false, isFailoverEligible: true)
    }
}

// MARK: - Bounded Backpressure Event Buffer

/// Bounded ring buffer for `TurnEvent` values that coalesces adjacent `.textDelta` or
/// `.reasoningDelta` events under backpressure so high-frequency streaming never drops
/// structural tool/completion events or grows unbounded in memory.
public struct BoundedTurnEventBuffer: Sendable {
    public let capacity: Int
    private var storage: [TurnEvent] = []
    public private(set) var coalescedDeltaCount: Int = 0

    public init(capacity: Int = 256) {
        self.capacity = max(4, capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    public mutating func enqueue(_ event: TurnEvent) {
        // Coalesce adjacent text or reasoning deltas when the buffer is at capacity
        // or when the tail is already the same delta kind.
        if let last = storage.last {
            switch (last, event) {
            case (.textDelta(let prev), .textDelta(let next)) where storage.count >= capacity:
                storage[storage.count - 1] = .textDelta(prev + next)
                coalescedDeltaCount += 1
                return
            case (.reasoningDelta(let prev), .reasoningDelta(let next)) where storage.count >= capacity:
                storage[storage.count - 1] = .reasoningDelta(prev + next)
                coalescedDeltaCount += 1
                return
            default:
                break
            }
        }

        if storage.count >= capacity {
            // Compact any adjacent deltas across the buffer to free slots without losing text.
            if compactAdjacentDeltas() && storage.count < capacity {
                storage.append(event)
                return
            }
            // If still full, drop the oldest non-structural delta if possible.
            if let dropIdx = storage.firstIndex(where: {
                if case .textDelta = $0 { return true }
                if case .reasoningDelta = $0 { return true }
                return false
            }) {
                storage.remove(at: dropIdx)
            } else {
                storage.removeFirst()
            }
        }
        storage.append(event)
    }

    public mutating func dequeue() -> TurnEvent? {
        guard !storage.isEmpty else { return nil }
        return storage.removeFirst()
    }

    public mutating func drainAll() -> [TurnEvent] {
        defer { storage.removeAll(keepingCapacity: true) }
        return storage
    }

    private mutating func compactAdjacentDeltas() -> Bool {
        guard storage.count > 1 else { return false }
        var compacted: [TurnEvent] = []
        compacted.reserveCapacity(storage.count)
        var didCompact = false

        for event in storage {
            if let last = compacted.last {
                switch (last, event) {
                case (.textDelta(let a), .textDelta(let b)):
                    compacted[compacted.count - 1] = .textDelta(a + b)
                    coalescedDeltaCount += 1
                    didCompact = true
                    continue
                case (.reasoningDelta(let a), .reasoningDelta(let b)):
                    compacted[compacted.count - 1] = .reasoningDelta(a + b)
                    coalescedDeltaCount += 1
                    didCompact = true
                    continue
                default:
                    break
                }
            }
            compacted.append(event)
        }
        storage = compacted
        return didCompact
    }
}

// MARK: - TurnDispatcherActor & EngineCoordinatorActor

/// Trusted caller identity retained through the turn and driver teardown.
enum NativeTurnOrigin: Sendable {
    case unscoped
    case companion(userMessageId: String, roomId: String? = nil)
    case macWindow
    case macReply(NativeMacReplyRequest, authorization: NativeMacQueueAuthorization)
    case queuedMac(userMessageId: String, authorization: NativeMacQueueAuthorization)

    var isMacWindow: Bool {
        switch self {
        case .macWindow, .macReply: true
        default: false
        }
    }

    var userMessageId: String? {
        switch self {
        case .companion(let id, _), .queuedMac(let id, _): id
        case .macReply(let request, _): request.messageID
        case .unscoped, .macWindow: nil
        }
    }

    var companionRoomId: String? {
        if case .companion(_, let id) = self { return id }
        return nil
    }

    var queueAuthorization: NativeMacQueueAuthorization? {
        if case .queuedMac(_, let authorization) = self { return authorization }
        return nil
    }

    var isQueuedMac: Bool { queueAuthorization != nil }

    var isMacReply: Bool {
        if case .macReply = self { return true }
        return false
    }

    var admissionAuthorization: NativeMacQueueAuthorization? {
        if case .macReply(_, let authorization) = self { return authorization }
        return queueAuthorization
    }
}

enum NativeTranscriptOwner: Sendable {
    case dispatcher, room
}

/// One monotonic interval across opened engine streams for the same turn.
/// Held routes are skipped before calling beginAttempt. Only the successful
/// completion contributes token observations, which can include prior work.
struct NativeReplyMeasurement {
    private var start: ContinuousClock.Instant?
    private var firstText: ContinuousClock.Instant?
    private var attempts = 0

    mutating func beginAttempt(at now: ContinuousClock.Instant = .now) {
        if start == nil { start = now }
        attempts += 1
    }

    mutating func observeText(_ delta: String, at now: ContinuousClock.Instant = .now) {
        if firstText == nil && delta.contains(where: { !$0.isWhitespace }) { firstText = now }
    }

    func completed(
        input: Int?, output: Int?, at now: ContinuousClock.Instant = .now
    ) -> NativeReplyTiming? {
        guard let start, now >= start else { return nil }
        func milliseconds(_ end: ContinuousClock.Instant) -> Int {
            let time = start.duration(to: end).components
            return Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000)
        }
        return NativeReplyTiming(
            elapsedMS: milliseconds(now), firstTextMS: firstText.map(milliseconds), attempts: attempts,
            reportedInputTokens: input, reportedOutputTokens: output
        )
    }
}

struct NativeReplyMetadata: Encodable {
    let from: Sender?
    let modelSelection: ModelSelection?
    let replyTiming: NativeReplyTiming?

    init(route: NativeEngineRoute?, from: Sender? = nil, replyTiming: NativeReplyTiming? = nil) {
        self.from = from
        self.replyTiming = replyTiming
        if let route, let model = route.modelId,
           !route.engineId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelSelection = ModelSelection(instanceId: route.engineId, model: model)
        } else {
            modelSelection = nil
        }
    }

    func encodedJSON() throws -> String? {
        guard from != nil || modelSelection != nil || replyTiming != nil else { return nil }
        return String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

/// Per-thread turn dispatcher managing active turn state, stall detection, retry/failover across
/// a fallback chain of `EngineDriver`s, and SQLite transcript persistence via `DatabaseService`.
public actor TurnDispatcherActor {
    private struct ActiveTurnContext {
        let generation: UUID
        let threadId: String
        let botId: String
        let origin: NativeTurnOrigin
        let transcriptOwner: NativeTranscriptOwner
        let foreground: NativeForegroundChatActivity?
        var windowApprovalAuthorization: NativeApprovalAuthorization?
        let roomInvocation: NativeRoomInvocationLifetime?
        var currentEngine: any EngineDriver
        var currentModelId: String?
        let task: Task<Void, Never>
    }

    private struct ScheduledAdmission {
        let threadId: String
        let botId: String
        let authorization: NativeMacQueueAuthorization
    }
    private var scheduledAdmissions: [String: ScheduledAdmission] = [:]
    private var scheduledDrains: [CheckedContinuation<Void, Never>] = []
    private var activeTurns: [String: ActiveTurnContext] = [:]
    private var windowCursors: [Data: NativeCodexWindowCursor] = [:]
    private var unsettledTasks: [UUID: Task<Void, Never>] = [:]
    private struct Cancellation {
        let threadId: String
        let botId: String
        let origin: NativeTurnOrigin
        let transcriptOwner: NativeTranscriptOwner
        let foreground: NativeForegroundChatActivity?
        let roomInvocation: NativeRoomInvocationLifetime?
        let task: Task<Void, Never>
        var driverStopped = false
    }
    private var cancellations: [UUID: Cancellation] = [:]
    private var cancellationByThread: [String: UUID] = [:]
    private var nativeMacIdleWaiters: [Data: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var isShutdown = false
    private let database: DatabaseService?
    private let requiresDurablePersistence: Bool
    private var persistenceFailed = false
    private let stallTimeoutSeconds: Double
    private let maxRetriesPerEngine: Int
    private let retryDelaySeconds: Double
    private let bufferCapacity: Int
    private let recovery: NativeEngineRecoveryActor

    public init(
        database: DatabaseService? = nil,
        stallTimeoutSeconds: Double = 900.0,
        maxRetriesPerEngine: Int = 1,
        retryDelaySeconds: Double = 0.05,
        bufferCapacity: Int = 256,
        recovery: NativeEngineRecoveryActor = NativeEngineRecoveryActor(),
        requiresDurablePersistence: Bool = false
    ) {
        self.database = database
        self.requiresDurablePersistence = requiresDurablePersistence
        self.stallTimeoutSeconds = stallTimeoutSeconds
        self.maxRetriesPerEngine = maxRetriesPerEngine
        self.retryDelaySeconds = retryDelaySeconds
        self.bufferCapacity = bufferCapacity
        self.recovery = recovery
    }

    public func isTurnActive(threadId: String) -> Bool {
        activeTurns[threadId] != nil || cancellationByThread[threadId] != nil || scheduledAdmissions[threadId] != nil
    }

    public func isBotActive(botId: String) -> Bool {
        activeTurns.values.contains { $0.botId == botId } || cancellations.values.contains { $0.botId == botId }
            || scheduledAdmissions.values.contains { $0.botId == botId }
    }

    func isNativeMacQueueBotBusy(botId: String) -> Bool {
        activeTurns.values.contains { $0.botId.utf8.elementsEqual(botId.utf8) }
            || cancellations.values.contains { $0.botId.utf8.elementsEqual(botId.utf8) }
            || scheduledAdmissions.values.contains { $0.botId.utf8.elementsEqual(botId.utf8) }
    }

    func waitForNativeMacQueueIdle(botId: String) async {
        guard isNativeMacQueueBotBusy(botId: botId), !Task.isCancelled else { return }
        let key = Data(botId.utf8)
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, isNativeMacQueueBotBusy(botId: botId) else {
                    continuation.resume()
                    return
                }
                nativeMacIdleWaiters[key, default: [:]][id] = continuation
            }
        } onCancel: {
            Task { await self.cancelNativeMacIdleWaiter(key: key, id: id) }
        }
    }

    private func cancelNativeMacIdleWaiter(key: Data, id: UUID) {
        nativeMacIdleWaiters[key]?.removeValue(forKey: id)?.resume()
        if nativeMacIdleWaiters[key]?.isEmpty == true { nativeMacIdleWaiters.removeValue(forKey: key) }
    }

    private func notifyNativeMacQueueIdle(botId: String) {
        let key = Data(botId.utf8)
        guard nativeMacIdleWaiters[key] != nil, !isNativeMacQueueBotBusy(botId: botId),
              let waiters = nativeMacIdleWaiters.removeValue(forKey: key) else { return }
        for waiter in waiters.values { waiter.resume() }
    }

    /// Whether a room turn currently owns this bot, including a room turn
    /// that is still tearing down.  Room turns are exclusive across
    /// threads, so a caller that would be refused with `turnAlreadyActive`
    /// can ask first and wait for a later attempt instead.
    public func hasRoomTurn(botId: String) -> Bool {
        activeTurns.values.contains { $0.botId == botId && $0.transcriptOwner == .room }
            || cancellations.values.contains { $0.botId == botId && $0.transcriptOwner == .room }
    }

    /// How many turns are in flight right now.  Read-only composition glue
    /// for the Mac app's graceful-stop drain counters: the active engine
    /// turn count feeds the drain path's work-in-flight number.
    public func activeTurnCount() -> Int {
        activeTurns.count + cancellations.count + scheduledAdmissions.count
    }

    public func cancelTurn(threadId: String) async {
        if scheduledAdmissions[threadId]?.threadId.utf8.elementsEqual(threadId.utf8) == true {
            scheduledAdmissions[threadId]?.authorization.invalidate()
            return
        }
        guard let generation = activeTurns[threadId]?.generation ?? cancellationByThread[threadId] else { return }
        await cancelTurn(threadId: threadId, generation: generation)
    }

    func cancelTurn(threadId: String, userMessageId: String) async {
        if let active = activeTurns[threadId],
           active.threadId.utf8.elementsEqual(threadId.utf8),
           !active.origin.isMacWindow, active.origin.userMessageId?.utf8.elementsEqual(userMessageId.utf8) == true {
            await cancelTurn(threadId: threadId, generation: active.generation)
        } else if let generation = cancellationByThread[threadId],
                  let cancellation = cancellations[generation],
                  cancellation.threadId.utf8.elementsEqual(threadId.utf8),
                  !cancellation.origin.isMacWindow, cancellation.origin.userMessageId?.utf8.elementsEqual(userMessageId.utf8) == true {
            await cancelTurn(threadId: threadId, generation: generation)
        }
    }

    private func stopMacWindowTurn(botId: String, threadId: String, generation: UUID) async -> Bool {
        let active = activeTurns[threadId]
        let cancellation = cancellations[generation]
        let ownsActive = active?.foreground != nil && active?.generation == generation
            && active?.botId.utf8.elementsEqual(botId.utf8) == true
            && active?.threadId.utf8.elementsEqual(threadId.utf8) == true
        let ownsCancellation = cancellation?.foreground != nil
            && cancellation?.botId.utf8.elementsEqual(botId.utf8) == true
            && cancellation?.threadId.utf8.elementsEqual(threadId.utf8) == true
        guard ownsActive || ownsCancellation else { return false }
        await cancelTurn(threadId: threadId, generation: generation)
        return true
    }

    private func cancelTurn(threadId: String, generation: UUID) async {
        guard let task = beginCancellation(threadId: threadId, generation: generation) else { return }
        let cancellation = cancellations[generation]
        let ownedPipeline: Task<Void, Never>? = if cancellation?.foreground != nil
            || cancellation?.transcriptOwner == .room || cancellation?.origin.isQueuedMac == true {
            unsettledTasks[generation]
        } else { nil }
        await task.value
        if cancellation?.foreground != nil { finishCancellation(threadId: threadId, generation: generation) }
        // The retiring pipeline still owns its process handoff or window approval scope.
        await ownedPipeline?.value
        await cancellation?.roomInvocation?.cancelProcessesAndWait()
        finishCancellation(threadId: threadId, generation: generation)
    }

    /// Register teardown ownership before yielding, so every stop caller joins the same driver cancellation.
    private func beginCancellation(threadId: String, generation: UUID) -> Task<Void, Never>? {
        if let cancellation = cancellations[generation] {
            return cancellation.threadId.utf8.elementsEqual(threadId.utf8) ? cancellation.task : nil
        }
        guard let active = activeTurns[threadId], active.generation == generation,
              active.threadId.utf8.elementsEqual(threadId.utf8) else { return nil }
        active.windowApprovalAuthorization?.invalidate()
        active.origin.admissionAuthorization?.invalidate()
        active.roomInvocation?.promptGate.revoke()
        let driver = active.currentEngine
        let task = Task { await driver.cancelTurn(threadId: threadId) }
        cancellations[generation] = Cancellation(
            threadId: threadId, botId: active.botId, origin: active.origin,
            transcriptOwner: active.transcriptOwner, foreground: active.foreground, roomInvocation: active.roomInvocation, task: task
        )
        cancellationByThread[threadId] = generation
        windowCursors.removeValue(forKey: Data(threadId.utf8))
        activeTurns.removeValue(forKey: threadId)
        active.task.cancel()
        return task
    }

    private func finishCancellation(threadId: String, generation: UUID) {
        guard let cancellation = cancellations[generation], cancellation.threadId.utf8.elementsEqual(threadId.utf8) else { return }
        if (cancellation.foreground != nil || cancellation.origin.isQueuedMac), unsettledTasks[generation] != nil {
            cancellations[generation]?.driverStopped = true
            return
        }
        cancellations.removeValue(forKey: generation)
        if cancellationByThread[threadId] == generation { cancellationByThread.removeValue(forKey: threadId) }
        cancellation.foreground?.finish(
            .bot(id: cancellation.botId, threadId: cancellation.threadId), generation: generation, ending: .aborted
        )
        notifyNativeMacQueueIdle(botId: cancellation.botId)
    }

    /// Dispatches a turn across the provided ordered fallback chain of drivers.
    /// Persists user and assistant messages into `DatabaseService` when configured.
    public func dispatchTurn(
        input: TurnInput,
        fallbackChain: [any EngineDriver]
    ) throws -> AsyncStream<TurnEvent> {
        try dispatchTurn(
            input: input, fallbackChain: fallbackChain, origin: .unscoped,
            transcriptOwner: .dispatcher, admission: nil, turnTools: nil
        )
    }

    func dispatchTurn(
        input: TurnInput,
        fallbackChain: [any EngineDriver],
        origin: NativeTurnOrigin,
        transcriptOwner: NativeTranscriptOwner = .dispatcher,
        foreground: NativeForegroundChatActivity? = nil,
        turnTools: NativeTurnToolsActor? = nil
    ) async throws -> AsyncStream<TurnEvent> {
        guard transcriptOwner == .dispatcher, origin.userMessageId != nil else {
            return try dispatchTurn(
                input: input, fallbackChain: fallbackChain, origin: origin,
                transcriptOwner: transcriptOwner, foreground: foreground, admission: nil, turnTools: nil
            )
        }
        try Task.checkCancellation()
        // The dispatcher reserves the thread before the persistence task can run.
        return try await withCheckedThrowingContinuation { admission in
            do {
                _ = try dispatchTurn(
                    input: input, fallbackChain: fallbackChain, origin: origin,
                    transcriptOwner: transcriptOwner, foreground: foreground, admission: admission, turnTools: turnTools
                )
            } catch {
                admission.resume(throwing: error)
            }
        }
    }

    private func hasDispatchConflict(
        input: TurnInput, origin: NativeTurnOrigin, transcriptOwner: NativeTranscriptOwner
    ) -> Bool {
        if isTurnActive(threadId: input.threadId) { return true }
        // A Room speaker, a queued send and a selected reply each need an idle bot.
        func participantConflicts(botId: String, owner: NativeTranscriptOwner, otherOrigin: NativeTurnOrigin) -> Bool {
            if origin.isQueuedMac || otherOrigin.isQueuedMac || origin.isMacReply || otherOrigin.isMacReply {
                return botId.utf8.elementsEqual(input.botId.utf8)
            }
            return botId == input.botId && (transcriptOwner == .room || owner == .room)
        }
        return activeTurns.values.contains {
            participantConflicts(botId: $0.botId, owner: $0.transcriptOwner, otherOrigin: $0.origin)
        } || cancellations.values.contains {
            participantConflicts(botId: $0.botId, owner: $0.transcriptOwner, otherOrigin: $0.origin)
        } || scheduledAdmissions.values.contains {
            participantConflicts(botId: $0.botId, owner: .dispatcher, otherOrigin: .unscoped)
        }
    }

    /// Keep a normal dispatcher slot across the one-way database claim.
    /// Only a refusal before acceptance may return nil and retry on the next tick.
    func dispatchScheduledTurn(
        input: TurnInput, fallbackChain: [any EngineDriver], authorization: NativeMacQueueAuthorization,
        claim: @Sendable () async throws -> Bool
    ) async throws -> AsyncStream<TurnEvent>? {
        guard !isShutdown, !Task.isCancelled,
              !hasDispatchConflict(input: input, origin: .unscoped, transcriptOwner: .dispatcher)
        else { return nil }
        guard !fallbackChain.isEmpty else { throw EngineDriverError.noEnginesConfigured(botId: input.botId) }

        scheduledAdmissions[input.threadId] = ScheduledAdmission(
            threadId: input.threadId, botId: input.botId, authorization: authorization
        )
        defer {
            scheduledAdmissions.removeValue(forKey: input.threadId)
            notifyNativeMacQueueIdle(botId: input.botId)
            if scheduledAdmissions.isEmpty {
                let drains = scheduledDrains
                scheduledDrains.removeAll()
                for drain in drains { drain.resume() }
            }
        }
        guard try await claim() else { return nil }
        guard !isShutdown, !Task.isCancelled else {
            throw EngineDriverError.cancelled(threadId: input.threadId)
        }
        // No suspension between removing this reservation and installing the turn.
        scheduledAdmissions.removeValue(forKey: input.threadId)
        do {
            return try authorization.whileOpen {
                try dispatchTurn(input: input, fallbackChain: fallbackChain)
            }
        } catch is CancellationError {
            throw EngineDriverError.cancelled(threadId: input.threadId)
        }
    }

    private func dispatchTurn(
        input: TurnInput,
        fallbackChain: [any EngineDriver],
        origin: NativeTurnOrigin,
        transcriptOwner: NativeTranscriptOwner,
        foreground: NativeForegroundChatActivity? = nil,
        admission: CheckedContinuation<AsyncStream<TurnEvent>, Error>?,
        turnTools: NativeTurnToolsActor?
    ) throws -> AsyncStream<TurnEvent> {
        try Task.checkCancellation()
        // A selected reply must never fall back to a normal send or a Room.
        if case .macReply(let request, _) = origin {
            guard transcriptOwner == .dispatcher, foreground != nil,
                  request.reply.botID.utf8.elementsEqual(input.botId.utf8),
                  request.reply.threadID.utf8.elementsEqual(input.threadId.utf8),
                  request.prompt.utf8.elementsEqual(input.prompt.utf8) else {
                throw NativeDesktopChatError.threadNotOwned(threadId: input.threadId)
            }
        }
        guard !hasDispatchConflict(input: input, origin: origin, transcriptOwner: transcriptOwner) else {
            throw EngineDriverError.turnAlreadyActive(threadId: input.threadId)
        }
        guard !isShutdown else { throw EngineDriverError.cancelled(threadId: input.threadId) }
        guard !fallbackChain.isEmpty else {
            throw EngineDriverError.noEnginesConfigured(botId: input.botId)
        }

        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream(
            bufferingPolicy: .unbounded
        )

        let generation = UUID()
        let foreground = origin.isMacWindow && transcriptOwner == .dispatcher ? foreground : nil
        var presetScope: NativeCodexPresetScope?
        if transcriptOwner == .dispatcher, origin.userMessageId == nil || origin.isMacReply,
           var requested = NativeCodexPresetScope.current, requested.generation == nil, requested.matches(input) {
            requested.generation = generation
            presetScope = requested
        }

        let task = Task { [weak self, presetScope] in
            guard let self else {
                admission?.resume(throwing: EngineDriverError.cancelled(threadId: input.threadId))
                continuation.finish()
                return
            }
            let scope: NativeCodexPresetScope?
            if let presetScope, await presetScope.questions.bind(generation: generation) {
                scope = presetScope
            } else {
                scope = nil
            }
            let destination = NativeCompanionChat.Destination(botId: input.botId, threadId: input.threadId)
            let broker: NativeCompanionChat?
            let windowInteraction: NativeInteractiveApprovalBroker.Turn?
            if let scope {
                let authorization = scope.questions.windowApprovalAuthorization
                broker = await self.prepareWindowApprovalBroker(
                    for: destination, generation: generation, authorization: authorization
                )
                windowInteraction = await broker?.openWindowInteraction(
                    destination, generation: generation, authorization: authorization, questions: scope.questions
                )
            } else {
                broker = nil
                windowInteraction = nil
            }
            let ending = await NativeInteractiveApprovalBroker.$providerTurn.withValue(windowInteraction ?? NativeInteractiveApprovalBroker.providerTurn) {
                await NativeCodexPresetScope.$current.withValue(scope) {
                    await self.runTurnPipeline(
                        input: input,
                        fallbackChain: fallbackChain,
                        transcriptOwner: transcriptOwner,
                        generation: generation,
                        continuation: continuation,
                        origin: origin,
                        pendingAdmission: admission.map { ($0, stream) },
                        turnTools: turnTools
                    )
                }
            }
            // Hold the generation's admission until its local and paired cards are retired.
            await scope?.questions.close()
            if let windowInteraction { await broker?.closeWindowInteraction(windowInteraction) }
            await self.finishTurn(threadId: input.threadId, generation: generation, ending: ending)
            continuation.finish()
        }

        activeTurns[input.threadId] = ActiveTurnContext(
            generation: generation,
            threadId: input.threadId,
            botId: input.botId,
            origin: origin,
            transcriptOwner: transcriptOwner,
            foreground: foreground,
            windowApprovalAuthorization: nil,
            roomInvocation: transcriptOwner == .room ? NativeRoomLaunchAuthority.current?.lifetime : nil,
            currentEngine: fallbackChain[0],
            currentModelId: input.modelId,
            task: task
        )
        unsettledTasks[generation] = task
        foreground?.begin(.bot(id: input.botId, threadId: input.threadId), generation: generation) {
            [weak self, botId = input.botId, threadId = input.threadId] in
            await self?.stopMacWindowTurn(botId: botId, threadId: threadId, generation: generation) == true
        }

        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                Task { await self?.cancelTurn(threadId: input.threadId, generation: generation) }
            }
        }

        return stream
    }

    // A task with a weak dispatcher capture can start on another executor.
    // Install the exact window gate after binding the scope and before opening the broker.
    private func prepareWindowApprovalBroker(
        for destination: NativeCompanionChat.Destination, generation: UUID, authorization: NativeApprovalAuthorization
    ) -> NativeCompanionChat? {
        let threadId = destination.threadId
        guard let active = activeTurns[threadId], active.generation == generation,
              let broker = active.foreground?.approvalBroker(for: destination, generation: generation) else { return nil }
        activeTurns[threadId]?.windowApprovalAuthorization = authorization
        return broker
    }

    private func updateCurrentEngine(threadId: String, generation: UUID, engine: any EngineDriver, modelId: String?) {
        if var ctx = activeTurns[threadId], ctx.generation == generation {
            ctx.currentEngine = engine
            ctx.currentModelId = modelId
            activeTurns[threadId] = ctx
        }
    }

    private func finishTurn(threadId: String, generation: UUID, ending: NativeForegroundChatActivity.Ending) {
        unsettledTasks.removeValue(forKey: generation)
        if cancellations[generation]?.driverStopped == true {
            finishCancellation(threadId: threadId, generation: generation)
            return
        }
        guard let active = activeTurns[threadId], active.generation == generation,
              active.threadId.utf8.elementsEqual(threadId.utf8) else { return }
        activeTurns.removeValue(forKey: threadId)
        active.foreground?.finish(
            .bot(id: active.botId, threadId: active.threadId), generation: generation, ending: ending
        )
        notifyNativeMacQueueIdle(botId: active.botId)
    }

    /// Fence admission before cancelling owned turns, then await their persistence and stream settlement.
    public func shutdownAndDrain() async throws {
        for slot in scheduledAdmissions.values { slot.authorization.invalidate() }
        isShutdown = true
        windowCursors.removeAll()
        let turns = Array(activeTurns.values)
        for turn in turns {
            _ = beginCancellation(threadId: turn.threadId, generation: turn.generation)
        }
        let tasks = Array(unsettledTasks.values)
        let pendingCancellations = Array(cancellations)
        for (generation, cancellation) in pendingCancellations {
            await cancellation.task.value
            finishCancellation(threadId: cancellation.threadId, generation: generation)
        }
        for task in tasks { await task.value }
        if !scheduledAdmissions.isEmpty {
            await withCheckedContinuation { scheduledDrains.append($0) }
        }
        guard !persistenceFailed else {
            throw EngineDriverError.protocolError(code: "persistence_failed", message: "Native turn persistence did not complete")
        }
    }

    private func dispatchIsCurrent(threadId: String, generation: UUID) -> Bool {
        activeTurns[threadId]?.generation == generation
    }

    /// Writes a plain explanation into the conversation when a turn that
    /// already stored the person's message cannot reply.  A stopped turn
    /// stays quiet.  A store that cannot take the line still ends the
    /// stream, so the window is not left waiting.
    private func recordUnansweredTurn(threadId: String, code: String, detail: String) async {
        guard let database else { return }
        let text = NativeTurnFailureCopy.sentence(code: code, detail: detail)
        guard !text.isEmpty else { return }
        NSLog("%@", text)
        let existing = (try? await database.loadMessages(forThread: threadId)) ?? []
        let createdAt = max(Date().timeIntervalSince1970, (existing.map(\.createdAt).max() ?? 0) + 0.001)
        do {
            try await database.insertMessage(
                MessageRecord(
                    id: "notice-\(UUID().uuidString)",
                    threadId: threadId,
                    role: "assistant",
                    kind: "text",
                    content: text,
                    createdAt: createdAt
                )
            )
        } catch {
            return
        }
    }

    private func endUnanswered(
        threadId: String,
        code: String,
        message: String,
        continuation: AsyncStream<TurnEvent>.Continuation
    ) async {
        await recordUnansweredTurn(threadId: threadId, code: code, detail: message)
        continuation.yield(.error(code: code, message: message))
    }

    private func prepareCompanionTurn(
        input: TurnInput, userMessageId: String, origin: NativeTurnOrigin, turnTools: NativeTurnToolsActor?
    ) async throws -> TurnInput {
        try Task.checkCancellation()
        let preparation = if let turnTools {
            await turnTools.prepare(botId: input.botId)
        } else {
            input.toolPreparation
        }
        let prepared: TurnInput
        do {
            prepared = try input.withToolPreparation(preparation)
        } catch {
            throw EngineDriverError.protocolError(
                code: "tool_preparation_failed", message: "Native turn tools could not be prepared"
            )
        }
        try Task.checkCancellation()

        let claim: DatabaseService.CompanionPromptClaim
        do {
            guard let database else { throw DatabaseError.openFailed("Native turn store unavailable") }
            if case .macReply(let request, let authorization) = origin {
                // Only the driver sees the quote. The receipt and conversation
                // store the typed text and the verified source reference.
                claim = try await database.claimNativeMacReply(request, model: input.modelId, authorization: authorization)
            } else {
                claim = try await database.claimCompanionPrompt(
                    MessageRecord(
                        id: userMessageId,
                        threadId: input.threadId,
                        role: "user",
                        kind: "text",
                        content: input.prompt,
                        createdAt: Date().timeIntervalSince1970,
                        model: input.modelId
                    ),
                    botId: input.botId, roomId: origin.companionRoomId, nativeMacQueueAuthorization: origin.queueAuthorization
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeDesktopChatError where origin.isQueuedMac || origin.isMacReply {
            throw error
        } catch let error as NativeMacQueueError where origin.isQueuedMac {
            throw error
        } catch {
            if requiresDurablePersistence { persistenceFailed = true }
            throw EngineDriverError.protocolError(
                code: "persistence_failed", message: "Native turn input could not be persisted"
            )
        }

        switch claim {
        case .stored:
            // The committed user message is also the durable acceptance receipt.
            // A transport retry cannot safely repeat an accepted turn's tool work.
            return prepared
        case .duplicate:
            throw EngineDriverError.protocolError(
                code: "duplicate_user_message_id", message: "The message ID is already in use"
            )
        case .invalidMessageId:
            throw EngineDriverError.protocolError(
                code: "invalid_user_message_id", message: "The message ID is invalid"
            )
        case .conversationUnavailable:
            throw NativeDesktopChatError.threadNotOwned(threadId: input.threadId)
        }
    }

    private func runTurnPipeline(
        input originalInput: TurnInput,
        fallbackChain: [any EngineDriver],
        transcriptOwner: NativeTranscriptOwner,
        generation: UUID,
        continuation: AsyncStream<TurnEvent>.Continuation,
        origin: NativeTurnOrigin,
        pendingAdmission: (CheckedContinuation<AsyncStream<TurnEvent>, Error>, AsyncStream<TurnEvent>)?,
        turnTools: NativeTurnToolsActor?
    ) async -> NativeForegroundChatActivity.Ending {
        var ending: NativeForegroundChatActivity.Ending = .failed

        // Taking a cursor is destructive, including for a phone, queue or failed send.
        let key = Data(originalInput.threadId.utf8)
        let previous = windowCursors.removeValue(forKey: key)
        var savedPromptID: String?
        let input: TurnInput
        if let userMessageId = origin.userMessageId, let (admission, stream) = pendingAdmission {
            do {
                input = try await prepareCompanionTurn(
                    input: originalInput, userMessageId: userMessageId, origin: origin, turnTools: turnTools
                )
                admission.resume(returning: stream)
            } catch is CancellationError {
                admission.resume(throwing: EngineDriverError.cancelled(threadId: originalInput.threadId))
                return .aborted
            } catch {
                admission.resume(throwing: error)
                return .failed
            }
        } else {
            input = originalInput
        }

        if pendingAdmission == nil, transcriptOwner == .dispatcher, let database {
            do {
                let now = Date().timeIntervalSince1970
                // Preserve the existing title and bot ownership when persisting a
                // native turn.  A room's thread belongs to the room and to
                // no bot, so a turn in it must not hand the thread to the
                // bot that answered.
                let existing = try await database.loadThread(id: originalInput.threadId)
                try await database.upsertThread(
                    ThreadRecord(
                        id: originalInput.threadId,
                        title: existing?.title ?? originalInput.threadId,
                        botId: existing.map { $0.botId } ?? originalInput.botId,
                        createdAt: existing?.createdAt ?? now,
                        updatedAt: now
                    )
                )
                let promptID = "user-\(UUID().uuidString)"
                try await database.insertMessage(
                    MessageRecord(
                        id: promptID,
                        threadId: originalInput.threadId,
                        role: "user",
                        kind: "text",
                        content: originalInput.prompt,
                        createdAt: now,
                        model: originalInput.modelId
                    )
                )
                savedPromptID = promptID
            } catch {
                if requiresDurablePersistence {
                    persistenceFailed = true
                    await endUnanswered(
                        threadId: originalInput.threadId,
                        code: "persistence_failed",
                        message: "Native turn input could not be persisted",
                        continuation: continuation
                    )
                    return .failed
                }
            }
        }

        var windowScope: NativeCodexWindowCursor.Scope?
        var priorReceipt: NativeCodexWindowCursor.Receipt?
        if case .macWindow = origin, transcriptOwner == .dispatcher, let database, let savedPromptID,
           activeTurns[input.threadId]?.foreground != nil, fallbackChain.count == 1,
           let runner = fallbackChain.first as? CodexAppServerRunner, runner.engineId == "codex",
           let scope = NativeCodexWindowCursor.Scope(input, driver: runner.windowDriverID) {
            windowScope = scope
            if let previous, previous.scope == scope {
                do {
                    let page = try await database.loadRecentMessages(forThread: input.threadId, limit: 3)
                    if previous.follows(page.messages, before: savedPromptID) { priorReceipt = previous.receipt }
                } catch {
                    await endUnanswered(threadId: input.threadId, code: "codex_resume_unconfirmed",
                                        message: "The previous reply could not be verified.", continuation: continuation)
                    return .failed
                }
            }
        }

        var accumulatedText = ""
        var buffer = BoundedTurnEventBuffer(capacity: bufferCapacity)
        var lastErrorEvent: TurnEvent?
        var measurement = NativeReplyMeasurement()

        engineLoop: for (engineIndex, driver) in fallbackChain.enumerated() {
            if Task.isCancelled || !dispatchIsCurrent(threadId: input.threadId, generation: generation) { return .aborted }
            let primary = priorReceipt.map { input.continuingMacCodex($0.providerID) } ?? input
            let engineInput = engineIndex == 0 ? primary : (input.macBackup?.freshAttempt(input) ?? input.forBackupEngine())
            let route = NativeEngineRoute(botId: input.botId, engineId: driver.engineId, modelId: engineInput.modelId)
            // A Codex resume is bound to the original provider until that
            // provider confirms the saved thread, including watchdog failures.
            let expectedResume = (driver is CodexAppServerRunner || driver.engineId == "codex")
                ? engineInput.resumeSessionId : nil
            if await recovery.hold(for: route) != nil {
                if expectedResume != nil { break engineLoop }
                continue
            }
            updateCurrentEngine(threadId: input.threadId, generation: generation, engine: driver, modelId: engineInput.modelId)

            var attempt = 0
            while attempt <= maxRetriesPerEngine {
                if Task.isCancelled || !dispatchIsCurrent(threadId: input.threadId, generation: generation) { return .aborted }
                if let backup = input.macBackup {
                    do {
                        guard case .macWindow = origin, transcriptOwner == .dispatcher,
                              driver.engineId == "codex", backup.matches(input), let database else {
                            throw NativeDesktopBotManagementError.invalidModelSelection
                        }
                        try await database.requireCurrentBackup(backup)
                    } catch {
                        await endUnanswered(
                            threadId: input.threadId, code: "backup_selection_changed",
                            message: "The saved backup or conversation changed before the model could start.",
                            continuation: continuation
                        )
                        return .failed
                    }
                    guard !Task.isCancelled, dispatchIsCurrent(threadId: input.threadId, generation: generation)
                    else { return .aborted }
                }
                let windowAttempt = windowScope.map { _ in NativeCodexWindowAttempt(previous: priorReceipt) }
                var unconfirmedResume = expectedResume
                var sawVisibleOutput = false
                var terminalError: (code: String, message: String)?
                var didComplete = false
                var timing: NativeReplyTiming?
                var activityPrefix = ""
                var pendingWorkTools: Set<String> = []
                var presetScope = NativeCodexPresetScope.current
                presetScope?.attempt = UUID()
                let windowApprovalAttempt = NativeInteractiveApprovalBroker.providerTurn?.isWindow == true
                    ? NativeWindowApprovalAttempt() : nil

                do {
                    // A driver can defer producing events until the stream is consumed.
                    let outcome = try await NativeWindowApprovalAttempt.$current.withValue(windowApprovalAttempt) {
                        let driverStream = try await NativeCodexPresetScope.$current.withValue(presetScope) {
                            // Committing a Mac reply transfers ownership from the
                            // draft sheet to the foreground turn. Sheet dismissal
                            // must never revoke an accepted prompt. Explicit Stop
                            // cancels this dispatch task and its exact generation.
                            try Task.checkCancellation()
                            if let authorization = origin.queueAuthorization {
                                try authorization.whileOpen {}
                            }
                            let started = ContinuousClock.now
                            let stream = try await NativeCodexWindowAttempt.$current.withValue(windowAttempt) {
                                try await driver.sendTurn(input: engineInput)
                            }
                            // Count opened streams only. Preserve startup time for a successful open.
                            measurement.beginAttempt(at: started)
                            return stream
                        }
                        return await consumeWithStallWatchdog(
                            driverStream: driverStream,
                            driver: driver,
                            threadId: input.threadId
                        ) { event in
                            guard await self.dispatchIsCurrent(threadId: input.threadId, generation: generation) else { return }
                            if case .sessionStarted(let sessionID) = event, let expected = unconfirmedResume,
                               sessionID.utf8.elementsEqual(expected.utf8) {
                                unconfirmedResume = nil
                            }
                            if event.producesVisibleOutput {
                                sawVisibleOutput = true
                            }
                            if case .textDelta(let delta) = event {
                                measurement.observeText(delta)
                                accumulatedText += delta
                                activityPrefix = String((activityPrefix + delta).prefix(512))
                                if NativeEngineLimitClassifier.isHealthyPrefix(activityPrefix) {
                                    await self.recovery.markHealthy(route: route)
                                }
                            }
                            if case .toolCall(let id, let name, _) = event {
                                pendingWorkTools.remove(id)
                                if pendingWorkTools.count < 1_024, NativeEngineLimitClassifier.isWorkTool(name) {
                                    pendingWorkTools.insert(id)
                                }
                            }
                            if case .toolResult(let id, _, let isError) = event,
                               pendingWorkTools.remove(id) != nil, !isError {
                                await self.recovery.markHealthy(route: route)
                            }
                            if case .error(let code, let message) = event {
                                terminalError = (code, message)
                                return
                            }
                            if case .completed(let stopReason, let reportedInput, let reportedOutput) = event {
                                // Error-plus-completed is one failed attempt, not a successful reply.
                                if terminalError != nil { return }
                                if let code = NativeEngineLimitClassifier.completionFailureCode(stopReason) {
                                    terminalError = (code, code == "cancelled" ? "Engine turn was cancelled" : "Engine ended without a successful completion")
                                    return
                                }
                                if !didComplete {
                                    timing = measurement.completed(input: reportedInput, output: reportedOutput)
                                }
                                didComplete = true
                            }
                            buffer.enqueue(event)
                            while let next = buffer.dequeue() {
                                continuation.yield(next)
                            }
                        }
                    }

                    if case .stalled = outcome {
                        terminalError = ("stall_timeout", "Turn stalled with no events for \(stallTimeoutSeconds)s")
                    }
                    if case .providerLimit(let code) = outcome {
                        terminalError = (code, "Engine remained quiet after reporting a provider limit")
                    }
                } catch {
                    terminalError = ("spawn_error", error.localizedDescription)
                }
                if windowApprovalAttempt?.finish() == true { sawVisibleOutput = true }

                if Task.isCancelled || !dispatchIsCurrent(threadId: input.threadId, generation: generation) { return .aborted }

                if unconfirmedResume != nil && terminalError == nil {
                    terminalError = ("codex_resume_unconfirmed", "The provider did not confirm the requested conversation.")
                    didComplete = false
                }

                if let err = terminalError, !didComplete {
                    // The watchdog can stop the event stream just before the
                    // mailbox presents a question. The original attempt still
                    // owns that visible work even if its marker was dropped.
                    if !sawVisibleOutput, let presetScope, let attempt = presetScope.attempt {
                        sawVisibleOutput = await presetScope.questions.didPresent(generation: generation, attempt: attempt)
                        guard !Task.isCancelled, dispatchIsCurrent(threadId: input.threadId, generation: generation) else { return .aborted }
                    }
                    await recovery.markUnhealthy(route: route)
                    let limit = NativeEngineLimitClassifier.classify(code: err.code, message: err.message)
                    if let limit {
                        let activeSiblings = Set(activeTurns.values.filter {
                            $0.currentEngine.engineId == driver.engineId && $0.currentModelId == engineInput.modelId
                        }.map(\.botId))
                        await recovery.recordFailure(route: route, limit: limit, activeSiblingBots: activeSiblings)
                    }
                    let errorEvent = TurnEvent.error(code: err.code, message: err.message)
                    lastErrorEvent = errorEvent
                    let verdict = TurnRetryClassifier.classify(
                        code: err.code,
                        message: err.message,
                        sawVisibleOutput: sawVisibleOutput,
                        awaitingResume: unconfirmedResume != nil
                    )

                    // A watchdog timeout can race a successful write before the session event is read.
                    // Preserve transient classification but never replay that ambiguous attempt.
                    if priorReceipt == nil && unconfirmedResume == nil && input.macBackup == nil && !origin.isQueuedMac &&
                        limit == nil && verdict.isTransient && attempt < maxRetriesPerEngine {
                        attempt += 1
                        if retryDelaySeconds > 0 {
                            try? await Task.sleep(nanoseconds: UInt64(retryDelaySeconds * 1_000_000_000))
                        }
                        continue
                    }

                    if !origin.isQueuedMac && verdict.isFailoverEligible && (engineIndex + 1) < fallbackChain.count
                        && (input.macBackup == nil || (limit != nil && NativeMacModelBackup.canAdvance(
                            code: err.code, message: err.message
                        ))) {
                        // Advance to the next fallback engine in the chain.
                        continue engineLoop
                    }

                    // Terminal failure on the final eligible engine: say so in the
                    // conversation, then emit the error event.
                    if case .error(let code, let message) = errorEvent {
                        if code == "cancelled" { ending = .aborted }
                        await endUnanswered(
                            threadId: input.threadId,
                            code: code,
                            message: message,
                            continuation: continuation
                        )
                    }
                    return ending
                }

                if didComplete {
                    ending = .completed
                    // Room storage reads the selected route after the dispatcher closes its stream.
                    activeTurns[input.threadId]?.roomInvocation?.recordCompletedRoute(route, timing: timing)
                    await recovery.markHealthy(route: route)
                    await recovery.clearSuccessfulQuota(route: route)
                    if transcriptOwner == .dispatcher, let database, !accumulatedText.isEmpty {
                        do {
                            let replyID = "assistant-\(UUID().uuidString)"
                            try await database.insertMessage(
                                MessageRecord(
                                    id: replyID,
                                    threadId: input.threadId,
                                    role: "assistant",
                                    kind: "text",
                                    content: origin.userMessageId != nil
                                        ? Redact.redactSecretsInText(accumulatedText) : accumulatedText,
                                    createdAt: Date().timeIntervalSince1970,
                                    model: route.modelId,
                                    metadataJSON: try NativeReplyMetadata(route: route, replyTiming: timing).encodedJSON()
                                )
                            )
                            if let windowScope, let savedPromptID, let receipt = windowAttempt?.receipt,
                               !Task.isCancelled, dispatchIsCurrent(threadId: input.threadId, generation: generation) {
                                if windowCursors.count >= 64, let first = windowCursors.keys.first {
                                    windowCursors.removeValue(forKey: first)
                                }
                                windowCursors[key] = NativeCodexWindowCursor(
                                    scope: windowScope, receipt: receipt, promptID: savedPromptID,
                                    prompt: input.prompt, replyID: replyID, reply: accumulatedText
                                )
                            }
                        } catch {
                            if requiresDurablePersistence {
                                ending = .failed
                                persistenceFailed = true
                                await endUnanswered(
                                    threadId: input.threadId,
                                    code: "persistence_failed",
                                    message: "Native turn output could not be persisted",
                                    continuation: continuation
                                )
                            }
                        }
                    }
                    return ending
                }

                // The engine stream ended without a terminal event and without an error.
                // Failing over is only safe while nothing has been produced: once visible output or a
                // tool call exists, re-running the prompt on the next engine would duplicate text or
                // side-effects.  That is the same rule `TurnRetryClassifier` applies to error paths.
                if sawVisibleOutput {
                    await endUnanswered(
                        threadId: input.threadId,
                        code: "eof_before_result",
                        message: "Engine stream ended before completing the turn after visible output",
                        continuation: continuation
                    )
                    return .failed
                }

                if input.macBackup == nil && !origin.isQueuedMac && (engineIndex + 1) < fallbackChain.count {
                    // Nothing was produced, so the next engine can safely take the turn.
                    continue engineLoop
                }

                // Last engine in the chain: the turn still ends with exactly one terminal event.
                await endUnanswered(
                    threadId: input.threadId,
                    code: "eof_before_result",
                    message: "Engine stream ended before completing the turn",
                    continuation: continuation
                )
                return .failed
            }
        }

        if let lastErrorEvent {
            if case .error(let code, let message) = lastErrorEvent {
                await endUnanswered(
                    threadId: input.threadId,
                    code: code,
                    message: message,
                    continuation: continuation
                )
            }
        } else {
            await endUnanswered(
                threadId: input.threadId,
                code: "all_routes_held",
                message: "The selected engines are temporarily unavailable.\u{00A0} The turn can resume when a limit clears.",
                continuation: continuation
            )
        }
        return ending
    }

    private enum StreamConsumptionOutcome {
        case finished
        case stalled
        case providerLimit(code: String)
    }

    private func consumeWithStallWatchdog(
        driverStream: AsyncStream<TurnEvent>,
        driver: any EngineDriver,
        threadId: String,
        onEvent: @escaping (TurnEvent) async -> Void
    ) async -> StreamConsumptionOutcome {
        let outcome = await NativeEngineQuietWatchdog.consume(
            stream: driverStream, driver: driver, threadId: threadId,
            policy: NativeEngineQuietPolicy(hardQuietSeconds: stallTimeoutSeconds), onEvent: onEvent
        )
        switch outcome {
        case .finished: return .finished
        case .stalled: return .stalled
        case .providerLimit(let code): return .providerLimit(code: code)
        }
    }

}

/// Top-level coordinator registering engine drivers and bot fallback chains,
/// routing turns through `TurnDispatcherActor` and broadcasting live `TurnEvent`s.
public actor EngineCoordinatorActor {
    private var driversById: [String: any EngineDriver] = [:]
    private var botFallbackChains: [String: [String]] = [:]
    private let dispatcher: TurnDispatcherActor
    private let turnTools: NativeTurnToolsActor?
    private var isShutdown = false

    public init(
        drivers: [any EngineDriver] = [],
        botFallbackChains: [String: [String]] = [:],
        dispatcher: TurnDispatcherActor = TurnDispatcherActor(),
        turnTools: NativeTurnToolsActor? = nil
    ) {
        for driver in drivers {
            self.driversById[driver.engineId] = driver
        }
        self.botFallbackChains = botFallbackChains
        self.dispatcher = dispatcher
        self.turnTools = turnTools
    }

    public func registerDriver(_ driver: any EngineDriver) {
        driversById[driver.engineId] = driver
    }

    public func setFallbackChain(forBot botId: String, engineIds: [String]) {
        botFallbackChains[botId] = engineIds
    }

    public func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        try await sendTurn(input: input, origin: .unscoped)
    }

    /// The room owns its shared transcript.  The driver only receives its private
    /// per-invocation thread and the tools prepared for this particular speaker.
    func sendRoomTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        try await sendTurn(input: input, origin: .unscoped, transcriptOwner: .room)
    }

    func sendTurn(
        input: TurnInput, origin: NativeTurnOrigin, transcriptOwner: NativeTranscriptOwner = .dispatcher,
        foreground: NativeForegroundChatActivity? = nil
    ) async throws -> AsyncStream<TurnEvent> {
        let (preparedInput, chain) = try await preparedRoute(
            input: input, origin: origin, transcriptOwner: transcriptOwner, foreground: foreground
        )
        guard !isShutdown else { throw EngineDriverError.cancelled(threadId: input.threadId) }
        return try await dispatcher.dispatchTurn(
            input: preparedInput, fallbackChain: chain, origin: origin, transcriptOwner: transcriptOwner,
            foreground: foreground, turnTools: turnTools
        )
    }

    /// The caller can retry an unclaimed wait when the dispatcher returns nil.
    func sendScheduledTurn(
        input: TurnInput, authorization: NativeMacQueueAuthorization = NativeMacQueueAuthorization(),
        claim: @Sendable () async throws -> Bool
    ) async throws -> AsyncStream<TurnEvent>? {
        let route: (TurnInput, [any EngineDriver])
        do {
            route = try await preparedRoute(
                input: input, origin: .unscoped, transcriptOwner: .dispatcher, foreground: nil
            )
        } catch EngineDriverError.cancelled {
            return nil
        } catch is CancellationError {
            return nil
        }
        guard !isShutdown, !Task.isCancelled else { return nil }
        return try await dispatcher.dispatchScheduledTurn(
            input: route.0, fallbackChain: route.1, authorization: authorization, claim: claim
        )
    }

    private func preparedRoute(
        input: TurnInput, origin: NativeTurnOrigin, transcriptOwner: NativeTranscriptOwner,
        foreground: NativeForegroundChatActivity?
    ) async throws -> (TurnInput, [any EngineDriver]) {
        guard !isShutdown else { throw EngineDriverError.cancelled(threadId: input.threadId) }
        let preparedInput: TurnInput
        if origin.userMessageId != nil, transcriptOwner == .dispatcher {
            preparedInput = input
        } else if let turnTools {
            preparedInput = try input.withToolPreparation(await turnTools.prepare(botId: input.botId))
        } else {
            preparedInput = try input.withToolPreparation(input.toolPreparation)
        }
        // Shared-room prompts may contain other members' messages.  Only a
        // chain registered for this speaker may receive that room context.
        let chainIds = botFallbackChains[input.botId] ?? (transcriptOwner == .room ? [] : driversById.keys.sorted())
        guard !isShutdown else { throw EngineDriverError.cancelled(threadId: input.threadId) }
        let chain: [any EngineDriver]
        if let backup = preparedInput.macBackup {
            // Do not install a bot-wide fallback. A Room, phone, queued
            // message or subsequent send must never inherit this choice.
            guard case .macWindow = origin, foreground != nil, transcriptOwner == .dispatcher,
                  backup.matches(preparedInput), botFallbackChains[input.botId] == ["codex"],
                  let driver = driversById["codex"], driver.engineId == "codex" else {
                throw NativeDesktopBotManagementError.invalidModelSelection
            }
            chain = [driver, driver]
        } else {
            chain = chainIds.compactMap { driversById[$0] }
        }
        guard !chain.isEmpty else {
            throw EngineDriverError.noEnginesConfigured(botId: input.botId)
        }
        return (preparedInput, chain)
    }

    public func isTurnActive(threadId: String) async -> Bool { await dispatcher.isTurnActive(threadId: threadId) }
    public func isBotActive(botId: String) async -> Bool { await dispatcher.isBotActive(botId: botId) }
    func isNativeMacQueueBotBusy(botId: String) async -> Bool {
        await dispatcher.isNativeMacQueueBotBusy(botId: botId)
    }

    func waitForNativeMacQueueIdle(botId: String) async {
        await dispatcher.waitForNativeMacQueueIdle(botId: botId)
    }

    public func hasActiveRoomTurn(botId: String) async -> Bool { await dispatcher.hasRoomTurn(botId: botId) }

    /// How many turns are in flight right now.  Read-only composition glue
    /// for the Mac app's graceful-stop drain counters.
    public func activeTurnCount() async -> Int { await dispatcher.activeTurnCount() }

    public func cancelTurn(threadId: String) async {
        await dispatcher.cancelTurn(threadId: threadId)
    }

    func cancelTurn(threadId: String, userMessageId: String) async {
        await dispatcher.cancelTurn(threadId: threadId, userMessageId: userMessageId)
    }

    public func shutdownAndDrain() async throws {
        isShutdown = true
        try await dispatcher.shutdownAndDrain()
    }
}
