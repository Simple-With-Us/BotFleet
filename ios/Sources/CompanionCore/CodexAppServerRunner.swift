import Foundation

/// Approval decision for Codex app-server server-to-client approval requests.
public enum CodexApprovalDecision: Equatable, Sendable {
    case accept
    case decline
}

/// Native Swift runner for the OpenAI Codex CLI headless `app-server` protocol (`codex app-server`).
/// Speaks newline-delimited JSON-RPC 2.0 over stdio, handling `initialize`, `thread/start` / `thread/resume`,
/// `turn/start`, streaming item deltas, tool executions, bidirectional approval requests, and `turn/completed`.
public actor CodexAppServerRunner: EngineDriver {
    public typealias ApprovalHandler = @Sendable (
        _ requestId: String,
        _ tool: String,
        _ description: String
    ) async -> CodexApprovalDecision

    public nonisolated let engineId: String
    public nonisolated let executable: String
    nonisolated let windowDriverID = UUID()
    private let launcher: any EngineProcessLauncher
    private let approvalHandler: ApprovalHandler?
    private let ownFileReadPolicy: NativeOwnFileReadPolicy?
    private struct ActiveSession {
        let token: UUID
        let session: EngineProcessSession
        let questionCoordinator: CodexRpcCoordinator?
        var cancellation: Task<Void, Never>?
    }

    private var activeSessions: [String: ActiveSession] = [:]

    /// Outcome fields excluded when serializing a Codex tool item's input arguments,
    /// matching `CODEX_ITEM_OUTCOME_FIELDS` in `server/drivers/codex.ts`.
    public static let itemOutcomeFields: Set<String> = [
        "id",
        "status",
        "aggregatedOutput",
        "output",
        "result",
        "error",
        "exitCode",
        "durationMs"
    ]

    public init(
        engineId: String = "codex",
        executable: String = "codex",
        launcher: any EngineProcessLauncher = ProcessSupervisorActor(),
        approvalHandler: ApprovalHandler? = nil,
        ownFileReadPolicy: NativeOwnFileReadPolicy? = nil
    ) {
        self.engineId = engineId
        self.executable = executable
        self.launcher = launcher
        self.approvalHandler = approvalHandler
        self.ownFileReadPolicy = ownFileReadPolicy
    }

    /// Reasoning-effort values Codex accepts.  The value is interpolated into a Codex `-c` config
    /// override, so it is validated against this set instead of being interpolated raw: a value with a
    /// quote could otherwise append extra override keys and turn off the sandbox and the approval prompt.
    public static let allowedEfforts: Set<String> = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// Builds the verified spawn specification for Codex `app-server` over stdio.
    public static func buildSpawnSpec(executable: String = "codex", input: TurnInput) -> EngineSpawnSpec {
        var args = ["app-server"]
        if let preparation = input.toolPreparation,
           let overrides = try? preparation.codexConfigurationOverrides(forBot: input.botId) {
            for override in overrides { args.append(contentsOf: ["-c", override]) }
        }
        if let effort = input.configOptions["effort"], !effort.isEmpty {
            let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if allowedEfforts.contains(normalized) {
                args.append(contentsOf: ["-c", "model_reasoning_effort=\"\(normalized)\""])
            }
        }
        var env = input.environment
        // Strip ambient OPENAI_API_KEY so the CLI uses its ChatGPT subscription login unless explicitly overridden.
        let keepOpenAIKey = input.configOptions["keepOpenAIKey"] == "true"
        if !keepOpenAIKey {
            env.removeValue(forKey: "OPENAI_API_KEY")
        }
        env["NPM_CONFIG_LOGLEVEL"] = "error"
        return EngineSpawnSpec(
            executable: executable,
            arguments: args,
            workingDirectory: input.workingDirectory,
            environment: env,
            unsetEnvironmentKeys: keepOpenAIKey ? [] : ["OPENAI_API_KEY"]
        )
    }

    public func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        _ = try input.toolPreparation?.codexConfigurationOverrides(forBot: input.botId)
        guard activeSessions[input.threadId] == nil else {
            throw EngineDriverError.turnAlreadyActive(threadId: input.threadId)
        }

        let requiredModel: String?
        if input.requiresConfirmedModel {
            guard input.resumeSessionId == nil else {
                throw EngineDriverError.protocolError(
                    code: "backup_resume_unsupported", message: "A Codex backup requires a new provider thread"
                )
            }
            guard let modelId = input.modelId, !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EngineDriverError.protocolError(
                    code: "backup_model_required", message: "A Codex backup requires an explicit model"
                )
            }
            requiredModel = modelId
        } else {
            requiredModel = nil
        }

        let spec = Self.buildSpawnSpec(executable: executable, input: input)
        let questionScope = NativeCodexPresetScope.current.flatMap {
            $0.generation != nil && $0.attempt != nil && $0.matches(input) ? $0 : nil
        }
        let approvalTurn = NativeInteractiveApprovalBroker.providerTurn.flatMap { $0.matches(input) ? $0 : nil }
        try Task.checkCancellation()
        let session = try await NativeCodexQuestionWrite.$requiresNonblockingStdin.withValue(
            questionScope != nil || approvalTurn != nil
        ) {
            try await launcher.launchTurn(
                spec: spec,
                threadId: input.threadId,
                engineId: engineId,
                botId: input.botId
            )
        }
        if Task.isCancelled {
            await session.cancelAndWaitForExit()
            throw CancellationError()
        }
        let sessionToken = UUID()
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        let threadId = input.threadId
        let fullAuto = input.configOptions["fullAuto"] == "true"
        let windowAttempt = NativeCodexWindowAttempt.current
        let coordinator = CodexRpcCoordinator(
            session: session,
            continuation: continuation,
            approvalHandler: approvalHandler,
            fullAuto: fullAuto,
            ownFileReadPolicy: ownFileReadPolicy,
            botId: input.botId,
            workingDirectory: input.workingDirectory ?? "/",
            questionScope: questionScope,
            approvalTurn: approvalTurn,
            windowAttempt: windowAttempt
        )
        activeSessions[threadId] = ActiveSession(
            token: sessionToken, session: session,
            questionCoordinator: questionScope != nil || approvalTurn != nil || input.resumeSessionId != nil || windowAttempt != nil ? coordinator : nil
        )

        Task { [weak self] in

            let readerTask = Task {
                for await line in session.stdoutLines {
                    await coordinator.handleInboundLine(line)
                }
                await coordinator.handleStdoutEOF()
            }

            do {
                // 1. Handshake: initialize + initialized notification.
                var initialization: [String: Any] = ["clientInfo": ["name": "botfleet", "version": "2"]]
                if questionScope != nil || approvalTurn != nil {
                    initialization["capabilities"] = ["experimentalApi": true]
                }
                _ = try await coordinator.sendRequest(method: "initialize", params: initialization)
                try await coordinator.sendNotification(method: "initialized", params: [:])

                // A fresh start may proceed without an account proof, but cannot supply a cursor.
                let account: Data?
                if windowAttempt != nil {
                    account = try await coordinator.windowAccount()
                } else {
                    account = nil
                }
                if let previous = windowAttempt?.previous {
                    guard previous.account == account, windowAttempt?.isValid == true,
                          input.resumeSessionId?.utf8.elementsEqual(previous.providerID.utf8) == true else {
                        throw EngineDriverError.protocolError(
                            code: "codex_resume_unconfirmed", message: "The active account could not confirm this conversation."
                        )
                    }
                }

                // 2. Resume or start thread.
                let cwd = input.workingDirectory ?? "/tmp"
                let codexThreadId: String
                if let resumeId = input.resumeSessionId {
                    guard !resumeId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw EngineDriverError.protocolError(
                            code: "codex_resume_unconfirmed", message: "The saved conversation ID is empty."
                        )
                    }
                    var resumeParams: [String: Any] = ["threadId": resumeId]
                    if windowAttempt != nil {
                        resumeParams["cwd"] = cwd
                        resumeParams["approvalPolicy"] = "on-request"
                        resumeParams["sandbox"] = "workspace-write"
                        resumeParams["excludeTurns"] = true
                        if let model = input.modelId, !model.isEmpty { resumeParams["model"] = model }
                    }
                    let resumed = try await coordinator.sendRequest(method: "thread/resume", params: resumeParams)
                    if windowAttempt?.previous != nil {
                        guard Self.windowContextMatches(resumed, cwd: cwd, model: input.modelId) else {
                            throw EngineDriverError.protocolError(
                                code: "codex_resume_unconfirmed", message: "The active workspace or model changed."
                            )
                        }
                        // A saved provider thread can also be opened outside this window.
                        // Confirm the current tail without reading prompts or tool results.
                        _ = try await coordinator.sendRequest(method: "thread/turns/list", params: [
                            "threadId": resumeId, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"
                        ])
                    }
                    codexThreadId = resumeId
                } else {
                    var startParams: [String: Any] = [
                        "cwd": cwd,
                        "sandbox": fullAuto ? "danger-full-access" : "workspace-write",
                        "approvalPolicy": fullAuto ? "never" : "on-request",
                        "ephemeral": false
                    ]
                    if let modelId = input.modelId, !modelId.isEmpty {
                        startParams["model"] = modelId
                    }
                    let started = try await coordinator.sendRequest(
                        method: "thread/start",
                        params: startParams
                    )
                    if let requiredModel, (started["model"] as? String)?.utf8.elementsEqual(requiredModel.utf8) != true {
                        throw EngineDriverError.protocolError(
                            code: "backup_model_unconfirmed", message: "Codex did not confirm the requested backup model"
                        )
                    }
                    let threadObj = started["thread"] as? [String: Any]
                    guard let id = (threadObj?["id"] as? String) ?? (started["threadId"] as? String), !id.isEmpty else {
                        throw EngineDriverError.protocolError(code: "missing_thread_id", message: "thread/start returned no thread id")
                    }
                    if windowAttempt != nil, !Self.windowContextMatches(started, cwd: cwd, model: input.modelId) {
                        windowAttempt?.invalidate()
                    }
                    codexThreadId = id
                }

                try await coordinator.announceVerifiedThread(codexThreadId)

                // 3. Kick off the turn and await `turn/completed` notification.
                var turnParams: [String: Any] = [
                    "threadId": codexThreadId,
                    "input": [["type": "text", "text": input.prompt]]
                ]
                if let requiredModel {
                    turnParams["model"] = requiredModel
                }
                _ = try await coordinator.sendRequest(method: "turn/start", params: turnParams)

                await coordinator.waitForTurnCompletion()
            } catch let error as EngineDriverError {
                // The turn is over: release the thread before the terminal event, so a consumer that
                // retries the moment it sees the failure is not told a turn is still active.
                await coordinator.invalidateQuestion()
                await self?.clearSession(threadId: threadId, token: sessionToken)
                switch error {
                case .protocolError(let code, let message):
                    await coordinator.settleWithError(code: code, message: message)
                case .cancelled:
                    await coordinator.settleWithError(code: "cancelled", message: "Codex turn was cancelled")
                default:
                    await coordinator.settleWithError(code: "codex_error", message: error.localizedDescription)
                }
            } catch {
                await coordinator.invalidateQuestion()
                await self?.clearSession(threadId: threadId, token: sessionToken)
                await coordinator.settleWithError(code: "codex_error", message: error.localizedDescription)
            }

            await session.closeStdin()
            readerTask.cancel()
            _ = await session.waitForExit()
            // Release the thread before the stream ends so a consumer that retries the moment the stream
            // closes is not told a turn is still active.
            await self?.clearSession(threadId: threadId, token: sessionToken)
            continuation.finish()
        }

        return stream
    }

    public func cancelTurn(threadId: String) async {
        guard let active = activeSessions[threadId] else { return }
        guard let coordinator = active.questionCoordinator else {
            activeSessions.removeValue(forKey: threadId)
            await active.session.cancel()
            return
        }

        let cancellation: Task<Void, Never>
        if let existing = active.cancellation {
            cancellation = existing
        } else {
            cancellation = Task {
                await coordinator.cancelQuestionTurn(threadId: threadId)
                await active.session.cancel()
                _ = await active.session.waitForExit()
            }
            activeSessions[threadId]?.cancellation = cancellation
        }
        await cancellation.value
        if activeSessions[threadId]?.token == active.token {
            activeSessions.removeValue(forKey: threadId)
        }
    }

    private static func windowContextMatches(_ response: [String: Any], cwd: String, model: String?) -> Bool {
        let thread = response["thread"] as? [String: Any]
        // A missing workspace cannot prove that the provider opened this window’s folder.
        guard response["cwd"] != nil || thread?["cwd"] != nil else { return false }
        for value in [response["cwd"], thread?["cwd"]] {
            if let value, (value as? String)?.utf8.elementsEqual(cwd.utf8) != true { return false }
        }
        if let model, !model.isEmpty,
           (response["model"] as? String)?.utf8.elementsEqual(model.utf8) != true { return false }
        return true
    }

    private func clearSession(threadId: String, token: UUID) {
        // A winding-down attempt cannot clear a replacement or a Stop that is still draining.
        guard let active = activeSessions[threadId], active.token == token, active.cancellation == nil else { return }
        activeSessions.removeValue(forKey: threadId)
    }
}

