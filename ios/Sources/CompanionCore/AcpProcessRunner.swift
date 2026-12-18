import Foundation

/// Supported ACP (Agent Client Protocol) CLI harness profiles.
public enum AcpHarnessKind: String, Equatable, Sendable, Codable, CaseIterable {
    case grok = "grok"
    case mcode = "mcode"
    case muse = "muse"
    case cursor = "cursor"
    case gemini = "gemini"
    case dsh = "dsh"
    case opencode = "opencode"

    public var defaultExecutable: String {
        switch self {
        case .grok: return "grok"
        case .mcode: return "mcode"
        case .muse: return "muse-code-acp"
        case .cursor: return "cursor-agent"
        case .gemini: return "gemini"
        case .dsh: return "dsh"
        case .opencode: return "opencode"
        }
    }

    /// Display name used when a model selection is refused.
    public var modelSelectionDisplayName: String? {
        switch self {
        case .cursor: return "Cursor"
        case .gemini: return "Gemini"
        case .dsh: return "DSH"
        case .opencode: return "Opencode"
        case .grok, .mcode, .muse: return nil
        }
    }

    /// Builds the verified CLI arguments to enter ACP stdio mode for each engine family.
    public func buildSpawnArguments(input: TurnInput) -> [String] {
        switch self {
        case .grok:
            let permissionMode = input.configOptions["permissionMode"] ?? "default"
            var args = ["--permission-mode", permissionMode, "agent"]
            if let modelId = input.modelId, !modelId.isEmpty {
                args.append(contentsOf: ["-m", modelId])
            }
            if let effort = input.configOptions["effort"], !effort.isEmpty {
                args.append(contentsOf: ["--reasoning-effort", effort])
            }
            args.append("stdio")
            return args
        case .mcode:
            return ["acp"]
        case .muse:
            return []
        case .cursor:
            // The matrix row's own base arguments (`EngineMatrixRegistry`
            // `.cursor`, `cursor-agent acp`).  A requested model rides the
            // session's advertised config options through the generic
            // `session/set_config_option` path, never argv, because the row
            // names no argv model flag.
            return ["acp"]
        case .gemini:
            // `gemini --experimental-acp` enters ACP stdio mode.  The model
            // rides the session's advertised config options through the
            // generic `session/set_config_option` path.
            return ["--experimental-acp"]
        case .dsh:
            // `dsh --profile acp` enters ACP stdio mode.  The model
            // rides the session's advertised config options through the
            // generic `session/set_config_option` path.
            return ["--profile", "acp"]
        case .opencode:
            // `opencode acp` enters ACP stdio mode.  The model
            // rides the session's advertised config options through the
            // generic `session/set_config_option` path.
            return ["acp"]
        }
    }
}

/// Decision returned by an optional permission approval callback for ACP `session/request_permission`.
public enum AcpPermissionDecision: Equatable, Sendable {
    case allow
    case reject
    case cancel
}

/// Outcome of matching a requested MiniMax Code picker model against the options a session advertised.
public enum McodeModelSelection: Equatable, Sendable {
    /// The session advertises no `model` config option: the switch is skipped and the session keeps its own default.
    case unsupported
    /// The advertised wire value for the requested model, sent back verbatim.
    case wireValue(String)
}

/// Outcome of matching a Muse picker model against the adapter's advertised `model` config option.
public enum MuseModelSelection: Equatable, Sendable {
    /// Muse keeps the account's startup model when no explicit selection was supplied.
    case keepDefault
    /// The adapter's provider/profile-qualified option value, sent back verbatim.
    case wireValue(String)
}

/// Outcome of matching a requested model against the `model` config option an ACP session advertised.
public enum AcpModelSelection: Equatable, Sendable {
    /// The session advertises no `model` config option, or an empty option
    /// list that can neither confirm nor deny the request:  the switch is
    /// skipped and the session keeps the CLI's own default model.
    case unsupported
    /// The session is already on the requested model (advertised as its
    /// `currentValue`):  no switch is needed.
    case alreadySelected
    /// The advertised wire value for the requested model, sent back verbatim.
    case wireValue(String)
}

/// Compatibility name retained for callers of the original Cursor resolver.
public typealias CursorModelSelection = AcpModelSelection

/// One decoded MiniMax Code model selection, from an ACP wire value of the shape
/// `m:<providerId>:<modelId>:u` (no variant) or `m:<providerId>:<modelId>:v[:<variant>]`.
public struct McodeModelWireValue: Equatable, Sendable {
    public let providerId: String
    public let modelId: String
    public let variant: String?

    public init(providerId: String, modelId: String, variant: String? = nil) {
        self.providerId = providerId
        self.modelId = modelId
        self.variant = variant
    }

    /// The picker id this selection corresponds to: the model id with the variant folded in
    /// (`MiniMax-M2.7-highspeed`).
    public var pickerId: String {
        guard let variant, !variant.isEmpty else { return modelId }
        return "\(modelId)-\(variant)"
    }

    /// Decodes an mcode model wire value.  The CLI advertises the no-variant selection as a bare
    /// `v:` with an EMPTY variant (`m:minimax:MiniMax-M3:v:`), so both spellings mean "no variant".
    public static func parse(_ raw: String) -> McodeModelWireValue? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 || parts.count == 5, parts[0] == "m" else { return nil }
        let providerId = percentDecoded(parts[1])
        let modelId = percentDecoded(parts[2])
        guard !providerId.isEmpty, !modelId.isEmpty else { return nil }