// MARK: - Internal Codex App-Server JSON-RPC Coordinator

private actor CodexRpcCoordinator {
    private let session: EngineProcessSession
    private let continuation: AsyncStream<TurnEvent>.Continuation
    private let approvalHandler: CodexAppServerRunner.ApprovalHandler?
    private let fullAuto: Bool
    private let ownFileReadPolicy: NativeOwnFileReadPolicy?
    private let botId: String
    private let workingDirectory: String
    private let questionScope: NativeCodexPresetScope?
    private let approvalTurn: NativeInteractiveApprovalBroker.Turn?

    private struct InteractiveRequest {
        let gate: NativeApprovalAuthorization
        let task: Task<Void, Never>

        func cancel() {
            gate.invalidate()
            task.cancel()
        }
    }

    private var interactiveRequests: [CodexPresetWireID: InteractiveRequest] = [:]
    private var interactiveRequestIDs: Set<CodexPresetWireID> = []
    private var pairedQuestion: (id: CodexPresetWireID, validity: NativeCodexQuestionValidity)?

    private struct PendingQuestion {
        let wireId: CodexPresetWireID
        let valid: NativeCodexQuestionValidity
        let task: Task<Void, Never>
        var awaitingChoice = true
    }

    private var presetIDs: Set<CodexPresetWireID> = []
    private var pendingQuestion: PendingQuestion?
    private var offeredPresetDuringTurn = false
    private var pendingResume: (requestID: Int, threadID: String)?
    private let windowAttempt: NativeCodexWindowAttempt?
    private var pendingAccount: Int?
    private var pendingHistory: Int?
    private var windowAccountProof: Data?
    private var scopedWindowTurn: Bool { windowAccountProof != nil && windowAttempt != nil }
    private var earlyWindowItems: [(String, [String: Any])] = []
    private var earlyWindowBytes = 0
    private var checkedAccount = false
    private var resumedThread = false
    private static let unconfirmedMessage = "The provider did not confirm the requested conversation."
    private var turnStartRequestId: Int?
    // A matched response can start the turn without providing a usable ID for token counts.
    private var earlyCompletions: [Data: [String: Any]] = [:]
    private var turnStartResponseReceived = false
    private var turnStartAcknowledged = false
    private var providerTurnId: String?

    private var nextId: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var turnCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var codexThreadId: String?
    private var sawStreamDelta: Bool = false
    private var settled: Bool = false
    private var trackedInputTokens: Int?
    private var trackedOutputTokens: Int?

    init(
        session: EngineProcessSession,
        continuation: AsyncStream<TurnEvent>.Continuation,
        approvalHandler: CodexAppServerRunner.ApprovalHandler?,
        fullAuto: Bool,
        ownFileReadPolicy: NativeOwnFileReadPolicy? = nil,
        botId: String = "",
        workingDirectory: String = "/",
        questionScope: NativeCodexPresetScope?,
        approvalTurn: NativeInteractiveApprovalBroker.Turn?,
        windowAttempt: NativeCodexWindowAttempt? = nil
    ) {
        self.windowAttempt = windowAttempt
        self.session = session
        self.continuation = continuation
        self.approvalHandler = approvalHandler
        self.fullAuto = fullAuto
        self.ownFileReadPolicy = ownFileReadPolicy
        self.botId = botId
        self.workingDirectory = workingDirectory
        self.questionScope = questionScope
        self.approvalTurn = approvalTurn
    }

    func announceVerifiedThread(_ id: String) throws {
        guard !settled, pendingResume == nil else {
            throw EngineDriverError.protocolError(code: "turn_ended", message: "Codex turn ended")
        }
        codexThreadId = id
        continuation.yield(.sessionStarted(sessionId: id))
    }

    func windowAccount() async throws -> Data? {
        let response = try await sendRequest(method: "account/read", params: ["refreshToken": false])
        windowAccountProof = NativeCodexWindowAttempt.personalAccount(response)
        return windowAccountProof
    }

    private func expireAccountRequest(_ requestID: Int) {
        guard pendingAccount == requestID else { return }
        pendingAccount = nil
        pendingRequests.removeValue(forKey: requestID)?.resume(returning: [:])
    }

    private func expireHistoryRequest(_ requestID: Int) {
        guard pendingHistory == requestID, pendingRequests[requestID] != nil else { return }
        pendingHistory = nil
        rejectUnconfirmedResume()
    }

    func sendRequest(method: String, params: [String: Any]) async throws -> [String: Any] {
        let needsProof = windowAttempt?.previous != nil && ["thread/resume", "thread/turns/list", "turn/start"].contains(method)
        if needsProof {
            guard windowAttempt?.isValid == true else {
                throw EngineDriverError.protocolError(code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage)
            }
        }
        guard !settled else { throw EngineDriverError.protocolError(code: "turn_ended", message: "Codex turn ended") }
        let requestId = nextId
        nextId += 1
        if method == "turn/start" { turnStartRequestId = requestId }
        if method == "thread/resume" {
            guard let threadID = params["threadId"] as? String, !threadID.isEmpty else {
                throw EngineDriverError.protocolError(code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage)
            }
            pendingResume = (requestId, threadID)
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestId,
            "method": method,
            "params": params
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            throw EngineDriverError.protocolError(code: "encode_error", message: "Failed to encode Codex request \(method)")
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            pendingRequests[requestId] = cont
            if method == "thread/turns/list" {
                pendingHistory = requestId
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await self?.expireHistoryRequest(requestId)
                }
            }
            if method == "account/read" {
                pendingAccount = requestId
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    await self?.expireAccountRequest(requestId)
                }
            }
            Task {
                // Invalidation or Stop may have run since the request was queued.
                guard !settled, pendingRequests[requestId] != nil else { return }
                if needsProof, windowAttempt?.isValid != true {
                    rejectUnconfirmedResume()
                    return
                }
                do {
                    try await session.writeStdinLine(line)
                } catch {
                    self.failPendingRequest(id: requestId, error: error)
                }
            }
        }
    }

    func sendNotification(method: String, params: [String: Any]) async throws {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            return
        }
        try await session.writeStdinLine(line)
    }

    func waitForTurnCompletion() async {
        if settled { return }
        await withCheckedContinuation { cont in
            if settled {
                cont.resume()
            } else {
                turnCompletionWaiters.append(cont)
            }
        }
    }

    func settleWithError(code: String, message: String) {
        guard !settled else { return }
        invalidateQuestion()
        cancelInteractiveRequests()
        settled = true
        continuation.yield(.error(code: code, message: message))
        resumeCompletionWaiters()
    }

    func handleStdoutEOF() {
        settleWithError(code: "eof_before_result", message: "Codex app-server exited before turn/completed")
        failPendingRequests(EngineDriverError.protocolError(
            code: "eof_before_result", message: "Codex app-server closed stdout before completing RPC"
        ))
    }

    func cancelQuestionTurn(threadId: String) {
        settleWithError(code: "cancelled", message: "Codex turn was cancelled")
        failPendingRequests(EngineDriverError.cancelled(threadId: threadId))
    }

    private func failPendingRequests(_ error: EngineDriverError) {
        let remaining = pendingRequests.values
        pendingRequests.removeAll()
        for request in remaining { request.resume(throwing: error) }
    }

    private func failPendingRequest(id: Int, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func resumeCompletionWaiters() {
        let waiters = turnCompletionWaiters
        turnCompletionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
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
            guard let cont = pendingRequests.removeValue(forKey: id) else { return }
            if pendingAccount == id {
                pendingAccount = nil
                checkedAccount = true
                // Older providers cannot establish continuity, but can still start a fresh turn.
                guard !hasError, msg["method"] == nil, !settled,
                      CodexPresetWireID(msg["id"]) == .integer(id),
                      let account = msg["result"] as? [String: Any] else {
                    cont.resume(returning: [:])
                    return
                }
                cont.resume(returning: account)
                return
            }
            if pendingHistory == id {
                pendingHistory = nil
                guard !settled, !hasError, msg["method"] == nil,
                      CodexPresetWireID(msg["id"]) == .integer(id),
                      let previous = windowAttempt?.previous, windowAttempt?.isValid == true,
                      let result = msg["result"] as? [String: Any],
                      let turns = result["data"] as? [[String: Any]], turns.count == 1,
                      let tail = turns.first, tail["status"] as? String == "completed",
                      let turnID = tail["id"] as? String, turnID.utf8.elementsEqual(previous.turnID.utf8)
                else {
                    rejectUnconfirmedResume()
                    cont.resume(throwing: EngineDriverError.protocolError(
                        code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage
                    ))
                    return
                }
                cont.resume(returning: [:])
                return
            }
            // A well-formed provider refusal uses the ordinary error path below.
            let explicitFailure = msg["error"] is [String: Any] && !hasResult && msg["method"] == nil
                && CodexPresetWireID(msg["id"]) == .integer(id)
            if let resume = pendingResume, resume.requestID == id, !explicitFailure {
                // Check the exact reply in this actor before waking the waiter.
                // Otherwise immediate EOF can win the race with a bad receipt.
                guard !settled, !hasError, msg["method"] == nil,
                      CodexPresetWireID(msg["id"]) == .integer(id),
                      let result = msg["result"] as? [String: Any],
                      let thread = result["thread"] as? [String: Any],
                      let returnedID = thread["id"] as? String,
                      returnedID.utf8.elementsEqual(resume.threadID.utf8) else {
                    settleWithError(code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage)
                    cont.resume(throwing: EngineDriverError.protocolError(
                        code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage
                    ))
                    return
                }
                pendingResume = nil
                resumedThread = true
                cont.resume(returning: result)
                return
            }
            if let errObj = msg["error"] as? [String: Any] {
                let codeNum = errObj["code"] as? Int
                let message = (errObj["message"] as? String) ?? "Codex JSON-RPC error"
                let codeStr = Self.mapCodexErrorCode(code: codeNum, message: message)
                // Settle the turn here rather than leaving it to the awaiting caller.  The
                // app-server can close stdout right behind the error frame, and the EOF path
                // would otherwise report a generic `eof_before_result` ahead of the real cause.
                settleWithError(code: codeStr, message: message)
                cont.resume(throwing: EngineDriverError.protocolError(code: codeStr, message: message))
            } else {
                let result = msg["result"] as? [String: Any]
                if scopedWindowTurn, id == turnStartRequestId,
                   msg["method"] != nil || hasError || CodexPresetWireID(msg["id"]) != .integer(id) || result == nil {
                    rejectUnconfirmedResume()
                    cont.resume(throwing: EngineDriverError.protocolError(
                        code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage
                    ))
                    return
                }
                if msg["method"] == nil, msg["error"] == nil, id == turnStartRequestId,
                   CodexPresetWireID(msg["id"]) == .integer(id), let result {
                    turnStartResponseReceived = true
                    recordTurnStartAcknowledgement(result)
                    if scopedWindowTurn {
                        guard let providerTurnId, turnStartAcknowledged,
                              windowAttempt?.previous?.turnID.utf8.elementsEqual(providerTurnId.utf8) != true else {
                            rejectUnconfirmedResume()
                            cont.resume(throwing: EngineDriverError.protocolError(
                                code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage
                            ))
                            return
                        }
                        for (method, item) in earlyWindowItems {
                            handleNotification(msg: ["params": item], method: method)
                        }
                        earlyWindowItems.removeAll()
                    }
                    reconcileEarlyCompletion()
                }
                cont.resume(returning: result ?? [:])
            }
        } else if msg["id"] != nil, let method {
            await handleServerRequest(msg: msg, method: method)
        } else if let method {
            handleNotification(msg: msg, method: method, byteCount: data.count)
        }
    }

    private func rejectUnconfirmedResume() {
        settleWithError(code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage)
        failPendingRequests(EngineDriverError.protocolError(
            code: "codex_resume_unconfirmed", message: Self.unconfirmedMessage
        ))
    }

    private func handleServerRequest(msg: [String: Any], method: String) async {
        guard !settled else { return }
        let rawId = msg["id"] ?? 0
        // An unconfirmed conversation has no authority to ask for a decision.
        if pendingResume != nil || ((resumedThread || windowAttempt != nil) && turnStartRequestId == nil) {
            await sendServerReply(id: rawId, key: "error", payload: [
                "code": -32602, "message": "The resumed turn has not started."
            ])
            if pendingResume != nil { rejectUnconfirmedResume() }
            return
        }
        if approvalTurn != nil {
            let wireId = CodexPresetWireID(rawId)
            if let wireId, interactiveRequestIDs.contains(wireId) { return }
            guard let wireId, interactiveRequestIDs.count < 256 else {
                await sendServerReply(id: rawId, key: "error", payload: [
                    "code": -32602, "message": "Unsupported server request ID"
                ])
                return
            }
            interactiveRequestIDs.insert(wireId)
        }
        let params = (msg["params"] as? [String: Any]) ?? [:]
        if scopedWindowTurn, windowAttempt?.previous != nil {
            guard windowAttempt?.isValid == true, matchesProviderThread(params),
                  matchesProviderTurn(params["turnId"]) else {
                await sendServerReply(id: rawId, key: "error", payload: [
                    "code": -32602, "message": "The request does not match the current turn."
                ])
                return
            }
        }
        if method == "item/tool/requestUserInput" {
            if let approvalTurn {
                await handlePairedQuestion(rawId: rawId, params: params, turn: approvalTurn)
            } else {
                await handleUserInput(rawId: rawId, params: params)
            }
            return
        }
        let isLegacy = (method == "execCommandApproval" || method == "applyPatchApproval")
        let meta = params["_meta"] as? [String: Any]
        let isMcpElicitation = (method == "mcpServer/elicitation/request") && ((meta?["codex_approval_kind"] as? String) == "mcp_tool_call")

        let toolName: String
        if isMcpElicitation {
            toolName = (params["tool"] as? String) ?? "mcp"
        } else if method == "item/fileChange/requestApproval" || method == "applyPatchApproval" {
            toolName = "edit"
        } else {
            toolName = "shell"
        }

        let description = (params["command"] as? String)
            ?? (params["reason"] as? String)
            ?? (params["message"] as? String)
            ?? toolName
        let reqId = (params["itemId"] as? String)
            ?? (params["callId"] as? String)
            ?? "approval-\(rawId)"

        if approvalTurn != nil {
            continuation.yield(.permissionRequest(
                id: NativeInteractiveApprovalBroker.displayText(reqId, maximumBytes: 512),
                tool: NativeInteractiveApprovalBroker.displayText(toolName, maximumBytes: 512),
                description: NativeInteractiveApprovalBroker.displayText(description, maximumBytes: 4_096)
            ))
        } else {
            continuation.yield(.permissionRequest(id: reqId, tool: toolName, description: description))
        }

        // Own-file shell reads never wait for the person when a policy is
        // injected (upstream #3791); edits and MCP elicitations
        // always keep the handler path.
        let isOwnFileRead: Bool = {
            guard let ownFileReadPolicy, toolName == "shell",
                  let command = params["command"] as? String else { return false }
            let cwd = (params["cwd"] as? String) ?? workingDirectory
            return NativeOwnFileReads.readsOwnFiles(policy: ownFileReadPolicy, botId: botId, command: command, cwd: cwd)
        }()

        let decision: CodexApprovalDecision
        if isOwnFileRead {
            decision = .accept
        } else if fullAuto {
            decision = .accept
        } else if let approvalTurn, !approvalTurn.isWindow || approvalHandler == nil,
                  method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval" {
            await handlePairedApproval(rawId: rawId, params: params, turn: approvalTurn,
                                       toolName: toolName, description: description)
            return
        } else if let approvalHandler {
            decision = await approvalHandler(reqId, toolName, description)
        } else {
            decision = .decline
        }

        let resultPayload: [String: Any]
        if isMcpElicitation {
            resultPayload = decision == .accept
                ? ["action": "accept", "content": [:] as [String: Any]]
                : ["action": "decline"]
        } else {
            let word: String
            switch (decision, isLegacy) {
            case (.accept, true): word = "approved"
            case (.accept, false): word = "accept"
            case (.decline, true): word = "denied"
            case (.decline, false): word = "decline"
            }
            resultPayload = ["decision": word]
        }

        await sendServerReply(id: rawId, key: "result", payload: resultPayload)
    }

    private func handlePairedApproval(
        rawId: Any, params: [String: Any], turn: NativeInteractiveApprovalBroker.Turn,
        toolName: String, description: String
    ) async {
        let offersAccept = (params["availableDecisions"] as? [Any])?.contains { $0 as? String == "accept" }
        guard let wireId = CodexPresetWireID(rawId), matchesProviderThread(params),
              providerTurnId != nil,
              params["turnId"] == nil || matchesProviderTurn(params["turnId"]),
              params["availableDecisions"] == nil || offersAccept == true else {
            await sendServerReply(id: rawId, key: "result", payload: ["decision": "decline"])
            return
        }
        let gate = NativeApprovalAuthorization()
        let task = Task {
            let response = await turn.requestForDelivery(tool: toolName, description: description, providerGate: gate)
            defer { response?.recordDelivery(false) }
            guard interactiveRequests[wireId] != nil, !settled, !Task.isCancelled else { return }
            defer { interactiveRequests.removeValue(forKey: wireId) }
            if let response, response.canDeliver {
                let decision = response.value == .allowOnce ? "accept" : "decline"
                let delivered = await response.write {
                    await self.sendServerReply(id: wireId.jsonValue, key: "result", payload: ["decision": decision])
                }
                response.recordDelivery(delivered)
                if !delivered, gate.isAuthorized, !Task.isCancelled {
                    settleWithError(code: "codex_error", message: "Codex stopped accepting the permission response")
                }
            } else {
                await sendServerReply(id: wireId.jsonValue, key: "result", payload: ["decision": "decline"])
            }
        }
        interactiveRequests[wireId] = InteractiveRequest(gate: gate, task: task)
    }

    private func handlePairedQuestion(
        rawId: Any, params: [String: Any], turn: NativeInteractiveApprovalBroker.Turn
    ) async {
        guard let wireId = CodexPresetWireID(rawId) else {
            await sendServerReply(id: rawId, key: "error", payload: [
                "code": -32602, "message": "Unsupported user input request"
            ])
            return
        }
        guard pairedQuestion == nil, pendingQuestion == nil, matchesProviderThread(params),
              matchesProviderTurn(params["turnId"]), let request = CodexPresetInput(wireId: wireId, params: params) else {
            await rejectQuestion(wireId)
            return
        }
        guard let question = NativeInteractiveApprovalBroker.Question(
                title: request.question.title, prompt: request.question.prompt,
                choices: request.question.choices.map { .init(label: $0.label, detail: $0.detail) }
              ) else {
            if turn.isWindow, questionScope != nil { await handleUserInput(rawId: rawId, params: params) }
            else { await rejectQuestion(wireId) }
            return
        }
        offeredPresetDuringTurn = true
        let gate = NativeApprovalAuthorization()
        let validity = NativeCodexQuestionValidity()
        pairedQuestion = (wireId, validity)
        let task = Task {
            let response = await turn.askForDelivery(question, providerGate: gate) { [continuation] in
                _ = validity.present {
                    if case .terminated = continuation.yield(.questionPresented) { return false }
                    return true
                }
            }
            defer { response?.recordDelivery(false) }
            guard interactiveRequests[wireId] != nil, !settled, !Task.isCancelled else { return }
            defer { interactiveRequests.removeValue(forKey: wireId) }
            clearPairedQuestion(wireId)
            if let response, response.canDeliver {
                let answers = [request.providerQuestionId: ["answers": [response.value]]]
                let delivered = await response.write {
                    await self.sendServerReply(id: wireId.jsonValue, key: "result", payload: ["answers": answers])
                }
                response.recordDelivery(delivered)
                if !delivered, gate.isAuthorized, !Task.isCancelled {
                    settleWithError(code: "codex_error", message: "Codex stopped accepting the question response")
                }
            } else {
                await sendServerReply(id: wireId.jsonValue, key: "result", payload: ["answers": [:] as [String: Any]])
            }
        }
        interactiveRequests[wireId] = InteractiveRequest(gate: gate, task: task)
    }

    private func cancelInteractiveRequests() {
        for request in interactiveRequests.values { request.cancel() }
        interactiveRequests.removeAll()
        if let pairedQuestion { clearPairedQuestion(pairedQuestion.id) }
    }

    private func clearPairedQuestion(_ id: CodexPresetWireID) {
        guard let pairedQuestion, pairedQuestion.id == id else { return }
        pairedQuestion.validity.invalidate()
        self.pairedQuestion = nil
        if pairedQuestion.validity.wasPresented { continuation.yield(.questionResolved) }
    }

    private func handleUserInput(rawId: Any, params: [String: Any]) async {
        guard !settled else { return }
        guard let wireId = CodexPresetWireID(rawId) else {
            // An unparseable id still gets exactly one reply, like every other
            // server request in this coordinator; dropping it would leave the
            // provider waiting on a response that never comes.
            _ = await sendServerReply(
                id: rawId, key: "error",
                payload: ["code": -32602, "message": "Unsupported user input request"])
            return
        }
        guard let scope = questionScope, let generation = scope.generation, let attempt = scope.attempt else {
            await rejectQuestion(wireId, code: -32601)
            return
        }
        guard !presetIDs.contains(wireId) else { return }
        guard presetIDs.count < 256 else {
            await rejectQuestion(wireId)
            return
        }
        presetIDs.insert(wireId)
        guard pendingQuestion == nil, pairedQuestion == nil, matchesProviderThread(params),
              matchesProviderTurn(params["turnId"]),
              let request = CodexPresetInput(wireId: wireId, params: params)
        else {
            await rejectQuestion(wireId)
            return
        }

        offeredPresetDuringTurn = true
        let valid = NativeCodexQuestionValidity()
        let task = Task {
            let outcome = await scope.questions.ask(
                request.question, generation: generation, attempt: attempt, valid: valid
            ) { [continuation] in
                _ = continuation.yield(.questionPresented)
            }
            await finishQuestion(request, outcome: outcome)
        }
        pendingQuestion = PendingQuestion(wireId: wireId, valid: valid, task: task)
    }

    private func finishQuestion(_ request: CodexPresetInput, outcome: NativeMacPresetQuestions.Outcome) async {
        guard let pendingQuestion, pendingQuestion.wireId == request.wireId else { return }
        self.pendingQuestion?.awaitingChoice = false
        if pendingQuestion.valid.wasPresented { continuation.yield(.questionResolved) }
        defer {
            if self.pendingQuestion?.wireId == request.wireId { self.pendingQuestion = nil }
        }
        guard !settled, !Task.isCancelled, pendingQuestion.valid.ifActive({ true }) else { return }

        let answers: [String: [String: [String]]]
        switch outcome {
        case .selected(let label): answers = [request.providerQuestionId: ["answers": [label]]]
        case .timedOut: answers = [:]
        case .unavailable:
            await NativeCodexQuestionWrite.$validity.withValue(pendingQuestion.valid) {
                await rejectQuestion(request.wireId)
            }
            return
        }
        let sent = await NativeCodexQuestionWrite.$validity.withValue(pendingQuestion.valid) {
            await sendServerReply(id: request.wireId.jsonValue, key: "result", payload: ["answers": answers])
        }
        if !sent, !settled, !Task.isCancelled, self.pendingQuestion?.wireId == request.wireId,
           pendingQuestion.valid.ifActive({ true }) {
            settleWithError(code: "codex_error", message: "Codex stopped accepting the question response")
        }
    }

    func invalidateQuestion() {
        guard let pendingQuestion else { return }
        pendingQuestion.valid.invalidate()
        self.pendingQuestion = nil
        pendingQuestion.task.cancel()
        if pendingQuestion.awaitingChoice, pendingQuestion.valid.wasPresented { continuation.yield(.questionResolved) }
    }

    private func rejectQuestion(_ id: CodexPresetWireID, code: Int = -32602) async {
        let message = code == -32601 ? "User input is unavailable" : "Unsupported user input request"
        await sendServerReply(id: id.jsonValue, key: "error", payload: ["code": code, "message": message])
    }

    private func matchesProviderThread(_ params: [String: Any]) -> Bool {
        guard let codexThreadId, let candidate = params["threadId"] as? String else { return false }
        return candidate.utf8.elementsEqual(codexThreadId.utf8)
    }

    private func matchesProviderTurn(_ value: Any?) -> Bool {
        guard let providerTurnId, let candidate = value as? String else { return false }
        return candidate.utf8.elementsEqual(providerTurnId.utf8)
    }

    // Save only the terminal fields of a few early events.  A completion
    // can include the full conversation, which must not be retained here.
    private func holdEarlyCompletion(_ params: [String: Any]) {
        guard let turn = params["turn"] as? [String: Any],
              let id = Self.validProviderId(turn["id"]),
              params["turnId"] == nil || (params["turnId"] as? String)?.utf8.elementsEqual(id.utf8) == true
        else { return }
        let key = Data(id.utf8)
        guard earlyCompletions[key] == nil else { return }
        guard earlyCompletions.count < 8 else {
            settleWithError(code: "codex_error", message: "Too many pending turn completions.")
            failPendingRequests(EngineDriverError.protocolError(code: "codex_error", message: "Too many pending turn completions."))
            return
        }
        var detail: [String: Any] = ["id": id]
        if let status = turn["status"] as? String { detail["status"] = String(decoding: status.utf8.prefix(128), as: UTF8.self) }
        if let stop = turn["stopReason"] as? String { detail["stopReason"] = String(decoding: stop.utf8.prefix(512), as: UTF8.self) }
        if let error = turn["error"] as? [String: Any] {
            var reason: [String: Any] = [:]
            if let message = error["message"] as? String { reason["message"] = String(decoding: message.utf8.prefix(2_048), as: UTF8.self) }
            if let code = error["code"] as? Int { reason["code"] = code }
            detail["error"] = reason
        }
        if let usage = turn["usage"] as? [String: Any] {
            var counts: [String: Int] = [:]
            counts["inputTokens"] = (usage["inputTokens"] as? Int) ?? (usage["input_tokens"] as? Int)
            counts["outputTokens"] = (usage["outputTokens"] as? Int) ?? (usage["output_tokens"] as? Int)
            detail["usage"] = counts
        }
        earlyCompletions[key] = detail
    }

    private func reconcileEarlyCompletion() {
        defer { earlyCompletions.removeAll() }
        guard let providerTurnId, let turn = earlyCompletions[Data(providerTurnId.utf8)] else { return }
        handleNotification(msg: ["params": ["turn": turn]], method: "turn/completed")
    }

    private func recordTurnStartAcknowledgement(_ result: [String: Any]) {
        let turn = result["turn"] as? [String: Any]
        let nestedId = turn?["id"]
        let topLevelId = result["turnId"]
        let nestedTurnId = Self.validProviderId(nestedId)
        let topLevelTurnId = Self.validProviderId(topLevelId)
        guard result["turn"] == nil || turn != nil,
              nestedId == nil || nestedTurnId != nil,
              topLevelId == nil || topLevelTurnId != nil else { return }
        if let nestedTurnId, let topLevelTurnId, !nestedTurnId.utf8.elementsEqual(topLevelTurnId.utf8) { return }

        providerTurnId = nestedTurnId ?? topLevelTurnId
        turnStartAcknowledged = true
    }

    private static func validProviderId(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty, id.utf8.count <= 512,
              id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
        return id
    }

    private func matchesUsageScope(_ params: [String: Any], completionTurnId: Any? = nil) -> Bool {
        let threadId = params["threadId"]
        let turnId = params["turnId"]
        // Thread identifiers are opaque. Compare their original bytes, including spaces.
        if let threadId {
            guard let id = threadId as? String, !id.isEmpty, matchesProviderThread(params) else { return false }
        }
        // Legacy servers can report only the thread. Require a confirmed turn ID
        // when the thread is omitted, and check every identifier the frame supplies.
        guard turnStartAcknowledged, threadId != nil || turnId != nil || completionTurnId != nil,
              turnId == nil || matchesProviderTurn(turnId),
              completionTurnId == nil || matchesProviderTurn(completionTurnId) else { return false }
        return true
    }

    @discardableResult
    private func sendServerReply(id: Any, key: String, payload: [String: Any]) async -> Bool {
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, key: payload]
        guard let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return false }
        do {
            try NativeCodexQuestionWrite.checkIfScoped()
            try await session.writeStdinLine(json)
            return true
        } catch {
            return false
        }
    }

    private func handleNotification(msg: [String: Any], method: String, byteCount: Int = 0) {
        if method == "account/updated", checkedAccount { windowAttempt?.invalidate() }
        guard !settled else { return }
        // A previous turn can still send notifications during the resume handshake.
        if (pendingResume != nil || ((resumedThread || windowAttempt != nil) && turnStartRequestId == nil)) && method != "error" { return }
        let params = (msg["params"] as? [String: Any]) ?? [:]
        if method == "serverRequest/resolved" {
            if let wireId = CodexPresetWireID(params["requestId"]),
               params["threadId"] == nil || matchesProviderThread(params),
               params["turnId"] == nil || matchesProviderTurn(params["turnId"]),
               let request = interactiveRequests.removeValue(forKey: wireId) {
                request.cancel()
                clearPairedQuestion(wireId)
                return
            }
            // A missing threadId is not a mismatch: an older app-server omits
            // it, and the request id alone identifies the withdrawn question.
            guard let pendingQuestion, params["threadId"] == nil || matchesProviderThread(params),
                  CodexPresetWireID(params["requestId"]) == pendingQuestion.wireId,
                  params["turnId"] == nil || matchesProviderTurn(params["turnId"])
            else { return }
            invalidateQuestion()
            return
        }
        if scopedWindowTurn, method.hasPrefix("item/") {
            guard params["threadId"] == nil || matchesProviderThread(params),
                  Self.validProviderId(params["turnId"]) != nil else { return }
            if !turnStartResponseReceived {
                guard earlyWindowItems.count < 64, byteCount > 0, byteCount <= 262_144 - earlyWindowBytes else {
                    rejectUnconfirmedResume()
                    return
                }
                earlyWindowBytes += byteCount
                earlyWindowItems.append((method, params))
                return
            }
            guard matchesProviderTurn(params["turnId"]) else { return }
        }
        if (resumedThread || windowAttempt != nil) && method == "turn/completed" {
            if scopedWindowTurn {
                guard let turn = params["turn"] as? [String: Any], Self.validProviderId(turn["id"]) != nil,
                      let status = turn["status"] as? String, ["completed", "failed", "interrupted"].contains(status)
                else { return }
            }
            guard params["threadId"] == nil || matchesProviderThread(params) else { return }
            if !turnStartResponseReceived {
                holdEarlyCompletion(params)
                return
            }
            if params["turnId"] != nil, !matchesProviderTurn(params["turnId"]) { return }
        }
        let validateTurn = offeredPresetDuringTurn || ((resumedThread || approvalTurn != nil || windowAttempt != nil) && providerTurnId != nil)
        if validateTurn, method == "turn/completed" {
            // A missing identifier is not a mismatch: an older app-server omits
            // threadId, and the turn id exists only when turn/start reported
            // one.  Mirror the error guard below or the completion is dropped
            // and waitForTurnCompletion() never returns.
            guard params["threadId"] == nil || matchesProviderThread(params),
                  let turn = params["turn"] as? [String: Any],
                  turn["id"] == nil || matchesProviderTurn(turn["id"]) else { return }
        }

        if validateTurn, method == "error" {
            guard params["threadId"] == nil || matchesProviderThread(params),
                  params["turnId"] == nil || matchesProviderTurn(params["turnId"]) else { return }
        }

        // Filter out helper-thread notifications unless they are tool items, matching `server/drivers/codex.ts`.
        if let notifiedThread = params["threadId"] as? String,
           !notifiedThread.isEmpty,
           let currentThread = codexThreadId,
           notifiedThread != currentThread {
            return
        }

        switch method {
        case "item/agentMessage/delta":
            if let delta = params["delta"] as? String, !delta.isEmpty {
                sawStreamDelta = true
                continuation.yield(.textDelta(delta))
            }

        case "item/reasoning/textDelta", "item/reasoning/summaryTextDelta":
            if let delta = params["delta"] as? String, !delta.isEmpty {
                continuation.yield(.reasoningDelta(delta))
            }

        case "item/started":
            guard let item = params["item"] as? [String: Any],
                  let title = Self.toolTitle(for: item) else {
                break
            }
            let itemId = (item["id"] as? String) ?? "item-\(nextId)"
            let inputDict = Self.extractItemInput(from: item)
            let argsJSON = ClaudeStreamRunner.canonicalJSONString(from: inputDict)
            continuation.yield(.toolCall(id: itemId, name: title, argumentsJSON: argsJSON))

        case "item/completed":
            guard let item = params["item"] as? [String: Any],
                  let itemType = item["type"] as? String else {
                break
            }
            if itemType == "agentMessage" {
                if let text = item["text"] as? String,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !sawStreamDelta {
                        continuation.yield(.textDelta(text))
                    }
                    sawStreamDelta = false
                }
            } else if Self.toolTitle(for: item) != nil {
                let itemId = (item["id"] as? String) ?? "item"
                let status = (item["status"] as? String) ?? "completed"
                let isError = (status == "failed" || status == "declined")
                let rawOut = item["aggregatedOutput"] ?? item["output"] ?? item["result"] ?? item["error"]
                let outputText: String
                if let str = rawOut as? String {
                    outputText = str
                } else if let dict = rawOut as? [String: Any], let msg = dict["message"] as? String {
                    outputText = msg
                } else if rawOut != nil {
                    outputText = ClaudeStreamRunner.canonicalJSONString(from: rawOut)
                } else {
                    outputText = ""
                }
                continuation.yield(.toolResult(id: itemId, output: outputText, isError: isError))
            }

        case "thread/tokenUsage/updated":
            guard matchesUsageScope(params) else { return }
            let tokenUsage = params["tokenUsage"] as? [String: Any]
            let usageSource = (tokenUsage?["last"] as? [String: Any]) ?? (tokenUsage?["total"] as? [String: Any])
            if let usageSource {
                if let input = usageSource["inputTokens"] as? Int {
                    trackedInputTokens = input
                }
                if let output = usageSource["outputTokens"] as? Int {
                    trackedOutputTokens = output
                }
            }

        case "turn/completed":
            let turnObj = (params["turn"] as? [String: Any]) ?? [:]
            let status = (turnObj["status"] as? String) ?? "completed"
            if matchesUsageScope(params, completionTurnId: turnObj["id"]),
               let usage = turnObj["usage"] as? [String: Any] {
                if let input = (usage["inputTokens"] as? Int) ?? (usage["input_tokens"] as? Int) {
                    trackedInputTokens = input
                }
                if let output = (usage["outputTokens"] as? Int) ?? (usage["output_tokens"] as? Int) {
                    trackedOutputTokens = output
                }
            }
            if status == "completed" {
                if turnObj["status"] as? String != "completed" || !turnStartAcknowledged || !matchesProviderTurn(turnObj["id"]) {
                    windowAttempt?.invalidate()
                } else if let codexThreadId, let providerTurnId {
                    windowAttempt?.confirm(account: windowAccountProof, providerID: codexThreadId, turnID: providerTurnId)
                }
                invalidateQuestion()
                cancelInteractiveRequests()
                settled = true
                let stopReason = (turnObj["stopReason"] as? String) ?? "completed"
                continuation.yield(.completed(
                    stopReason: stopReason,
                    inputTokens: trackedInputTokens,
                    outputTokens: trackedOutputTokens
                ))
                resumeCompletionWaiters()
            } else {
                let errObj = turnObj["error"] as? [String: Any]
                let reason = (errObj?["message"] as? String) ?? status
                let code = Self.mapCodexErrorCode(code: errObj?["code"] as? Int, message: reason)
                settleWithError(code: code, message: reason)
            }

        case "error":
            let errObj = params["error"] as? [String: Any]
            let message = (params["message"] as? String) ?? (errObj?["message"] as? String) ?? "Codex error"
            let code = Self.mapCodexErrorCode(code: errObj?["code"] as? Int, message: message)
            settleWithError(code: code, message: message)
            failPendingRequests(EngineDriverError.protocolError(code: code, message: message))

        default:
            break
        }
    }

    private static func toolTitle(for item: [String: Any]) -> String? {
        guard let type = item["type"] as? String else { return nil }
        switch type {
        case "commandExecution":
            return (item["command"] as? String) ?? "shell"
        case "fileChange":
            return "edit"
        case "mcpToolCall":
            return (item["tool"] as? String) ?? (item["name"] as? String) ?? "mcp"
        case "webSearch":
            return "web_search"
        case "collabAgentToolCall":
            if (item["tool"] as? String) == "spawnAgent" {
                return "spawn_agent"
            }
            return nil
        default:
            return nil
        }
    }

    private static func extractItemInput(from item: [String: Any]) -> [String: Any] {
        var filtered: [String: Any] = [:]
        for (key, value) in item where !CodexAppServerRunner.itemOutcomeFields.contains(key) {
            filtered[key] = value
        }
        return filtered
    }

    private static func extractIntId(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String, let intVal = Int(str) { return intVal }
        return nil
    }

    private static func mapCodexErrorCode(code: Int?, message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("unknown model") || lower.contains("model_not_found") || lower.contains("model is not supported") {
            return "unknown_model"
        }
        if lower.contains("no rollout found for thread id") {
            return "resume_failed"
        }
        if lower.contains("not logged in") || lower.contains("unauthorized") || lower.contains("invalid_api_key") {
            return "auth_required"
        }
        if lower.contains("rate limit") || lower.contains("429") {
            return "rate_limited"
        }
        return code.map { "rpc_\($0)" } ?? "codex_error"
    }
}