        switch parts[3] {
        case "u":
            guard parts.count == 4 else { return nil }
            return McodeModelWireValue(providerId: providerId, modelId: modelId, variant: nil)
        case "v":
            let variant = parts.count == 5 ? percentDecoded(parts[4]) : ""
            return McodeModelWireValue(
                providerId: providerId,
                modelId: modelId,
                variant: variant.isEmpty ? nil : variant
            )
        default:
            return nil
        }
    }

    /// Percent-decodes a wire component the way `decodeURIComponent` does: a `%XX` run is one UTF-8
    /// byte, every other character passes through unchanged.
    private static func percentDecoded(_ value: String) -> String {
        guard value.contains("%") else { return value }
        var bytes: [UInt8] = []
        var index = value.startIndex
        while index < value.endIndex {
            let char = value[index]
            if char == "%" {
                let hexStart = value.index(after: index)
                if hexStart < value.endIndex,
                   let hexEnd = value.index(hexStart, offsetBy: 2, limitedBy: value.endIndex),
                   let byte = UInt8(value[hexStart..<hexEnd], radix: 16) {
                    bytes.append(byte)
                    index = hexEnd
                    continue
                }
            }
            bytes.append(contentsOf: Array(String(char).utf8))
            index = value.index(after: index)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Grok ACP auth preference matching the deployed integration; the CLI owns
/// credentials and the runner selects only an advertised method id.
public enum GrokAcpAuthMethod {
    public static let preferenceOrder = ["cached_token", "grok.com"]

    public static func select(advertised: [[String: Any]]) -> String? {
        let ids = Set(advertised.compactMap { $0["id"] as? String })
        return preferenceOrder.first(where: ids.contains)
    }
}

/// Bounded RPC and turn deadlines for `AcpProcessRunner` (`BF-2771`).
///
/// Without explicit deadlines, an ACP subprocess that never answers `initialize`,
/// `session/new`, `session/load`, `session/set_config_option`, or `session/prompt`
/// suspends the Swift task forever and stalls live turns or replay suites.
public struct AcpRpcDeadlines: Equatable, Sendable {
    /// Maximum wait for the initial `initialize` JSON-RPC handshake (matches `INIT_TIMEOUT` = 60 s).
    public let initializeSeconds: TimeInterval
    /// Maximum wait for each post-init handshake RPC (`authenticate`, `session/new`,
    /// `session/load`, `session/set_model`, `session/set_config_option`).
    public let sessionHandshakeSeconds: TimeInterval
    /// Renewable idle silence bound during `session/prompt`.  Any inbound JSON-RPC frame
    /// refreshes this timer, and waiting on a user permission callback pauses it.
    public let promptIdleSeconds: TimeInterval
    /// Hard wall-clock ceiling for `session/prompt` (matches `MAX_PROMPT_TIMEOUT_MS` = 20 min).
    public let promptWallSeconds: TimeInterval

    public init(
        initializeSeconds: TimeInterval = 60,
        sessionHandshakeSeconds: TimeInterval = 60,
        promptIdleSeconds: TimeInterval = 300,
        promptWallSeconds: TimeInterval = 1200
    ) {
        self.initializeSeconds = max(0.01, initializeSeconds)
        self.sessionHandshakeSeconds = max(0.01, sessionHandshakeSeconds)
        self.promptIdleSeconds = max(0.01, promptIdleSeconds)
        self.promptWallSeconds = max(0.01, promptWallSeconds)
    }

    /// Production defaults aligned with `server/drivers/acp/core.ts`.
    public static let `default` = AcpRpcDeadlines()

    /// Tighter defaults for deterministic in-memory replay fixtures (`EngineReplayHarness`),
    /// so a silent or broken fixture fails in seconds instead of hanging a test suite.
    public static let replay = AcpRpcDeadlines(
        initializeSeconds: 15,
        sessionHandshakeSeconds: 15,
        promptIdleSeconds: 15,
        promptWallSeconds: 30
    )
}

/// Pure-Swift JSON-RPC 2.0 ACP runner for Grok, MiniMax Code, Muse, Cursor, Gemini CLI, DSH, and Opencode; it enforces session replay gates, config-option round trips, bounded RPC deadlines, and fail-closed permission handling.
public actor AcpProcessRunner: EngineQuietActivityReporting {
    public typealias PermissionHandler = @Sendable (
        _ requestId: String,
        _ tool: String,
        _ description: String
    ) async -> AcpPermissionDecision

    public nonisolated let harnessKind: AcpHarnessKind
    public nonisolated let engineId: String
    public nonisolated let executable: String
    private let launcher: any EngineProcessLauncher
    private let permissionHandler: PermissionHandler?
    private let ownFileReadPolicy: NativeOwnFileReadPolicy?
    private let activitySampler: any NativeEngineActivitySampling
    private let quietClock: any NativeEngineQuietClock
    private let launchPlanResolver: (any EngineLaunchPlanResolving)?
    private let deadlines: AcpRpcDeadlines
    /// The plan this runner resolved once, kept for the turns that follow.
    private var resolvedLaunchPlan: EngineLaunchPlan?
    private var quietEvidenceByThread: [String: NativeEngineQuietEvidence] = [:]
    private var activeSessions: [String: EngineProcessSession] = [:]
    /// Threads whose turn is launching.  A turn claims its thread before its
    /// first suspension point, so two turns for one thread cannot both pass
    /// the "already active" guard.
    private var reservedThreads: Set<String> = []
    private var activeSessionIds: [String: String] = [:]
    /// Identifies the turn that owns each registered session, so a turn that is winding down cannot
    /// clear a newer turn's session for the same thread.
    private var activeSessionTokens: [String: UUID] = [:]
    private var activeApprovalGates: [String: NativeApprovalAuthorization] = [:]

    public init(
        harnessKind: AcpHarnessKind,
        engineId: String? = nil,
        executable: String? = nil,
        launcher: any EngineProcessLauncher = ProcessSupervisorActor(),
        permissionHandler: PermissionHandler? = nil,
        ownFileReadPolicy: NativeOwnFileReadPolicy? = nil,
        activitySampler: any NativeEngineActivitySampling = NativeMacEngineActivitySampler(),
        quietClock: any NativeEngineQuietClock = NativeMonotonicQuietClock(),
        launchPlanResolver: (any EngineLaunchPlanResolving)? = nil,
        deadlines: AcpRpcDeadlines = .default
    ) {
        self.harnessKind = harnessKind
        self.engineId = engineId ?? harnessKind.rawValue
        self.executable = executable ?? harnessKind.defaultExecutable
        self.launcher = launcher
        self.permissionHandler = permissionHandler
        self.ownFileReadPolicy = ownFileReadPolicy
        self.activitySampler = activitySampler
        self.quietClock = quietClock
        self.launchPlanResolver = launchPlanResolver
        self.deadlines = deadlines
    }

    public static func buildSpawnSpec(
        harnessKind: AcpHarnessKind,
        executable: String? = nil,
        launchPlan: EngineLaunchPlan? = nil,
        input: TurnInput
    ) -> EngineSpawnSpec {
        var env = input.environment
        if harnessKind == .grok {
            // Grok CLI uses subscription auth; remove ambient XAI_API_KEY so billing never flips to pay-as-you-go.
            env.removeValue(forKey: "XAI_API_KEY")
        }
        for (key, value) in launchPlan?.environment ?? [:] {
            env[key] = value
        }
        return EngineSpawnSpec(
            executable: launchPlan?.executable ?? executable ?? harnessKind.defaultExecutable,
            arguments: launchPlan?.arguments ?? harnessKind.buildSpawnArguments(input: input),
            workingDirectory: input.workingDirectory,
            environment: env,
            unsetEnvironmentKeys: harnessKind == .grok ? ["XAI_API_KEY"] : []
        )
    }

    /// The plan this runner launches under, resolved once and kept.
    ///
    /// A surface that answers under more than one program is picked on the
    /// host, not in the matrix row, so the plan is resolved from the turn's
    /// own environment and then reused by the turns that follow.
    private func resolveLaunchPlan(input: TurnInput) async -> EngineLaunchPlan? {
        guard let launchPlanResolver else { return nil }
        if let resolvedLaunchPlan { return resolvedLaunchPlan }
        let plan = await launchPlanResolver.launchPlan(engineId: engineId, environment: input.environment)
        if let plan { resolvedLaunchPlan = plan }
        return plan
    }

    public func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        guard activeSessions[input.threadId] == nil, !reservedThreads.contains(input.threadId) else {
            throw EngineDriverError.turnAlreadyActive(threadId: input.threadId)
        }

        let acpServers = try input.toolPreparation?.acpServers(forBot: input.botId) ?? []
        // The thread is claimed before the first suspension point, so two
        // turns for one thread cannot both pass the guard and launch two
        // engines:  the second one would overwrite the first turn's session
        // and orphan its process.
        reservedThreads.insert(input.threadId)
        let launchPlan = await resolveLaunchPlan(input: input)
        let spec = Self.buildSpawnSpec(
            harnessKind: harnessKind,
            executable: executable,
            launchPlan: launchPlan,
            input: input
        )
        let approvalTurn = harnessKind == .muse ? nil : NativeInteractiveApprovalBroker.providerTurn.flatMap {
            $0.matches(input) ? $0 : nil
        }
        let session: EngineProcessSession
        do {
            try Task.checkCancellation()
            session = try await NativeCodexQuestionWrite.$requiresNonblockingStdin.withValue(approvalTurn != nil) {
                try await launcher.launchTurn(
                    spec: spec,
                    threadId: input.threadId,
                    engineId: engineId,
                    botId: input.botId
                )
            }
        } catch {
            reservedThreads.remove(input.threadId)
            throw error
        }
        if Task.isCancelled {
            await session.cancelAndWaitForExit()
            reservedThreads.remove(input.threadId)
            throw CancellationError()
        }
        let sessionToken = UUID()
        activeSessions[input.threadId] = session
        activeSessionTokens[input.threadId] = sessionToken
        reservedThreads.remove(input.threadId)
        let quietEvidence = NativeEngineQuietEvidence()
        quietEvidenceByThread[input.threadId] = quietEvidence
        let quietClock = self.quietClock

        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        let threadId = input.threadId
        let kind = harnessKind
        let turnEngineId = engineId
        let turnDeadlines = deadlines
        let permHandler = permissionHandler
        let approvalGate = approvalTurn.map { _ in NativeApprovalAuthorization() }
        activeApprovalGates[threadId] = approvalGate
        let ownFilePolicy = ownFileReadPolicy
        let turnBotId = input.botId
        let turnCwd = input.workingDirectory ?? "/"

        Task { [weak self] in
            let stderrTask = Task {
                for await chunk in session.stderrChunks {
                    await quietEvidence.appendStderr(chunk, at: quietClock.now())
                }
            }
            let coordinator = AcpRpcSessionCoordinator(
                session: session,
                harnessKind: kind,
                engineId: turnEngineId,
                deadlines: turnDeadlines,
                continuation: continuation,
                permissionHandler: permHandler,
                approvalTurn: approvalTurn,
                approvalGate: approvalGate,
                ownFileReadPolicy: ownFilePolicy,
                botId: turnBotId,
                workingDirectory: turnCwd
            )

            let readerTask = Task {
                for await line in session.stdoutLines {
                    await coordinator.handleInboundLine(line)
                }
                await coordinator.handleStdoutEOF()
            }

            var turnFailed = false
            do {
                // 1. Handshake: initialize
                let initializeReply = try await coordinator.sendRequest(
                    method: "initialize",
                    params: [
                        "protocolVersion": 1,
                        "clientCapabilities": [
                            "fs": [
                                "readTextFile": false,
                                "writeTextFile": false
                            ]
                        ]
                    ],
                    timeoutSeconds: turnDeadlines.initializeSeconds
                )

                if kind == .grok, let advertisedAuthMethods = initializeReply["authMethods"] {
                    guard let authMethods = advertisedAuthMethods as? [[String: Any]] else {
                        throw EngineDriverError.protocolError(
                            code: "unsupported_auth_method",
                            message: "Grok ACP returned malformed authentication methods"
                        )
                    }
                    if !authMethods.isEmpty {
                        guard let methodId = GrokAcpAuthMethod.select(advertised: authMethods) else {
                            throw EngineDriverError.protocolError(
                                code: "unsupported_auth_method",
                                message: "Grok ACP advertised no supported authentication method"
                            )
                        }
                        // Auth is CLI-managed; select an advertised id without synthesizing credentials or starting login flows.
                        _ = try await coordinator.sendRequest(
                            method: "authenticate",
                            params: ["methodId": methodId],
                            timeoutSeconds: turnDeadlines.sessionHandshakeSeconds
                        )
                    }
                }

                let cwd = input.workingDirectory ?? "/tmp"
                let sessionId: String
                var sessionReply: [String: Any] = [:]

                // 2. Establish or resume session (`session/load` vs `session/new`).
                // While `session/load` is in flight, `coordinator.promptSent` is false, so all
                // replayed `session/update` notifications are dropped by the Double Replay Gate.
                if let resumeId = input.resumeSessionId, !resumeId.isEmpty {
                    sessionReply = try await coordinator.sendRequest(
                        method: "session/load",
                        params: [
                            "sessionId": resumeId,
                            "cwd": cwd,
                            "mcpServers": acpServers
                        ],
                        timeoutSeconds: turnDeadlines.sessionHandshakeSeconds
                    )
                    sessionId = (sessionReply["sessionId"] as? String) ?? resumeId
                } else {
                    sessionReply = try await coordinator.sendRequest(
                        method: "session/new",
                        params: [
                            "cwd": cwd,
                            "mcpServers": acpServers
                        ],
                        timeoutSeconds: turnDeadlines.sessionHandshakeSeconds
                    )
                    guard let createdId = sessionReply["sessionId"] as? String, !createdId.isEmpty else {
                        throw EngineDriverError.protocolError(code: "missing_session_id", message: "session/new returned no sessionId")
                    }
                    sessionId = createdId
                }

                if !session.isRoomProcess {
                    await self?.recordSessionId(threadId: threadId, sessionId: sessionId)
                }
                continuation.yield(.sessionStarted(sessionId: sessionId))

                // 3. Apply model & session config options (`session/set_config_option`).
                // MiniMax mcode uses `session/set_config_option` for both `model` and `thinkingEffort`
                // and confirms the applied value in the response's `configOptions` array.
                if kind == .mcode, let modelId = input.modelId, !modelId.isEmpty {
                    switch try Self.resolveMcodeModelSelection(requestedModel: modelId, sessionReply: sessionReply) {
                    case .unsupported:
                        // The session advertises no `model` option, so it keeps its own default.
                        break
                    case .wireValue(let wireValue):
                        try await coordinator.applyConfigOption(
                            sessionId: sessionId,
                            configId: "model",
                            requestedValue: wireValue
                        )
                    }
                }

                if kind == .muse {
                    let requestedConfigModel = input.configOptions["model"]
                    switch try Self.resolveMuseModelSelection(
                        requestedModel: input.modelId,
                        requestedConfigModel: requestedConfigModel,
                        sessionReply: sessionReply
                    ) {
                    case .keepDefault:
                        break
                    case .wireValue(let wireValue):
                        try await coordinator.applyConfigOption(
                            sessionId: sessionId,
                            configId: "model",
                            requestedValue: wireValue
                        )
                    }
                }

                if let engineName = kind.modelSelectionDisplayName,
                   let modelId = input.modelId, !modelId.isEmpty {
                    switch try Self.resolveAcpModelSelection(
                        requestedModel: modelId,
                        engineName: engineName,
                        sessionReply: sessionReply
                    ) {
                    case .unsupported, .alreadySelected:
                        // No option list to check, or the session is already
                        // on the requested model:  the switch is skipped.
                        break
                    case .wireValue(let wireValue):
                        try await coordinator.applyConfigOption(
                            sessionId: sessionId,
                            configId: "model",
                            requestedValue: wireValue
                        )
                    }
                }

                if kind == .grok, let modelId = input.modelId, !modelId.isEmpty {
                    let models = sessionReply["models"] as? [String: Any]
                    let currentModelId = models?["currentModelId"] as? String
                    let availableModels = models?["availableModels"] as? [[String: Any]]
                    if currentModelId != modelId, let availableModels, !availableModels.isEmpty {
                        let advertisedIds = Set(availableModels.compactMap { $0["modelId"] as? String })
                        guard advertisedIds.contains(modelId) else {
                            throw EngineDriverError.protocolError(
                                code: "unknown_model",
                                message: "Grok ACP does not advertise the selected model \(modelId)"
                            )
                        }
                        _ = try await coordinator.sendRequest(
                            method: "session/set_model",
                            params: ["sessionId": sessionId, "modelId": modelId],
                            timeoutSeconds: turnDeadlines.sessionHandshakeSeconds
                        )
                    }
                }

                // Apply any explicit `configOptions` passed on `TurnInput` (sorted by key for determinism).
                for key in input.configOptions.keys.sorted() {
                    if key == "permissionMode" || (kind == .grok && key == "effort") || (kind == .muse && key == "model") {
                        continue
                    }
                    if let val = input.configOptions[key] {
                        try await coordinator.applyConfigOption(
                            sessionId: sessionId,
                            configId: key,
                            requestedValue: val
                        )
                    }
                }

                // 3b. The posture the launch plan needs.
                //
                // The posture is mandatory:  a surface that will not take it
                // must not run the turn under its own default, because that
                // default can be "allow all".  The round-trip answer is the
                // check, so an advertisement that cannot be read cannot
                // refuse the turn either:  the surface's own answer decides.
                if let launchPlan {
                    for (configId, requestedValue) in launchPlan.sessionConfigOptions.sorted(by: { $0.key < $1.key }) {
                        if let advertised = Self.advertisedConfigValues(configId: configId, sessionReply: sessionReply),
                           !advertised.contains(requestedValue) {
                            throw EngineDriverError.protocolError(
                                code: "config_mismatch",
                                message: "\(kind.rawValue) cannot be put on the '\(configId)' value this launch needs"
                            )
                        }
                        try await coordinator.applyRequiredConfigOption(
                            sessionId: sessionId,
                            configId: configId,
                            requestedValue: requestedValue
                        )
                    }
                }

                // 4. Open Gate 1 (`promptSent = true`) immediately before sending `session/prompt`.
                await coordinator.markPromptSent(sessionId: sessionId)

                let promptResult = try await coordinator.sendRequest(
                    method: "session/prompt",
                    params: [
                        "sessionId": sessionId,
                        "prompt": [
                            [
                                "type": "text",
                                "text": input.prompt
                            ]
                        ]
                    ],
                    timeoutSeconds: turnDeadlines.promptWallSeconds,
                    idleTimeoutSeconds: turnDeadlines.promptIdleSeconds
                )

                await coordinator.completeWithPromptResult(promptResult)
            } catch let error as EngineDriverError {
                turnFailed = true
                // The turn is over: release the thread before the terminal event, so a consumer that
                // retries the moment it sees the failure is not told a turn is still active.
                await self?.clearSession(threadId: threadId, token: sessionToken)
                switch error {
                case .protocolError(let code, let message):
                    await coordinator.emitTerminalError(code: code, message: message)
                case .cancelled:
                    await coordinator.emitTerminalError(code: "cancelled", message: "ACP turn was cancelled")
                case .stallTimedOut(_, let seconds):
                    await coordinator.emitTerminalError(
                        code: "stall_timeout",
                        message: "ACP engine '\(turnEngineId)' stalled for more than \(seconds)s"
                    )
                default:
                    await coordinator.emitTerminalError(code: "acp_error", message: error.localizedDescription)
                }
            } catch {
                turnFailed = true
                await self?.clearSession(threadId: threadId, token: sessionToken)
                await coordinator.emitTerminalError(code: "acp_error", message: error.localizedDescription)
            }

            await coordinator.cancelAllTimers()
            await session.closeStdin()
            if turnFailed {
                // Actively cancel a failed/timed-out subprocess before waiting for exit so a hung
                // CLI that ignores stdin EOF cannot block stream teardown forever.
                await session.cancel()
            }
            readerTask.cancel()
            stderrTask.cancel()
            _ = await session.waitForExit()
            // Release the thread before the stream ends so a consumer that retries the moment the stream
            // closes is not told a turn is still active.
            await self?.clearSession(threadId: threadId, token: sessionToken)
            continuation.finish()
        }

        return stream
    }

    public func cancelTurn(threadId: String) async {
        guard let session = activeSessions.removeValue(forKey: threadId) else { return }
        activeApprovalGates.removeValue(forKey: threadId)?.invalidate()
        activeSessionTokens.removeValue(forKey: threadId)
        quietEvidenceByThread.removeValue(forKey: threadId)
        let sessionId = activeSessionIds.removeValue(forKey: threadId)
        if session.isRoomProcess {
            // An advisory frame must never hold up the hard stop on a full pipe.
            await session.cancelAndWaitForExit()
            return
        }
        if let sessionId {
            let cancelFrame: [String: Any] = [
                "jsonrpc": "2.0",
                "method": "session/cancel",
                "params": ["sessionId": sessionId]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: cancelFrame, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                try? await session.writeStdinLine(json)
            }
        }
        await session.cancel()
    }

    public func quietActivity(threadId: String) async -> NativeEngineQuietActivity {
        // The local name says which token it is:  the session's, not a
        // credential.
        guard let session = activeSessions[threadId], let sessionToken = activeSessionTokens[threadId],
              let evidence = quietEvidenceByThread[threadId] else { return .unknown }
        let sample = await activitySampler.sample(rootPID: session.pid)
        guard activeSessionTokens[threadId] == sessionToken else { return .unknown }
        return await evidence.activity(process: sample)
    }

    private func recordSessionId(threadId: String, sessionId: String) {
        activeSessionIds[threadId] = sessionId
    }

    private func clearSession(threadId: String, token: UUID) {
        // Only the turn that registered the session may clear it: a cancelled turn winds down after the
        // cancel, and by then a newer turn may already own the thread.
        guard activeSessionTokens[threadId] == token else { return }
        activeApprovalGates.removeValue(forKey: threadId)?.invalidate()
        activeSessions.removeValue(forKey: threadId)
        activeSessionIds.removeValue(forKey: threadId)
        activeSessionTokens.removeValue(forKey: threadId)
        quietEvidenceByThread.removeValue(forKey: threadId)
    }

    /// Resolves a requested MiniMax Code picker model id against the `configOptions` the session
    /// advertised in `session/new` or `session/load`.
    ///
    /// mcode's wire value embeds the owner's own login/BYOK provider (`m:<providerId>:<modelId>:v[:<variant>]`),
    /// so a value is never constructed here: the picker id is matched against the options the session
    /// advertises and the advertised value goes back verbatim.  A session that advertises no `model`
    /// option keeps its own default and the switch is skipped; a session that advertises one but not the
    /// requested model fails the turn.
    public static func resolveMcodeModelSelection(
        requestedModel: String,
        sessionReply: [String: Any]
    ) throws -> McodeModelSelection {
        guard let configOptions = sessionReply["configOptions"] as? [[String: Any]],
              let modelOption = configOptions.first(where: { ($0["id"] as? String) == "model" }),
              let options = modelOption["options"] as? [[String: Any]] else {
            return .unsupported
        }

        let wanted = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for option in options {
            guard let raw = option["value"] as? String,
                  let decoded = McodeModelWireValue.parse(raw),
                  decoded.pickerId.lowercased() == wanted else {
                continue
            }
            return .wireValue(raw)
        }

        let names = options
            .map { ($0["name"] as? String) ?? ($0["value"] as? String) ?? "?" }
            .joined(separator: ", ")
        throw EngineDriverError.protocolError(
            code: "unknown_model",
            message: "MiniMax Code does not offer \(requestedModel) for this login - available: \(names.isEmpty ? "none" : names)"
        )
    }

    /// Resolves a requested model against an ACP session's advertised `model` config option.
    public static func resolveAcpModelSelection(
        requestedModel: String,
        engineName: String,
        sessionReply: [String: Any]
    ) throws -> AcpModelSelection {
        guard let configOptions = sessionReply["configOptions"] as? [[String: Any]],
              let modelOption = configOptions.first(where: { ($0["id"] as? String) == "model" }) else {
            return .unsupported
        }

        let wanted = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let current = modelOption["currentValue"] as? String, !current.isEmpty,
           current.lowercased() == wanted {
            return .alreadySelected
        }

        let options = modelOption["options"] as? [[String: Any]] ?? []
        guard !options.isEmpty else {
            return .unsupported
        }

        var matches: [String] = []
        for option in options {
            let wireValue = option["value"] as? String
            let candidates = [
                wireValue,
                option["name"] as? String,
                wireValue.flatMap(Self.prefixedModelId),
            ].compactMap { $0?.lowercased() }
            guard candidates.contains(wanted) else { continue }
            guard let wireValue, !wireValue.isEmpty else {
                throw EngineDriverError.protocolError(
                    code: "unknown_model",
                    message: "\(engineName) advertised the selected model \(requestedModel) without a value"
                )
            }
            matches.append(wireValue)
        }

        guard !matches.isEmpty else {
            let names = options
                .map { ($0["name"] as? String) ?? ($0["value"] as? String) ?? "?" }
                .joined(separator: ", ")
            throw EngineDriverError.protocolError(
                code: "unknown_model",
                message: "\(engineName) does not offer \(requestedModel) for this login - available: \(names.isEmpty ? "none" : names)"
            )
        }

        let distinct = Set(matches)
        guard distinct.count == 1, let selected = distinct.first else {
            let names = options
                .map { ($0["name"] as? String) ?? ($0["value"] as? String) ?? "?" }
                .joined(separator: ", ")
            throw EngineDriverError.protocolError(
                code: "unknown_model",
                message: "\(engineName) offers \(requestedModel) more than once for this login - available: \(names.isEmpty ? "none" : names)"
            )
        }
        return .wireValue(selected)
    }

    /// Cursor-specific compatibility wrapper for the shared ACP model resolver.
    public static func resolveCursorModelSelection(
        requestedModel: String,
        sessionReply: [String: Any]
    ) throws -> CursorModelSelection {
        try resolveAcpModelSelection(requestedModel: requestedModel, engineName: "Cursor", sessionReply: sessionReply)
    }

    /// The model-id segment of a prefixed ACP wire value
    /// (`m:<providerId>:<modelId>:…`), or nil when the value carries no such
    /// prefix.  Only the documented shape is read:  four or five segments
    /// under the `m` prefix, which is the shape the shared mcode wire
    /// decoder accepts.  A value in any other colon-delimited shape
    /// (`openai:gpt-5:high`, say) carries a tier or a variant in that
    /// position, not a model id, so it is left alone.
    private static func prefixedModelId(_ wireValue: String) -> String? {
        McodeModelWireValue.parse(wireValue)?.modelId
    }

    /// The values a session advertises for one config option, or nil when
    /// the session advertises no such option or its values cannot be read.
    ///
    /// A malformed advertisement is "not advertised" and not "advertised
    /// under other values":  the two are different answers, and a caller
    /// that treats a malformed advertisement as a mismatch turns a surface
    /// that cannot describe itself into a refused turn.
    public static func advertisedConfigValues(configId: String, sessionReply: [String: Any]) -> [String]? {
        let configOptions = sessionReply["configOptions"] as? [[String: Any]] ?? []
        guard let option = configOptions.first(where: { ($0["id"] as? String) == configId }) else { return nil }
        let options = option["options"] as? [[String: Any]] ?? []
        let values = options.compactMap { $0["value"] as? String }
        return values.isEmpty ? nil : values
    }

    /// Resolves a Muse picker id against the adapter's advertised `model` config option.
    ///
    /// Muse's ACP adapter exposes provider-qualified values as
    /// `muse-model:<encodeURIComponent(JSON([providerId, profileId|null, modelId]))>`.  The native client must send that value back unchanged; it must never synthesize an
    /// adapter value or send an unadvertised model id.  Named profiles are rejected by the
    /// adapter itself on supported hosts, so only profile-free catalog entries are selectable.
    /// A nil selection or the matrix's `muse-default` sentinel leaves the account startup model
    /// unchanged when no config-only model was supplied.  If both model inputs are supplied, the
    /// config-only value must resolve to the same advertised option as the selected model.
    public static func resolveMuseModelSelection(
        requestedModel: String?,
        requestedConfigModel: String? = nil,
        sessionReply: [String: Any]
    ) throws -> MuseModelSelection {
        let trimmedModel = requestedModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedModel = trimmedModel.flatMap { $0.isEmpty || $0 == "muse-default" ? nil : $0 }
        let configOptions = sessionReply["configOptions"] as? [[String: Any]] ?? []
        let modelOption = configOptions.first(where: { ($0["id"] as? String) == "model" })
        let options = modelOption?["options"] as? [[String: Any]] ?? []
        let explicitConfigModel = requestedConfigModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let configModel = explicitConfigModel.flatMap { $0.isEmpty ? nil : $0 }
        let selectionModel = requestedModel ?? (configModel == "muse-default" ? nil : configModel)

        guard let selectionModel else {
            return .keepDefault
        }

        let exactWireRequest = selectionModel.hasPrefix("muse-model:")
            ? MuseModelWireValue.parse(selectionModel)
            : nil
        let matches = options.compactMap { option -> (String, MuseModelWireValue)? in
            guard let raw = option["value"] as? String else { return nil }
            let decoded = MuseModelWireValue.parse(raw)
                ?? (raw.hasPrefix("muse-model:") ? nil : MuseModelWireValue(providerId: "", profileId: nil, modelId: raw))
            guard let decoded else { return nil }
            if let exactWireRequest {
                return decoded == exactWireRequest ? (raw, decoded) : nil
            }
            if selectionModel == raw || selectionModel == decoded.modelId {
                return (raw, decoded)
            }
            return nil
        }

        guard matches.count == 1, let (wireValue, decoded) = matches.first,
              decoded.profileId == nil else {
            throw EngineDriverError.protocolError(
                code: "unknown_model",
                message: "Muse does not advertise one unambiguous selectable option for this model"
            )
        }
        if requestedModel != nil, configModel == "muse-default" {
            throw EngineDriverError.protocolError(
                code: "model_config_mismatch",
                message: "Muse model config conflicts with the selected model"
            )
        }
        if let requestedModel, let configModel, configModel != wireValue {
            let configMatches = options.compactMap { option -> String? in
                guard let raw = option["value"] as? String else { return nil }
                if raw == configModel { return raw }
                return MuseModelWireValue.parse(raw)?.modelId == configModel ? raw : nil
            }
            guard configMatches.count == 1, configMatches[0] == wireValue else {
                throw EngineDriverError.protocolError(
                    code: "model_config_mismatch",
                    message: "Muse model config conflicts with the selected model"
                )
            }
        }
        return .wireValue(wireValue)
    }
}

/// Decoded Muse adapter model value.  The adapter's value is opaque at the ACP boundary,
/// but its documented URI payload lets the client match the selected model without inventing IDs.
public struct MuseModelWireValue: Equatable, Sendable {
    public let providerId: String
    public let profileId: String?
    public let modelId: String

    public static func parse(_ raw: String) -> MuseModelWireValue? {
        guard raw.hasPrefix("muse-model:"),
              let payload = String(raw.dropFirst("muse-model:".count)).removingPercentEncoding,
              let data = payload.data(using: .utf8),
              let values = try? JSONSerialization.jsonObject(with: data) as? [Any],
              values.count == 3,
              let providerId = values[0] as? String, !providerId.isEmpty,
              let modelId = values[2] as? String, !modelId.isEmpty else {
            return nil
        }
        let profileId: String?
        if values[1] is NSNull {
            profileId = nil
        } else if let value = values[1] as? String {
            profileId = value
        } else {
            return nil
        }
        return MuseModelWireValue(providerId: providerId, profileId: profileId, modelId: modelId)
    }
}

// MARK: - Internal ACP JSON-RPC 2.0 Session Coordinator

/// Only the renewable prompt timer uses this clock.  Per-task injection keeps
/// parallel sessions isolated and leaves the independent wall limit in force.
enum AcpPromptIdleTimer {
    @TaskLocal static var sleep: @Sendable (UInt64) async throws -> Void = { nanoseconds in
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

private actor AcpRpcSessionCoordinator {
    private let session: EngineProcessSession
    private let harnessKind: AcpHarnessKind
    private let engineId: String
    private let deadlines: AcpRpcDeadlines
    private let continuation: AsyncStream<TurnEvent>.Continuation
    private let permissionHandler: AcpProcessRunner.PermissionHandler?
    private let approvalTurn: NativeInteractiveApprovalBroker.Turn?
    private let approvalGate: NativeApprovalAuthorization?
    private let ownFileReadPolicy: NativeOwnFileReadPolicy?
    private let botId: String
    private let workingDirectory: String

    private var nextId: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var pendingTimeoutTasks: [Int: Task<Void, Never>] = [:]
    private var activePromptRequestId: Int?
    private var activePromptIdleSeconds: TimeInterval?
    private var activePromptIdleTask: Task<Void, Never>?
    private var promptIdleGeneration: UInt64 = 0
    private var permissionWaitDepth: Int = 0
    private var promptSessionId: String?
    private var seenPairedApprovalIDs: Set<NativeApprovalWireID> = []
    private var pairedApprovals: [NativeApprovalWireID: Task<Void, Never>] = [:]
    private var promptSent: Bool = false
    private var settled: Bool = false
    private var lastUsageUpdateInputTokens: Int?
    private var lastUsageUpdateOutputTokens: Int?

    init(
        session: EngineProcessSession,
        harnessKind: AcpHarnessKind,
        engineId: String,
        deadlines: AcpRpcDeadlines,
        continuation: AsyncStream<TurnEvent>.Continuation,
        permissionHandler: AcpProcessRunner.PermissionHandler?,
        approvalTurn: NativeInteractiveApprovalBroker.Turn?,
        approvalGate: NativeApprovalAuthorization?,
        ownFileReadPolicy: NativeOwnFileReadPolicy? = nil,
        botId: String = "",
        workingDirectory: String = "/"
    ) {
        self.session = session
        self.harnessKind = harnessKind
        self.engineId = engineId
        self.deadlines = deadlines
        self.continuation = continuation
        self.permissionHandler = permissionHandler
        self.approvalTurn = approvalTurn
        self.approvalGate = approvalGate
        self.ownFileReadPolicy = ownFileReadPolicy
        self.botId = botId
        self.workingDirectory = workingDirectory
    }

    func markPromptSent(sessionId: String) {
        promptSessionId = sessionId
        promptSent = true
    }

    func cancelAllTimers() {
        for (_, task) in pendingTimeoutTasks {
            task.cancel()
        }
        pendingTimeoutTasks.removeAll()
        promptIdleGeneration &+= 1
        activePromptIdleTask?.cancel()
        activePromptIdleTask = nil
        activePromptRequestId = nil
        activePromptIdleSeconds = nil
    }

    private func clearTimers(for id: Int) {
        pendingTimeoutTasks.removeValue(forKey: id)?.cancel()
        if activePromptRequestId == id {
            promptIdleGeneration &+= 1
            activePromptIdleTask?.cancel()
            activePromptIdleTask = nil
            activePromptRequestId = nil
            activePromptIdleSeconds = nil
        }
    }

    private func armPromptIdleTimer() {
        promptIdleGeneration &+= 1
        activePromptIdleTask?.cancel()
        activePromptIdleTask = nil
        guard permissionWaitDepth == 0,
              let requestId = activePromptRequestId,
              let idleSeconds = activePromptIdleSeconds,
              pendingRequests[requestId] != nil else {
            return
        }
        let generation = promptIdleGeneration
        let idleNs = Self.nanoseconds(for: idleSeconds)
        activePromptIdleTask = Task { [weak self] in
            do {
                try await AcpPromptIdleTimer.sleep(idleNs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.expirePendingRequest(
                id: requestId,
                method: "session/prompt",
                timeoutSeconds: idleSeconds,
                isIdle: true,
                idleGeneration: generation
            )
        }
    }

    private static func nanoseconds(for seconds: TimeInterval) -> UInt64 {
        let clamped = max(0.01, seconds)
        let scaled = clamped * 1_000_000_000.0
        guard scaled.isFinite, scaled < Double(UInt64.max) else {
            return UInt64.max
        }
        return UInt64(scaled.rounded())
    }

    private static func formatSeconds(_ seconds: TimeInterval) -> String {
        if seconds >= 10 {
            return "\(Int(seconds.rounded()))s"
        }
        return String(format: "%.2gs", seconds)
    }

    private func expirePendingRequest(
        id: Int,
        method: String,
        timeoutSeconds: TimeInterval,
        isIdle: Bool,
        idleGeneration: UInt64? = nil
    ) {
        guard !Task.isCancelled else { return }
        if isIdle {
            guard permissionWaitDepth == 0,
                  activePromptRequestId == id,
                  idleGeneration == promptIdleGeneration else {
                return
            }
        }
        guard let cont = pendingRequests.removeValue(forKey: id) else {
            clearTimers(for: id)
            return
        }
        clearTimers(for: id)
        let code = isIdle ? "stall_timeout" : "acp_timeout"
        let formatted = Self.formatSeconds(timeoutSeconds)
        let message: String
        if isIdle {
            message = "ACP engine '\(engineId)' produced no output during '\(method)' for \(formatted)"
        } else {
            message = "ACP engine '\(engineId)' did not answer '\(method)' within \(formatted)"
        }
        cont.resume(throwing: EngineDriverError.protocolError(code: code, message: message))
    }

    func sendRequest(
        method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval? = nil
    ) async throws -> [String: Any] {
        let requestId = nextId
        nextId += 1

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestId,
            "method": method,
            "params": params
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            throw EngineDriverError.protocolError(code: "encode_error", message: "Failed to encode JSON-RPC request for \(method)")
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            pendingRequests[requestId] = cont
            let wallNs = Self.nanoseconds(for: timeoutSeconds)
            pendingTimeoutTasks[requestId] = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: wallNs)
                } catch {
                    return
                }
                await self?.expirePendingRequest(
                    id: requestId,
                    method: method,
                    timeoutSeconds: timeoutSeconds,
                    isIdle: false
                )
            }
            if let idleTimeoutSeconds {
                activePromptRequestId = requestId
                activePromptIdleSeconds = idleTimeoutSeconds
                armPromptIdleTimer()
            }
            Task {
                do {
                    try await session.writeStdinLine(line)
                } catch {
                    self.failPendingRequest(id: requestId, error: error)
                }
            }
        }
    }

    func applyConfigOption(sessionId: String, configId: String, requestedValue: String) async throws {
        let reply = try await sendRequest(
            method: "session/set_config_option",
            params: [
                "sessionId": sessionId,
                "configId": configId,
                "value": requestedValue
            ],
            timeoutSeconds: deadlines.sessionHandshakeSeconds
        )

        // Verify round-trip config option ACK when the agent returns `configOptions`.
        // An agent that answers with a `configOptions` array that does NOT carry the requested id
        // (or carries it without a `currentValue`) silently ignored the switch, so the turn must not
        // report the config as applied.  Only a reply with no `configOptions` array at all falls back
        // to reporting the requested value.
        if let options = reply["configOptions"] as? [[String: Any]] {
            guard let matching = options.first(where: { ($0["id"] as? String) == configId }),
                  let reported = matching["currentValue"] as? String else {
                throw EngineDriverError.protocolError(
                    code: "config_mismatch",
                    message: "\(harnessKind.rawValue) did not acknowledge config '\(configId)' = '\(requestedValue)'"
                )
            }
            if reported != requestedValue {
                throw EngineDriverError.protocolError(
                    code: "config_mismatch",
                    message: "\(harnessKind.rawValue) did not apply config '\(configId)' = '\(requestedValue)' (still '\(reported)')"
                )
            }
            continuation.yield(.configUpdated(key: configId, value: reported))
        } else {
            continuation.yield(.configUpdated(key: configId, value: requestedValue))
        }
    }

    /// Applies a config option the turn cannot run without.
    ///
    /// The round-trip answer is the only evidence that the switch took, so
    /// a reply that carries no `configOptions` array at all is not evidence
    /// and the turn is refused.  A surface that ignored the switch, or that
    /// answered with another value, is refused the same way:  the option
    /// named a posture, and a turn must not run under another one.
    func applyRequiredConfigOption(sessionId: String, configId: String, requestedValue: String) async throws {
        let reply = try await sendRequest(
            method: "session/set_config_option",
            params: [
                "sessionId": sessionId,
                "configId": configId,
                "value": requestedValue
            ],
            timeoutSeconds: deadlines.sessionHandshakeSeconds
        )
        guard let options = reply["configOptions"] as? [[String: Any]] else {
            throw EngineDriverError.protocolError(
                code: "config_mismatch",
                message: "\(harnessKind.rawValue) did not confirm config '\(configId)' = '\(requestedValue)'"
            )
        }
        guard let matching = options.first(where: { ($0["id"] as? String) == configId }),
              let reported = matching["currentValue"] as? String else {
            throw EngineDriverError.protocolError(
                code: "config_mismatch",
                message: "\(harnessKind.rawValue) did not acknowledge config '\(configId)' = '\(requestedValue)'"
            )
        }
        guard reported == requestedValue else {
            throw EngineDriverError.protocolError(
                code: "config_mismatch",
                message: "\(harnessKind.rawValue) did not apply config '\(configId)' = '\(requestedValue)' (still '\(reported)')"
            )
        }
        continuation.yield(.configUpdated(key: configId, value: reported))
    }

    func completeWithPromptResult(_ result: [String: Any]) {
        guard !settled else { return }
        settled = true
        cancelPairedApprovals()
        let stopReason = (result["stopReason"] as? String) ?? "end_turn"
        let usage = result["usage"] as? [String: Any]
        let inputTokens = (usage?["inputTokens"] as? Int)
            ?? (usage?["input_tokens"] as? Int)
            ?? (usage?["input"] as? Int)
            ?? lastUsageUpdateInputTokens
        let outputTokens = (usage?["outputTokens"] as? Int)
            ?? (usage?["output_tokens"] as? Int)
            ?? (usage?["output"] as? Int)
            ?? lastUsageUpdateOutputTokens
        continuation.yield(.completed(stopReason: stopReason, inputTokens: inputTokens, outputTokens: outputTokens))
    }

    func emitTerminalError(code: String, message: String) {
        guard !settled else { return }
        settled = true
        cancelPairedApprovals()
        continuation.yield(.error(code: code, message: message))
    }

    func handleStdoutEOF() {
        cancelPairedApprovals()
        cancelAllTimers()
        let remaining = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in remaining {
            cont.resume(throwing: EngineDriverError.protocolError(code: "eof_before_result", message: "ACP process closed stdout before completing RPC"))
        }
    }

    private func failPendingRequest(id: Int, error: Error) {
        clearTimers(for: id)
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    func handleInboundLine(_ line: String) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        let idValue = Self.extractIntId(msg["id"])
        let hasResult = msg["result"] != nil
        let hasError = msg["error"] != nil
        let method = msg["method"] as? String

        if let id = idValue, (hasResult || hasError) {
            // JSON-RPC 2.0 Response
            clearTimers(for: id)
            guard let cont = pendingRequests.removeValue(forKey: id) else { return }
            if let errObj = msg["error"] as? [String: Any] {
                let codeNum = errObj["code"] as? Int
                let rawMessage = (errObj["message"] as? String) ?? "JSON-RPC error"
                let dataDetail = errObj["data"] as? String
                let combinedMessage: String
                if let dataDetail, !dataDetail.isEmpty, !rawMessage.contains(dataDetail) {
                    combinedMessage = "\(rawMessage): \(dataDetail)"
                } else {
                    combinedMessage = rawMessage
                }
                let codeStr = Self.mapRpcErrorCode(code: codeNum, message: combinedMessage)
                cont.resume(throwing: EngineDriverError.protocolError(code: codeStr, message: combinedMessage))
            } else {
                let resultDict = (msg["result"] as? [String: Any]) ?? [:]
                cont.resume(returning: resultDict)
            }
        } else if msg["id"] != nil, let method {
            if activePromptRequestId != nil {
                armPromptIdleTimer()
            }
            // Server -> Client JSON-RPC 2.0 Request
            await handleServerRequest(msg: msg, method: method)
        } else if let method {
            if activePromptRequestId != nil {
                armPromptIdleTimer()
            }
            // Server -> Client Notification
            handleNotification(msg: msg, method: method)
        }
    }

    private func handleServerRequest(msg: [String: Any], method: String) async {
        guard !settled else { return }
        let rawId = msg["id"] ?? 0
        guard method == "session/request_permission" else {
            await sendRawResponse(id: rawId, error: ["code": -32601, "message": "method not found"])
            return
        }
        if approvalTurn != nil {
            let wireId = NativeApprovalWireID(rawId)
            if let wireId, seenPairedApprovalIDs.contains(wireId) { return }
            guard let wireId, seenPairedApprovalIDs.count < 256 else {
                await sendRawResponse(id: rawId, result: ["outcome": ["outcome": "cancelled"]])
                return
            }
            seenPairedApprovalIDs.insert(wireId)
        }

        let params = (msg["params"] as? [String: Any]) ?? [:]
        let toolCall = (params["toolCall"] as? [String: Any]) ?? [:]
        let rawInput = toolCall["rawInput"] as? [String: Any]
        let kind = (toolCall["kind"] as? String) ?? ""
        let toolName: String
        if kind == "execute" {
            toolName = "shell"
        } else if kind == "edit" {
            toolName = "edit"
        } else if !kind.isEmpty {
            toolName = kind
        } else {
            toolName = (toolCall["title"] as? String) ?? "tool"
        }

        let description = (rawInput?["command"] as? String)
            ?? (toolCall["title"] as? String)
            ?? (params["message"] as? String)
            ?? toolName
        let reqId = (toolCall["toolCallId"] as? String) ?? "perm-\( rawId )"

        if approvalTurn != nil {
            continuation.yield(.permissionRequest(
                id: NativeInteractiveApprovalBroker.displayText(reqId, maximumBytes: 512),
                tool: NativeInteractiveApprovalBroker.displayText(toolName, maximumBytes: 512),
                description: NativeInteractiveApprovalBroker.displayText(description, maximumBytes: 4_096)
            ))
        } else {
            continuation.yield(.permissionRequest(id: reqId, tool: toolName, description: description))
        }

        // Own-file reads never wait for the person when a policy is injected
        // (upstream #3791); every other ask keeps the fail-closed handler path.
        let locations = ((toolCall["locations"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
        let isOwnFileRead: Bool = {
            guard let ownFileReadPolicy else { return false }
            if let readPaths = NativeOwnFileReads.acpReadPaths(kind: kind, locations: locations, rawInput: rawInput) {
                return NativeOwnFileReads.readsOwnFiles(policy: ownFileReadPolicy, botId: botId, readPaths: readPaths)
            }
            if kind == "execute", let command = rawInput?["command"] as? String {
                return NativeOwnFileReads.readsOwnFiles(policy: ownFileReadPolicy, botId: botId, command: command, cwd: workingDirectory)
            }
            return false
        }()

        // Fail-closed permission gate: default to `cancelled` unless an explicit permissionHandler
        // approves AND the agent provided an `allow*` option in `params.options`.
        let decision: AcpPermissionDecision
        if isOwnFileRead {
            decision = .allow
        } else if let approvalTurn, let approvalGate, !approvalTurn.isWindow || permissionHandler == nil {
            await handlePairedApproval(rawId: rawId, params: params, turn: approvalTurn,
                                       gate: approvalGate, toolName: toolName, description: description)
            return
        } else if let permissionHandler {
            permissionWaitDepth += 1
            promptIdleGeneration &+= 1
            activePromptIdleTask?.cancel()
            activePromptIdleTask = nil
            decision = await permissionHandler(reqId, toolName, description)
            permissionWaitDepth = max(0, permissionWaitDepth - 1)
            armPromptIdleTimer()
        } else {
            decision = .cancel
        }

        let options = (params["options"] as? [[String: Any]]) ?? []
        let resultPayload: [String: Any]
        switch decision {
        case .allow:
            if let allowOption = options.first(where: { (($0["kind"] as? String) ?? "").hasPrefix("allow") }),
               let optionId = allowOption["optionId"] as? String, !optionId.isEmpty {
                resultPayload = ["outcome": ["outcome": "selected", "optionId": optionId]]
            } else {
                resultPayload = ["outcome": ["outcome": "cancelled"]]
            }
        case .reject:
            if let rejectOption = options.first(where: { (($0["kind"] as? String) ?? "").hasPrefix("reject") }),
               let optionId = rejectOption["optionId"] as? String, !optionId.isEmpty {
                resultPayload = ["outcome": ["outcome": "selected", "optionId": optionId]]
            } else {
                resultPayload = ["outcome": ["outcome": "cancelled"]]
            }
        case .cancel:
            resultPayload = ["outcome": ["outcome": "cancelled"]]
        }

        await sendRawResponse(id: rawId, result: resultPayload)
    }

    private func handlePairedApproval(
        rawId: Any, params: [String: Any], turn: NativeInteractiveApprovalBroker.Turn,
        gate: NativeApprovalAuthorization, toolName: String, description: String
    ) async {
        let options = (params["options"] as? [[String: Any]]) ?? []
        guard let wireId = NativeApprovalWireID(rawId), activePromptRequestId != nil, let promptSessionId,
              let candidate = params["sessionId"] as? String, candidate.utf8.elementsEqual(promptSessionId.utf8),
              gate.isAuthorized,
              let allow = Self.oneShotOptionID(kind: "allow_once", options: options) else {
            await sendRawResponse(id: rawId, result: ["outcome": ["outcome": "cancelled"]])
            return
        }
        let reject = Self.oneShotOptionID(kind: "reject_once", options: options)
        permissionWaitDepth += 1
        armPromptIdleTimer()
        pairedApprovals[wireId] = Task {
            let response = await turn.requestForDelivery(tool: toolName, description: description, providerGate: gate)
            defer { response?.recordDelivery(false) }
            guard pairedApprovals[wireId] != nil, activePromptRequestId != nil,
                  !settled, !Task.isCancelled, gate.isAuthorized else { return }
            defer {
                if pairedApprovals.removeValue(forKey: wireId) != nil {
                    permissionWaitDepth -= 1
                    armPromptIdleTimer()
                }
            }
            if let response, response.canDeliver {
                let option = response.value == .allowOnce ? allow : reject
                let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
                let delivered = await response.write {
                    await self.sendRawResponse(id: wireId.jsonValue, result: ["outcome": outcome])
                }
                response.recordDelivery(delivered)
                if !delivered, gate.isAuthorized, !Task.isCancelled, let promptId = activePromptRequestId {
                    failPendingRequest(id: promptId, error: EngineDriverError.stdinWriteFailed(
                        "ACP stopped accepting the permission response"
                    ))
                }
            } else {
                await sendRawResponse(id: wireId.jsonValue, result: ["outcome": ["outcome": "cancelled"]])
            }
        }
    }

    private static func oneShotOptionID(kind: String, options: [[String: Any]]) -> String? {
        let candidates = options.filter { $0["kind"] as? String == kind }
        guard candidates.count == 1, let id = candidates.first?["optionId"] as? String,
              !id.isEmpty, id.utf8.count <= 512,
              options.filter({ $0["optionId"] as? String == id }).count == 1 else { return nil }
        return id
    }

    private func cancelPairedApprovals() {
        approvalGate?.invalidate()
        permissionWaitDepth -= pairedApprovals.count
        for task in pairedApprovals.values { task.cancel() }
        pairedApprovals.removeAll()
    }

    private func handleNotification(msg: [String: Any], method: String) {
        guard !settled, method == "session/update" else { return }
        guard let params = msg["params"] as? [String: Any],
              let update = params["update"] as? [String: Any],
              let sessionUpdate = update["sessionUpdate"] as? String else {
            return
        }

        if sessionUpdate == "available_commands_update" {
            return
        }

        // Double Replay Gate (matching `server/drivers/acp/core.ts`):
        // 1. Drop any `session/update` arriving before `session/prompt` is sent (e.g. during `session/load`).
        // 2. Drop any `session/update` carrying `_meta.isReplay == true`.
        let meta = params["_meta"] as? [String: Any]
        let isReplay = (meta?["isReplay"] as? Bool) == true
        guard promptSent && !isReplay else {
            return
        }

        switch sessionUpdate {
        case "agent_message_chunk":
            if let content = update["content"] as? [String: Any],
               let text = content["text"] as? String,
               !text.isEmpty {
                continuation.yield(.textDelta(text))
            }

        case "agent_thought_chunk":
            if let content = update["content"] as? [String: Any],
               let text = content["text"] as? String,
               !text.isEmpty {
                continuation.yield(.reasoningDelta(text))
            }

        case "tool_call":
            let toolCallId = (update["toolCallId"] as? String) ?? "call-\(nextId)"
            let rawInput = update["rawInput"]
            let rawInputDict = rawInput as? [String: Any]
            let title = (update["title"] as? String)
                ?? (rawInputDict?["command"] as? String)
                ?? (update["kind"] as? String)
                ?? "tool"
            let argsJSON = ClaudeStreamRunner.canonicalJSONString(from: rawInput)
            continuation.yield(.toolCall(id: toolCallId, name: title, argumentsJSON: argsJSON))

        case "tool_call_update":
            let status = (update["status"] as? String) ?? ""
            guard status == "completed" || status == "failed" else { break }
            let toolCallId = (update["toolCallId"] as? String) ?? "call"
            let outputObj = update["content"] ?? update["rawOutput"]
            let outputText = Self.extractToolUpdateOutput(outputObj)
            continuation.yield(.toolResult(id: toolCallId, output: outputText, isError: status == "failed"))

        case "usage_update":
            if let used = update["used"] as? Int {
                lastUsageUpdateInputTokens = used
            }
            if let output = update["output"] as? Int {
                lastUsageUpdateOutputTokens = output
            }

        default:
            break
        }
    }

    @discardableResult
    private func sendRawResponse(id: Any, result: [String: Any]? = nil, error: [String: Any]? = nil) async -> Bool {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id
        ]
        if let result {
            payload["result"] = result
        } else if let error {
            payload["error"] = error
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return false }
        do {
            try NativeCodexQuestionWrite.checkIfScoped()
            try await session.writeStdinLine(json)
            return true
        } catch {
            return false
        }
    }

    private static func extractIntId(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String, let intVal = Int(str) { return intVal }
        return nil
    }

    private static func extractToolUpdateOutput(_ raw: Any?) -> String {
        if let str = raw as? String {
            return str
        }
        if let dict = raw as? [String: Any], let text = dict["text"] as? String {
            return text
        }
        if let arr = raw as? [[String: Any]] {
            let texts = arr.compactMap { item -> String? in
                if let text = item["text"] as? String { return text }
                if let content = item["content"] as? [String: Any], let text = content["text"] as? String {
                    return text
                }
                return nil
            }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        return ClaudeStreamRunner.canonicalJSONString(from: raw)
    }

    private static func mapRpcErrorCode(code: Int?, message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("unknown model") || lower.contains("model_not_found") || lower.contains("does not offer") {
            return "unknown_model"
        }
        if lower.contains("not signed in") || lower.contains("authentication") || lower.contains("unauthorized") || lower.contains("api key") {
            return "auth_required"
        }
        if lower.contains("rate limit") || lower.contains("429") {
            return "rate_limited"
        }
        if code == -32602 {
            return "invalid_params"
        }
        return code.map { "rpc_\($0)" } ?? "rpc_error"
    }
}
