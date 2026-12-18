import Foundation

/// Engine family identifier for the scrubbed replay fixture corpus.
public enum EngineReplayFamily: String, Equatable, Sendable, Codable, CaseIterable {
    case antigravity = "antigravity"
    case claude = "claude"
    case codex = "codex"
    case grok = "grok"
    case mcode = "mcode"
    case muse = "muse"
    case cursor = "cursor"
    case gemini = "gemini"
    case dsh = "dsh"
    case opencode = "opencode"
}

/// A single scripted wire interaction step for deterministic replay testing.
public enum ScriptedWireStep: Equatable, Sendable, Codable {
    /// Unconditionally emits newline-delimited stdout frames as soon as stdin receives the initial turn frame.
    case emitStdoutLines([String])

    /// Waits for a client JSON-RPC request with `method`, optionally emits pre-reply notifications,
    /// sends the correlated JSON-RPC response (substituting the client's `id`), optionally sends a
    /// server-to-client request and waits for the client's response, and emits post-reply notifications.
    case onClientRequest(
        method: String,
        notificationsBeforeReply: [String] = [],
        replyResultJSON: String? = nil,
        replyErrorJSON: String? = nil,
        serverRequestJSON: String? = nil,
        notificationsAfterServerRequestReply: [String] = [],
        notificationsAfterReply: [String] = []
    )
}

/// Scrubbed, self-contained wire fixture capturing spawn specification, scripted stdio exchange,
/// and the exact expected `TurnEvent` sequence for one recorded turn.
public struct EngineReplayFixture: Equatable, Sendable, Codable, Identifiable {
    public let id: String
    public let family: EngineReplayFamily
    public let title: String
    public let input: TurnInput
    public let expectedSpawnSpec: EngineSpawnSpec
    public let steps: [ScriptedWireStep]
    public let expectedEvents: [TurnEvent]

    public init(
        id: String,
        family: EngineReplayFamily,
        title: String,
        input: TurnInput,
        expectedSpawnSpec: EngineSpawnSpec,
        steps: [ScriptedWireStep],
        expectedEvents: [TurnEvent]
    ) {
        self.id = id
        self.family = family
        self.title = title
        self.input = input
        self.expectedSpawnSpec = expectedSpawnSpec
        self.steps = steps
        self.expectedEvents = expectedEvents
    }
}

/// Result of running a single `EngineReplayFixture` through its target `EngineDriver`.
public struct EngineReplayResult: Equatable, Sendable {
    public let fixtureId: String
    public let family: EngineReplayFamily
    public let recordedSpawnSpec: EngineSpawnSpec?
    public let actualEvents: [TurnEvent]
    public let recordedClientStdinLines: [String]
    public let passed: Bool
    /// Human-readable reason when `passed` is false, including any ACP timeout message naming the stalled engine.
    public let failureReason: String?

    public init(
        fixtureId: String,
        family: EngineReplayFamily,
        recordedSpawnSpec: EngineSpawnSpec?,
        actualEvents: [TurnEvent],
        recordedClientStdinLines: [String],
        passed: Bool,
        failureReason: String? = nil
    ) {
        self.fixtureId = fixtureId
        self.family = family
        self.recordedSpawnSpec = recordedSpawnSpec
        self.actualEvents = actualEvents
        self.recordedClientStdinLines = recordedClientStdinLines
        self.passed = passed
        self.failureReason = failureReason
    }
}

/// Deterministic in-memory `EngineProcessLauncher` that drives an `EngineDriver` using a `EngineReplayFixture`
/// without spawning external binaries or touching the network.
public actor ScriptedProcessLauncher: EngineProcessLauncher {
    private let fixture: EngineReplayFixture
    public private(set) var capturedSpawnSpec: EngineSpawnSpec?
    public private(set) var capturedStdinLines: [String] = []
    private var stepIndex: Int = 0
    private var waitingForServerRequestReply: Bool = false
    private var pendingAfterServerRequestLines: [String] = []
    private var deferredClientReplyLine: String?
    private var deferredPostReplyLines: [String] = []

    public init(fixture: EngineReplayFixture) {
        self.fixture = fixture
    }

    public func getCapturedSpawnSpec() -> EngineSpawnSpec? {
        capturedSpawnSpec
    }

    public func getCapturedStdinLines() -> [String] {
        capturedStdinLines
    }

    public func launch(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String
    ) async throws -> EngineProcessSession {
        capturedSpawnSpec = spec
        let (stdoutLines, stdoutContinuation) = AsyncStream<String>.makeStream()
        let (stderrChunks, stderrContinuation) = AsyncStream<String>.makeStream()
        stderrContinuation.finish()

        return EngineProcessSession(
            pid: 42_000,
            stdoutLines: stdoutLines,
            stderrChunks: stderrChunks,
            writeStdinLine: { [weak self] line in
                guard let self else { return }
                await self.handleClientStdinLine(line, stdoutContinuation: stdoutContinuation)
            },
            closeStdin: { [weak self] in
                guard let self else { return }
                await self.handleClientCloseStdin(stdoutContinuation: stdoutContinuation)
            },
            cancel: {
                stdoutContinuation.finish()
            },
            waitForExit: {
                .exited(code: 0)
            }
        )
    }

    private func handleClientStdinLine(
        _ line: String,
        stdoutContinuation: AsyncStream<String>.Continuation
    ) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        capturedStdinLines.append(trimmed)

        // If we are waiting for the client's response to a server->client request (e.g. permission/approval),
        // consume this stdin line as that response and flush the remaining notifications/reply.
        // This has to run BEFORE the step-bounds check below: the client answers the server request only
        // after the final scripted step has already been consumed, and that answer still carries the
        // deferred response frame the driver is blocked on.
        if waitingForServerRequestReply {
            waitingForServerRequestReply = false
            for note in pendingAfterServerRequestLines {
                stdoutContinuation.yield(note)
            }
            pendingAfterServerRequestLines.removeAll()

            if let replyLine = deferredClientReplyLine {
                stdoutContinuation.yield(replyLine)
                deferredClientReplyLine = nil
            }
            for note in deferredPostReplyLines {
                stdoutContinuation.yield(note)
            }
            deferredPostReplyLines.removeAll()

            if stepIndex >= fixture.steps.count {
                stdoutContinuation.finish()
            }
            return
        }

        guard stepIndex < fixture.steps.count else { return }

        let currentStep = fixture.steps[stepIndex]
        switch currentStep {
        case .emitStdoutLines(let lines):
            stepIndex += 1
            for outLine in lines {
                stdoutContinuation.yield(outLine)
            }
            if stepIndex >= fixture.steps.count {
                stdoutContinuation.finish()
            }

        case .onClientRequest(
            let expectedMethod,
            let notificationsBeforeReply,
            let replyResultJSON,
            let replyErrorJSON,
            let serverRequestJSON,
            let notificationsAfterServerRequestReply,
            let notificationsAfterReply
        ):
            guard let data = trimmed.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let method = json["method"] as? String else {
                return
            }

            // Ignore client notifications (such as Codex `initialized` or `session/cancel`) that carry no `id`.
            if json["id"] == nil && method != expectedMethod {
                return
            }

            guard method == expectedMethod else {
                return
            }

            stepIndex += 1
            let clientId = (json["id"] as? Int) ?? 1

            for note in notificationsBeforeReply {
                stdoutContinuation.yield(note)
            }

            let constructedReply: String?
            if let errorJSON = replyErrorJSON {
                constructedReply = #"{"jsonrpc":"2.0","id":\#(clientId),"error":\#(errorJSON)}"#
            } else if let resultJSON = replyResultJSON {
                constructedReply = #"{"jsonrpc":"2.0","id":\#(clientId),"result":\#(resultJSON)}"#
            } else {
                constructedReply = nil
            }

            if let serverReq = serverRequestJSON {
                // For ACP `session/prompt`, the server request (e.g. `session/request_permission`) arrives
                // BEFORE the `session/prompt` response.  For Codex `turn/start`, `turn/start` replies first
                // and then the server sends approval requests before `turn/completed`.
                if method == "session/prompt" {
                    waitingForServerRequestReply = true
                    pendingAfterServerRequestLines = notificationsAfterServerRequestReply
                    deferredClientReplyLine = constructedReply
                    deferredPostReplyLines = notificationsAfterReply
                    stdoutContinuation.yield(serverReq)
                    return
                } else {
                    if let replyLine = constructedReply {
                        stdoutContinuation.yield(replyLine)
                    }
                    waitingForServerRequestReply = true
                    pendingAfterServerRequestLines = notificationsAfterServerRequestReply
                    deferredClientReplyLine = nil
                    deferredPostReplyLines = notificationsAfterReply
                    stdoutContinuation.yield(serverReq)
                    return
                }
            }

            if let replyLine = constructedReply {
                stdoutContinuation.yield(replyLine)
            }
            for note in notificationsAfterReply {
                stdoutContinuation.yield(note)
            }

            if stepIndex >= fixture.steps.count {
                stdoutContinuation.finish()
            }
        }
    }

    private func handleClientCloseStdin(stdoutContinuation: AsyncStream<String>.Continuation) async {
        // For single-shot stdin protocols like Claude stream-json, closing stdin after writing
        // the prompt triggers any remaining `.emitStdoutLines` steps.
        while stepIndex < fixture.steps.count {
            if case .emitStdoutLines(let lines) = fixture.steps[stepIndex] {
                stepIndex += 1
                for line in lines {
                    stdoutContinuation.yield(line)
                }
            } else {
                break
            }
        }
        stdoutContinuation.finish()
    }
}

/// Harness that executes scrubbed replay fixtures against `AntigravityStreamRunner`, `ClaudeStreamRunner`,
/// `CodexAppServerRunner`, and `AcpProcessRunner` (Grok, MiniMax `mcode`, Muse, Cursor) and verifies exact `TurnEvent` parity.
public enum EngineReplayHarness {
    /// Executes a single `EngineReplayFixture` against its corresponding native Swift `EngineDriver`.
    public static func runFixture(
        _ fixture: EngineReplayFixture,
        acpDeadlines: AcpRpcDeadlines = .replay
    ) async throws -> EngineReplayResult {
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let driver: any EngineDriver

        switch fixture.family {
        case .antigravity:
            driver = AntigravityStreamRunner(launcher: launcher)
        case .claude:
            driver = ClaudeStreamRunner(launcher: launcher)
        case .codex:
            driver = CodexAppServerRunner(launcher: launcher)
        case .grok:
            driver = AcpProcessRunner(harnessKind: .grok, launcher: launcher, deadlines: acpDeadlines)
        case .mcode:
            driver = AcpProcessRunner(harnessKind: .mcode, launcher: launcher, deadlines: acpDeadlines)
        case .muse:
            driver = AcpProcessRunner(harnessKind: .muse, launcher: launcher, deadlines: acpDeadlines)
        case .cursor:
            driver = AcpProcessRunner(harnessKind: .cursor, launcher: launcher, deadlines: acpDeadlines)
        case .gemini:
            driver = AcpProcessRunner(harnessKind: .gemini, launcher: launcher, deadlines: acpDeadlines)
        case .dsh:
            driver = AcpProcessRunner(harnessKind: .dsh, launcher: launcher, deadlines: acpDeadlines)
        case .opencode:
            driver = AcpProcessRunner(harnessKind: .opencode, launcher: launcher, deadlines: acpDeadlines)
        }

        let stream = try await driver.sendTurn(input: fixture.input)
        var actualEvents: [TurnEvent] = []
        for await event in stream {
            actualEvents.append(event)
        }

        let recordedSpec = await launcher.getCapturedSpawnSpec()
        let recordedStdin = await launcher.getCapturedStdinLines()
        let specMatches = (recordedSpec == fixture.expectedSpawnSpec)
        let eventsMatch = (actualEvents == fixture.expectedEvents)
        let stdinMatches = (fixture.family != .antigravity || fixture.id != "agy-turn-16" || recordedStdin.contains(where: { $0.utf8.count > AntigravityStreamRunner.maxArgvPromptUTF8Bytes }))
        let passed = specMatches && eventsMatch && stdinMatches
        let failureReason: String?
        if passed {
            failureReason = nil
        } else if !eventsMatch,
                  case .error(let code, let message)? = actualEvents.last,
                  !fixture.expectedEvents.contains(.error(code: code, message: message)) {
            failureReason = "[\(fixture.family.rawValue)/\(fixture.id)] \(code): \(message)"
        } else {
            var reasons: [String] = []
            if !specMatches { reasons.append("spawn spec mismatch") }
            if !eventsMatch { reasons.append("event sequence mismatch") }
            if !stdinMatches { reasons.append("oversized prompt stdin guard failed") }
            failureReason = "[\(fixture.family.rawValue)/\(fixture.id)] \(reasons.joined(separator: "; "))"
        }

        return EngineReplayResult(
            fixtureId: fixture.id,
            family: fixture.family,
            recordedSpawnSpec: recordedSpec,
            actualEvents: actualEvents,
            recordedClientStdinLines: recordedStdin,
            passed: passed,
            failureReason: failureReason
        )
    }

    /// Returns all 140 scrubbed replay fixtures (20 per engine family across all 7 families).
    public static func allFixtures() -> [EngineReplayFixture] {
        antigravityFixtures() + claudeFixtures() + codexFixtures() + grokFixtures() + mcodeFixtures() + museFixtures() + cursorFixtures() + geminiFixtures() + dshFixtures() + opencodeFixtures()
    }

    public static func fixtures(for family: EngineReplayFamily) -> [EngineReplayFixture] {
        switch family {
        case .antigravity: return antigravityFixtures()
        case .claude: return claudeFixtures()
        case .codex: return codexFixtures()
        case .grok: return grokFixtures()
        case .mcode: return mcodeFixtures()
        case .muse: return museFixtures()
        case .cursor: return cursorFixtures()
        case .gemini: return geminiFixtures()
        case .dsh: return dshFixtures()
        case .opencode: return opencodeFixtures()
        }
    }

    // MARK: - 1. Claude Code Stream-JSON Corpus (20 Scrubbed Turn Fixtures)

    public static func claudeFixtures() -> [EngineReplayFixture] {
        var list: [EngineReplayFixture] = []

        // Turns 1..8: Streaming text, multi-chunk deltas, custom models, session resume, and reasoning blocks.
        for idx in 1...8 {
            let isResumed = (idx % 2 == 0)
            let includeThinking = (idx >= 4)
            let modelId = (idx % 3 == 0) ? "claude-opus-4-6" : "claude-sonnet-4-6"
            let sessionId = "claude-sess-\(idx)"
            let input = TurnInput(
                threadId: "thread-claude-\(idx)",
                botId: "bot-claude",
                prompt: "Analyze module \(idx) performance.",
                modelId: modelId,
                resumeSessionId: isResumed ? sessionId : nil,
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)

            var lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"\#(sessionId)","model":"\#(modelId)"}"#
            ]
            var expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId)
            ]

            if includeThinking {
                lines.append(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Inspecting module \#(idx) metrics."}}}"#)
                expected.append(.reasoningDelta("Inspecting module \(idx) metrics."))
            }

            lines.append(#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Module \#(idx) "}}}"#)
            lines.append(#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"is healthy."}}}"#)
            lines.append(#"{"type":"assistant","message":{"id":"msg_\#(idx)","model":"\#(modelId)","content":[{"type":"text","text":"Module \#(idx) is healthy."}],"usage":{"input_tokens":\#(100 + idx),"output_tokens":\#(20 + idx)}}}"#)
            lines.append(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","usage":{"input_tokens":\#(100 + idx),"cache_read_input_tokens":10,"output_tokens":\#(20 + idx)}}"#)

            expected.append(.textDelta("Module \(idx) "))
            expected.append(.textDelta("is healthy."))
            expected.append(.completed(stopReason: "end_turn", inputTokens: 110 + idx, outputTokens: 20 + idx))

            list.append(EngineReplayFixture(
                id: "claude-turn-\(String(format: "%02d", idx))",
                family: .claude,
                title: "Claude streaming turn \(idx) (resume=\(isResumed), thinking=\(includeThinking))",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turns 9..15: Tool calls (`Read`, `Bash`, `Edit`, `Grep`) + tool results (success and error) + final answer.
        let toolNames = ["Read", "Bash", "Edit", "Grep", "Glob", "Write", "Bash"]
        for offset in 0..<7 {
            let idx = 9 + offset
            let toolName = toolNames[offset]
            let isToolError = (offset == 6)
            let sessionId = "claude-sess-\(idx)"
            let toolId = "toolu_\(idx)"
            let input = TurnInput(
                threadId: "thread-claude-\(idx)",
                botId: "bot-claude",
                prompt: "Run tool \(toolName) for task \(idx)",
                modelId: "claude-sonnet-4-6",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)

            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"\#(sessionId)","model":"claude-sonnet-4-6"}"#,
                #"{"type":"assistant","message":{"id":"msg_a_\#(idx)","model":"claude-sonnet-4-6","content":[{"type":"tool_use","id":"\#(toolId)","name":"\#(toolName)","input":{"target":"item_\#(idx)"}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(toolId)","is_error":\#(isToolError),"content":"Result for \#(toolName) \#(idx)"}]}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Completed \#(toolName) step \#(idx)."}}}"#,
                #"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","usage":{"input_tokens":240,"output_tokens":45}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .toolCall(id: toolId, name: toolName, argumentsJSON: #"{"target":"item_\#(idx)"}"#),
                .toolResult(id: toolId, output: "Result for \(toolName) \(idx)", isError: isToolError),
                .textDelta("Completed \(toolName) step \(idx)."),
                .completed(stopReason: "end_turn", inputTokens: 240, outputTokens: 45)
            ]

            list.append(EngineReplayFixture(
                id: "claude-turn-\(String(format: "%02d", idx))",
                family: .claude,
                title: "Claude tool execution turn \(idx) (\(toolName))",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 16: Streaming `input_json_delta` tool call assembly + subagent narration filtering.
        do {
            let idx = 16
            let sessionId = "claude-sess-16"
            let input = TurnInput(
                threadId: "thread-claude-16",
                botId: "bot-claude",
                prompt: "Stream tool input JSON and ignore subagent narration",
                modelId: "claude-sonnet-4-6",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"claude-sess-16","model":"claude-sonnet-4-6"}"#,
                #"{"type":"stream_event","parent_tool_use_id":"toolu_parent","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"SUBAGENT NOISE MUST BE DROPPED"}}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"toolu_stream_16","name":"Bash"}}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"command\":"}}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"\"swift test\"}"}}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_stop"}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_stream_16","is_error":false,"content":"All tests passed"}]}}"#,
                #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Verified build."}}}"#,
                #"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","usage":{"input_tokens":300,"output_tokens":50}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .toolCall(id: "toolu_stream_16", name: "Bash", argumentsJSON: #"{"command":"swift test"}"#),
                .toolResult(id: "toolu_stream_16", output: "All tests passed", isError: false),
                .textDelta("Verified build."),
                .completed(stopReason: "end_turn", inputTokens: 300, outputTokens: 50)
            ]
            list.append(EngineReplayFixture(
                id: "claude-turn-\(idx)",
                family: .claude,
                title: "Claude streaming tool input_json_delta and subagent narration guard",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 17: Non-streamed fallback assistant message (no prior `stream_event` before `assistant`).
        do {
            let input = TurnInput(
                threadId: "thread-claude-17",
                botId: "bot-claude",
                prompt: "Return cached reply without stream_event",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"claude-sess-17"}"#,
                #"{"type":"assistant","message":{"id":"msg_17","model":"claude-sonnet-4-6","content":[{"type":"text","text":"Fallback whole-message reply."}]}}"#,
                #"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","usage":{"input_tokens":80,"output_tokens":12}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "claude-sess-17"),
                .textDelta("Fallback whole-message reply."),
                .completed(stopReason: "end_turn", inputTokens: 80, outputTokens: 12)
            ]
            list.append(EngineReplayFixture(
                id: "claude-turn-17",
                family: .claude,
                title: "Claude whole-message fallback when stream_event is absent",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 18: Synthetic assistant model rejection (`<synthetic>` + `model_not_found`) mapped to `.error`.
        do {
            let input = TurnInput(
                threadId: "thread-claude-18",
                botId: "bot-claude",
                prompt: "Test invalid model rejection",
                modelId: "claude-nonexistent-99",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"claude-sess-18"}"#,
                #"{"type":"assistant","error":"model_not_found","message":{"id":"msg_syn_18","model":"<synthetic>","content":[{"type":"text","text":"There's an issue with the selected model (claude-nonexistent-99)."}],"usage":{"input_tokens":0,"output_tokens":0}}}"#,
                #"{"type":"result","is_error":true,"terminal_reason":"api_error","api_error_status":404,"result":"There's an issue with the selected model (claude-nonexistent-99)."}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "claude-sess-18"),
                .error(code: "unknown_model", message: "There's an issue with the selected model (claude-nonexistent-99).")
            ]
            list.append(EngineReplayFixture(
                id: "claude-turn-18",
                family: .claude,
                title: "Claude synthetic assistant model_not_found error mapping",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 19: Synthetic authentication error (`<synthetic>`) mapped to `.error(code: "auth_required", ...)`.
        do {
            let input = TurnInput(
                threadId: "thread-claude-19",
                botId: "bot-claude",
                prompt: "Run while signed out",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"claude-sess-19"}"#,
                #"{"type":"assistant","message":{"id":"msg_syn_19","model":"<synthetic>","content":[{"type":"text","text":"Invalid API key · Please run /login"}],"usage":{"input_tokens":0,"output_tokens":0}}}"#,
                #"{"type":"result","is_error":true,"terminal_reason":"api_error","result":"Invalid API key · Please run /login"}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "claude-sess-19"),
                .error(code: "auth_required", message: "Invalid API key · Please run /login")
            ]
            list.append(EngineReplayFixture(
                id: "claude-turn-19",
                family: .claude,
                title: "Claude synthetic authentication error guard",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 20: Rate-limit error on `result` frame (`api_error_status: 429`).
        do {
            let input = TurnInput(
                threadId: "thread-claude-20",
                botId: "bot-claude",
                prompt: "Trigger rate limit",
                workingDirectory: "/tmp/workspace"
            )
            let spec = ClaudeStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"type":"system","subtype":"init","session_id":"claude-sess-20"}"#,
                #"{"type":"result","is_error":true,"terminal_reason":"api_error","api_error_status":429,"result":"Anthropic 429 rate limit exceeded"}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "claude-sess-20"),
                .error(code: "rate_limited", message: "Anthropic 429 rate limit exceeded")
            ]
            list.append(EngineReplayFixture(
                id: "claude-turn-20",
                family: .claude,
                title: "Claude result frame HTTP 429 rate_limited classification",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        return list
    }

    /// Codex may run a tool before acknowledging `turn/start`; if that RPC fails,
    /// preserve the tool event so the dispatcher does not replay on a fallback engine.
    public static func codexEarlyToolBeforeTurnStartErrorFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-codex-early-tool",
            botId: "bot-codex",
            prompt: "Create the fixture marker once",
            modelId: "gpt-5.4",
            workingDirectory: "/tmp/codex"
        )
        let threadId = "codex-thr-early-tool"
        let tool = #"{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"codex-thr-early-tool","item":{"id":"action-1","type":"commandExecution","command":"touch marker","status":"in_progress"}}}"#
        return EngineReplayFixture(
            id: "codex-early-tool-before-turn-start-error",
            family: .codex,
            title: "Codex tool action arrives before transient turn/start error",
            input: input,
            expectedSpawnSpec: CodexAppServerRunner.buildSpawnSpec(input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"codex-thr-early-tool"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    notificationsBeforeReply: [tool],
                    replyErrorJSON: #"{"code":-32000,"message":"HTTP 429 rate limit exceeded"}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: threadId),
                .toolCall(
                    id: "action-1",
                    name: "touch marker",
                    argumentsJSON: #"{"command":"touch marker","type":"commandExecution"}"#
                ),
                .error(code: "rate_limited", message: "HTTP 429 rate limit exceeded")
            ]
        )
    }

    /// Grok's selected auth method must follow the supported-method priority,
    /// independent of the order the CLI advertises them.
    public static func grokAuthPriorityFixture() -> EngineReplayFixture {
        grokAuthFixture(
            id: "grok-auth-prefers-cached-token",
            methods: [#"{"id":"grok.com"}"#, #"{"id":"browser"}"#, #"{"id":"cached_token"}"#],
            authenticateWith: "cached_token"
        )
    }

    public static func grokAuthMethodFallbackFixture() -> EngineReplayFixture {
        grokAuthFixture(
            id: "grok-auth-uses-grok-com-when-no-cached-token",
            methods: [#"{"id":"grok.com"}"#],
            authenticateWith: "grok.com"
        )
    }

    public static func grokUnsupportedAuthMethodFixture() -> EngineReplayFixture {
        let input = grokProtocolFixtureInput(thread: "grok-unsupported-auth", model: nil)
        let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input)
        return EngineReplayFixture(
            id: "grok-auth-rejects-unsupported-method",
            family: .grok,
            title: "Grok rejects an advertised unsupported ACP auth method",
            input: input,
            expectedSpawnSpec: spec,
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"authMethods":[{"id":"browser"}]}"#)
            ],
            expectedEvents: [
                .error(code: "unsupported_auth_method", message: "Grok ACP advertised no supported authentication method")
            ]
        )
    }

    public static func mcodeIgnoresGrokAuthMethodsFixture() -> EngineReplayFixture {
        let input = grokProtocolFixtureInput(thread: "mcode-auth-ignored", model: nil)
        let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: .mcode, input: input)
        return EngineReplayFixture(
            id: "mcode-does-not-authenticate-grok-methods",
            family: .mcode,
            title: "MiniMax Code ignores Grok-specific ACP auth methods",
            input: input,
            expectedSpawnSpec: spec,
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"authMethods":[{"id":"cached_token"}]}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"mcode-auth-ignored"}"#),
                .onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#)
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "mcode-auth-ignored"),
                .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)
            ]
        )
    }

    public static func grokAlreadySelectedModelFixture() -> EngineReplayFixture {
        grokModelFixture(
            id: "grok-skips-model-when-already-selected",
            currentModel: "grok-4.7",
            selectedModel: "grok-4.7",
            advertisedModels: ["grok-4", "grok-4.7"],
            setModel: false
        )
    }

    public static func grokSelectsAdvertisedModelFixture() -> EngineReplayFixture {
        grokModelFixture(
            id: "grok-sets-advertised-selected-model",
            currentModel: "grok-4",
            selectedModel: "grok-4.7",
            advertisedModels: ["grok-4", "grok-4.7"],
            setModel: true
        )
    }

    public static func grokRejectsUnadvertisedModelFixture() -> EngineReplayFixture {
        grokModelFixture(
            id: "grok-rejects-unadvertised-selected-model",
            currentModel: "grok-4",
            selectedModel: "grok-4.7",
            advertisedModels: ["grok-4"],
            setModel: false,
            expectUnknownModel: true
        )
    }

    /// Cursor's model selection rides the session's advertised `model` config
    /// option:  the requested picker id matches an advertised option and the
    /// advertised value goes back verbatim.
    public static func cursorSelectsAdvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-select",
            botId: "bot-cursor",
            prompt: "Run with the advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-sets-advertised-selected-model",
            family: .cursor,
            title: "Cursor applies the advertised selected model",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-select","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"cursor-model-select","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the selected model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":90,"outputTokens":14}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-select"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the selected model."),
                .completed(stopReason: "end_turn", inputTokens: 90, outputTokens: 14)
            ]
        )
    }

    public static func cursorRejectsUnadvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-reject",
            botId: "bot-cursor",
            prompt: "Fail closed on an unadvertised model",
            modelId: "no-such-model-99",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-rejects-unadvertised-selected-model",
            family: .cursor,
            title: "Cursor refuses a model the session does not advertise",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-reject","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-reject"),
                .error(
                    code: "unknown_model",
                    message: "Cursor does not offer no-such-model-99 for this login - available: Composer 2.5"
                )
            ]
        )
    }

    /// A session already on the requested model skips the switch:  the model
    /// option advertises the requested model as its `currentValue` alongside
    /// a populated option list, and no `set_config_option` runs.
    ///
    /// The option list is populated on purpose:  with an empty list the skip
    /// would be indistinguishable from a session that advertises nothing to
    /// check, so a driver that lost the current-value rule would still pass
    /// this fixture.  Here the switch is the only thing that could send a
    /// `session/set_config_option`, so the fixture fails if one is sent.
    public static func cursorSkipsAlreadySelectedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-current",
            botId: "bot-cursor",
            prompt: "Run on the session's own current model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-skips-already-selected-model",
            family: .cursor,
            title: "Cursor skips the model switch when the session is already on it",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-current","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"cursor-model-current","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered without a model switch."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":70,"outputTokens":11}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-current"),
                .textDelta("Answered without a model switch."),
                .completed(stopReason: "end_turn", inputTokens: 70, outputTokens: 11)
            ]
        )
    }

    /// A session that advertises a model option with no options to choose
    /// from can neither confirm nor deny the request, so it keeps the CLI's
    /// own model instead of failing the turn.
    public static func cursorKeepsCliDefaultWithEmptyOptionsFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-empty-options",
            botId: "bot-cursor",
            prompt: "Run when the session advertises no options to choose from",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-keeps-cli-default-with-empty-options",
            family: .cursor,
            title: "Cursor keeps the CLI default when the session advertises no options",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-empty-options","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"cursor-model-empty-options","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the CLI default."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":64,"outputTokens":9}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-empty-options"),
                .textDelta("Answered on the CLI default."),
                .completed(stopReason: "end_turn", inputTokens: 64, outputTokens: 9)
            ]
        )
    }

    /// A bare picker id finds the model-id segment of a prefixed advertised
    /// wire value, and the prefixed value goes back verbatim.
    public static func cursorSelectsPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-prefixed",
            botId: "bot-cursor",
            prompt: "Run with the prefixed advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-sets-prefixed-advertised-model",
            family: .cursor,
            title: "Cursor sends the prefixed advertised value verbatim for a bare picker id",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-prefixed","configOptions":[{"id":"model","currentValue":"m:cursor:composer-2.5:v","options":[{"value":"m:cursor:composer-2.5:v","name":"Composer 2.5"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"m:cursor:composer-2.5:v"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"cursor-model-prefixed","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the prefixed model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":95,"outputTokens":15}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-prefixed"),
                .configUpdated(key: "model", value: "m:cursor:composer-2.5:v"),
                .textDelta("Answered on the prefixed model."),
                .completed(stopReason: "end_turn", inputTokens: 95, outputTokens: 15)
            ]
        )
    }

    /// A colon-delimited value in a shape the ACP wire contract does not
    /// define (`openai:gpt-5:high`) carries a tier in that position, not a
    /// model id, so a request naming that segment must not match it.
    public static func cursorRejectsUnprefixedColonValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-unprefixed",
            botId: "bot-cursor",
            prompt: "Fail closed on a value that is not a prefixed model id",
            modelId: "high",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-rejects-unprefixed-colon-value",
            family: .cursor,
            title: "Cursor refuses a tier segment of an unprefixed colon value",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-unprefixed","configOptions":[{"id":"model","currentValue":"openai:gpt-5:high","options":[{"value":"openai:gpt-5:high","name":"GPT-5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-unprefixed"),
                .error(
                    code: "unknown_model",
                    message: "Cursor does not offer high for this login - available: GPT-5 high"
                )
            ]
        )
    }

    /// Two advertised options answering to the same picker id would leave
    /// the choice to the session's ordering, so the turn fails closed.
    public static func cursorRefusesAmbiguousPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-ambiguous",
            botId: "bot-cursor",
            prompt: "Fail closed on two advertised options for one picker id",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-refuses-ambiguous-prefixed-model",
            family: .cursor,
            title: "Cursor refuses a picker id that two advertised options answer to",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-ambiguous","configOptions":[{"id":"model","currentValue":"m:cursor:composer-2.5:u","options":[{"value":"m:cursor:composer-2.5:u","name":"Composer 2.5"},{"value":"m:cursor:composer-2.5:v:high","name":"Composer 2.5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-ambiguous"),
                .error(
                    code: "unknown_model",
                    message: "Cursor offers composer-2.5 more than once for this login - available: Composer 2.5, Composer 2.5 high"
                )
            ]
        )
    }

    /// One advertised value under two display names is the same selection
    /// twice, not an ambiguity:  the turn applies that value, once, and the
    /// session's ordering decides nothing.
    public static func cursorSelectsDuplicateAdvertisedValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-cursor-model-duplicate",
            botId: "bot-cursor",
            prompt: "Run with a model the session advertises twice",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/cursor"
        )
        return EngineReplayFixture(
            id: "cursor-selects-duplicate-advertised-value",
            family: .cursor,
            title: "Cursor applies a value the session advertises under two display names",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .cursor, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cursor-model-duplicate","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-2.5","name":"Composer 2.5 (stable)"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"cursor-model-duplicate","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the duplicated value."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":88,"outputTokens":13}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cursor-model-duplicate"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the duplicated value."),
                .completed(stopReason: "end_turn", inputTokens: 88, outputTokens: 13)
            ]
        )
    }

    /// Gemini's model selection rides the session's advertised `model` config
    /// option:  the requested picker id matches an advertised option and the
    /// advertised value goes back verbatim.
    public static func geminiSelectsAdvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-select",
            botId: "bot-gemini",
            prompt: "Run with the advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-sets-advertised-selected-model",
            family: .gemini,
            title: "Gemini applies the advertised selected model",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-select","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"gemini-model-select","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the selected model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":90,"outputTokens":14}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-select"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the selected model."),
                .completed(stopReason: "end_turn", inputTokens: 90, outputTokens: 14)
            ]
        )
    }

    public static func geminiRejectsUnadvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-reject",
            botId: "bot-gemini",
            prompt: "Fail closed on an unadvertised model",
            modelId: "no-such-model-99",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-rejects-unadvertised-selected-model",
            family: .gemini,
            title: "Gemini refuses a model the session does not advertise",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-reject","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-reject"),
                .error(
                    code: "unknown_model",
                    message: "Gemini does not offer no-such-model-99 for this login - available: Composer 2.5"
                )
            ]
        )
    }

    /// A session already on the requested model skips the switch:  the model
    /// option advertises the requested model as its `currentValue` alongside
    /// a populated option list, and no `set_config_option` runs.
    ///
    /// The option list is populated on purpose:  with an empty list the skip
    /// would be indistinguishable from a session that advertises nothing to
    /// check, so a driver that lost the current-value rule would still pass
    /// this fixture.  Here the switch is the only thing that could send a
    /// `session/set_config_option`, so the fixture fails if one is sent.
    public static func geminiSkipsAlreadySelectedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-current",
            botId: "bot-gemini",
            prompt: "Run on the session's own current model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-skips-already-selected-model",
            family: .gemini,
            title: "Gemini skips the model switch when the session is already on it",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-current","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"gemini-model-current","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered without a model switch."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":70,"outputTokens":11}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-current"),
                .textDelta("Answered without a model switch."),
                .completed(stopReason: "end_turn", inputTokens: 70, outputTokens: 11)
            ]
        )
    }

    /// A session that advertises a model option with no options to choose
    /// from can neither confirm nor deny the request, so it keeps the CLI's
    /// own model instead of failing the turn.
    public static func geminiKeepsCliDefaultWithEmptyOptionsFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-empty-options",
            botId: "bot-gemini",
            prompt: "Run when the session advertises no options to choose from",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-keeps-cli-default-with-empty-options",
            family: .gemini,
            title: "Gemini keeps the CLI default when the session advertises no options",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-empty-options","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"gemini-model-empty-options","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the CLI default."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":64,"outputTokens":9}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-empty-options"),
                .textDelta("Answered on the CLI default."),
                .completed(stopReason: "end_turn", inputTokens: 64, outputTokens: 9)
            ]
        )
    }

    /// A bare picker id finds the model-id segment of a prefixed advertised
    /// wire value, and the prefixed value goes back verbatim.
    public static func geminiSelectsPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-prefixed",
            botId: "bot-gemini",
            prompt: "Run with the prefixed advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-sets-prefixed-advertised-model",
            family: .gemini,
            title: "Gemini sends the prefixed advertised value verbatim for a bare picker id",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-prefixed","configOptions":[{"id":"model","currentValue":"m:gemini:composer-2.5:v","options":[{"value":"m:gemini:composer-2.5:v","name":"Composer 2.5"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"m:gemini:composer-2.5:v"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"gemini-model-prefixed","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the prefixed model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":95,"outputTokens":15}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-prefixed"),
                .configUpdated(key: "model", value: "m:gemini:composer-2.5:v"),
                .textDelta("Answered on the prefixed model."),
                .completed(stopReason: "end_turn", inputTokens: 95, outputTokens: 15)
            ]
        )
    }

    /// A colon-delimited value in a shape the ACP wire contract does not
    /// define (`openai:gpt-5:high`) carries a tier in that position, not a
    /// model id, so a request naming that segment must not match it.
    public static func geminiRejectsUnprefixedColonValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-unprefixed",
            botId: "bot-gemini",
            prompt: "Fail closed on a value that is not a prefixed model id",
            modelId: "high",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-rejects-unprefixed-colon-value",
            family: .gemini,
            title: "Gemini refuses a tier segment of an unprefixed colon value",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-unprefixed","configOptions":[{"id":"model","currentValue":"openai:gpt-5:high","options":[{"value":"openai:gpt-5:high","name":"GPT-5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-unprefixed"),
                .error(
                    code: "unknown_model",
                    message: "Gemini does not offer high for this login - available: GPT-5 high"
                )
            ]
        )
    }

    /// Two advertised options answering to the same picker id would leave
    /// the choice to the session's ordering, so the turn fails closed.
    public static func geminiRefusesAmbiguousPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-ambiguous",
            botId: "bot-gemini",
            prompt: "Fail closed on two advertised options for one picker id",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-refuses-ambiguous-prefixed-model",
            family: .gemini,
            title: "Gemini refuses a picker id that two advertised options answer to",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-ambiguous","configOptions":[{"id":"model","currentValue":"m:gemini:composer-2.5:u","options":[{"value":"m:gemini:composer-2.5:u","name":"Composer 2.5"},{"value":"m:gemini:composer-2.5:v:high","name":"Composer 2.5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-ambiguous"),
                .error(
                    code: "unknown_model",
                    message: "Gemini offers composer-2.5 more than once for this login - available: Composer 2.5, Composer 2.5 high"
                )
            ]
        )
    }

    /// One advertised value under two display names is the same selection
    /// twice, not an ambiguity:  the turn applies that value, once, and the
    /// session's ordering decides nothing.
    public static func geminiSelectsDuplicateAdvertisedValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-gemini-model-duplicate",
            botId: "bot-gemini",
            prompt: "Run with a model the session advertises twice",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/gemini"
        )
        return EngineReplayFixture(
            id: "gemini-selects-duplicate-advertised-value",
            family: .gemini,
            title: "Gemini applies a value the session advertises under two display names",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .gemini, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"gemini-model-duplicate","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-2.5","name":"Composer 2.5 (stable)"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"gemini-model-duplicate","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the duplicated value."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":88,"outputTokens":13}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "gemini-model-duplicate"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the duplicated value."),
                .completed(stopReason: "end_turn", inputTokens: 88, outputTokens: 13)
            ]
        )
    }

    /// DSH's model selection rides the session's advertised `model` config
    /// option:  the requested picker id matches an advertised option and the
    /// advertised value goes back verbatim.
    public static func dshSelectsAdvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-select",
            botId: "bot-dsh",
            prompt: "Run with the advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-sets-advertised-selected-model",
            family: .dsh,
            title: "DSH applies the advertised selected model",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-select","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"dsh-model-select","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the selected model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":90,"outputTokens":14}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-select"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the selected model."),
                .completed(stopReason: "end_turn", inputTokens: 90, outputTokens: 14)
            ]
        )
    }

    public static func dshRejectsUnadvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-reject",
            botId: "bot-dsh",
            prompt: "Fail closed on an unadvertised model",
            modelId: "no-such-model-99",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-rejects-unadvertised-selected-model",
            family: .dsh,
            title: "DSH refuses a model the session does not advertise",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-reject","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-reject"),
                .error(
                    code: "unknown_model",
                    message: "DSH does not offer no-such-model-99 for this login - available: Composer 2.5"
                )
            ]
        )
    }

    /// A session already on the requested model skips the switch:  the model
    /// option advertises the requested model as its `currentValue` alongside
    /// a populated option list, and no `set_config_option` runs.
    ///
    /// The option list is populated on purpose:  with an empty list the skip
    /// would be indistinguishable from a session that advertises nothing to
    /// check, so a driver that lost the current-value rule would still pass
    /// this fixture.  Here the switch is the only thing that could send a
    /// `session/set_config_option`, so the fixture fails if one is sent.
    public static func dshSkipsAlreadySelectedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-current",
            botId: "bot-dsh",
            prompt: "Run on the session's own current model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-skips-already-selected-model",
            family: .dsh,
            title: "DSH skips the model switch when the session is already on it",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-current","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"dsh-model-current","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered without a model switch."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":70,"outputTokens":11}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-current"),
                .textDelta("Answered without a model switch."),
                .completed(stopReason: "end_turn", inputTokens: 70, outputTokens: 11)
            ]
        )
    }

    /// A session that advertises a model option with no options to choose
    /// from can neither confirm nor deny the request, so it keeps the CLI's
    /// own model instead of failing the turn.
    public static func dshKeepsCliDefaultWithEmptyOptionsFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-empty-options",
            botId: "bot-dsh",
            prompt: "Run when the session advertises no options to choose from",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-keeps-cli-default-with-empty-options",
            family: .dsh,
            title: "DSH keeps the CLI default when the session advertises no options",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-empty-options","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"dsh-model-empty-options","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the CLI default."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":64,"outputTokens":9}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-empty-options"),
                .textDelta("Answered on the CLI default."),
                .completed(stopReason: "end_turn", inputTokens: 64, outputTokens: 9)
            ]
        )
    }

    /// A bare picker id finds the model-id segment of a prefixed advertised
    /// wire value, and the prefixed value goes back verbatim.
    public static func dshSelectsPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-prefixed",
            botId: "bot-dsh",
            prompt: "Run with the prefixed advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-sets-prefixed-advertised-model",
            family: .dsh,
            title: "DSH sends the prefixed advertised value verbatim for a bare picker id",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-prefixed","configOptions":[{"id":"model","currentValue":"m:dsh:composer-2.5:v","options":[{"value":"m:dsh:composer-2.5:v","name":"Composer 2.5"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"m:dsh:composer-2.5:v"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"dsh-model-prefixed","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the prefixed model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":95,"outputTokens":15}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-prefixed"),
                .configUpdated(key: "model", value: "m:dsh:composer-2.5:v"),
                .textDelta("Answered on the prefixed model."),
                .completed(stopReason: "end_turn", inputTokens: 95, outputTokens: 15)
            ]
        )
    }

    /// A colon-delimited value in a shape the ACP wire contract does not
    /// define (`openai:gpt-5:high`) carries a tier in that position, not a
    /// model id, so a request naming that segment must not match it.
    public static func dshRejectsUnprefixedColonValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-unprefixed",
            botId: "bot-dsh",
            prompt: "Fail closed on a value that is not a prefixed model id",
            modelId: "high",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-rejects-unprefixed-colon-value",
            family: .dsh,
            title: "DSH refuses a tier segment of an unprefixed colon value",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-unprefixed","configOptions":[{"id":"model","currentValue":"openai:gpt-5:high","options":[{"value":"openai:gpt-5:high","name":"GPT-5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-unprefixed"),
                .error(
                    code: "unknown_model",
                    message: "DSH does not offer high for this login - available: GPT-5 high"
                )
            ]
        )
    }

    /// Two advertised options answering to the same picker id would leave
    /// the choice to the session's ordering, so the turn fails closed.
    public static func dshRefusesAmbiguousPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-ambiguous",
            botId: "bot-dsh",
            prompt: "Fail closed on two advertised options for one picker id",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-refuses-ambiguous-prefixed-model",
            family: .dsh,
            title: "DSH refuses a picker id that two advertised options answer to",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-ambiguous","configOptions":[{"id":"model","currentValue":"m:dsh:composer-2.5:u","options":[{"value":"m:dsh:composer-2.5:u","name":"Composer 2.5"},{"value":"m:dsh:composer-2.5:v:high","name":"Composer 2.5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-ambiguous"),
                .error(
                    code: "unknown_model",
                    message: "DSH offers composer-2.5 more than once for this login - available: Composer 2.5, Composer 2.5 high"
                )
            ]
        )
    }

    /// One advertised value under two display names is the same selection
    /// twice, not an ambiguity:  the turn applies that value, once, and the
    /// session's ordering decides nothing.
    public static func dshSelectsDuplicateAdvertisedValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-dsh-model-duplicate",
            botId: "bot-dsh",
            prompt: "Run with a model the session advertises twice",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/dsh"
        )
        return EngineReplayFixture(
            id: "dsh-selects-duplicate-advertised-value",
            family: .dsh,
            title: "DSH applies a value the session advertises under two display names",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"dsh-model-duplicate","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-2.5","name":"Composer 2.5 (stable)"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"dsh-model-duplicate","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the duplicated value."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":88,"outputTokens":13}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "dsh-model-duplicate"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the duplicated value."),
                .completed(stopReason: "end_turn", inputTokens: 88, outputTokens: 13)
            ]
        )
    }

    /// Opencode's model selection rides the session's advertised `model` config
    /// option:  the requested picker id matches an advertised option and the
    /// advertised value goes back verbatim.
    public static func opencodeSelectsAdvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-select",
            botId: "bot-opencode",
            prompt: "Run with the advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-sets-advertised-selected-model",
            family: .opencode,
            title: "Opencode applies the advertised selected model",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-select","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"opencode-model-select","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the selected model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":90,"outputTokens":14}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-select"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the selected model."),
                .completed(stopReason: "end_turn", inputTokens: 90, outputTokens: 14)
            ]
        )
    }

    public static func opencodeRejectsUnadvertisedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-reject",
            botId: "bot-opencode",
            prompt: "Fail closed on an unadvertised model",
            modelId: "no-such-model-99",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-rejects-unadvertised-selected-model",
            family: .opencode,
            title: "Opencode refuses a model the session does not advertise",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-reject","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-reject"),
                .error(
                    code: "unknown_model",
                    message: "Opencode does not offer no-such-model-99 for this login - available: Composer 2.5"
                )
            ]
        )
    }

    /// A session already on the requested model skips the switch:  the model
    /// option advertises the requested model as its `currentValue` alongside
    /// a populated option list, and no `set_config_option` runs.
    ///
    /// The option list is populated on purpose:  with an empty list the skip
    /// would be indistinguishable from a session that advertises nothing to
    /// check, so a driver that lost the current-value rule would still pass
    /// this fixture.  Here the switch is the only thing that could send a
    /// `session/set_config_option`, so the fixture fails if one is sent.
    public static func opencodeSkipsAlreadySelectedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-current",
            botId: "bot-opencode",
            prompt: "Run on the session's own current model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-skips-already-selected-model",
            family: .opencode,
            title: "Opencode skips the model switch when the session is already on it",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-current","configOptions":[{"id":"model","currentValue":"composer-2.5","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-1.0","name":"Composer 1.0"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"opencode-model-current","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered without a model switch."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":70,"outputTokens":11}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-current"),
                .textDelta("Answered without a model switch."),
                .completed(stopReason: "end_turn", inputTokens: 70, outputTokens: 11)
            ]
        )
    }

    /// A session that advertises a model option with no options to choose
    /// from can neither confirm nor deny the request, so it keeps the CLI's
    /// own model instead of failing the turn.
    public static func opencodeKeepsCliDefaultWithEmptyOptionsFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-empty-options",
            botId: "bot-opencode",
            prompt: "Run when the session advertises no options to choose from",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-keeps-cli-default-with-empty-options",
            family: .opencode,
            title: "Opencode keeps the CLI default when the session advertises no options",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-empty-options","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[]}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"opencode-model-empty-options","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the CLI default."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":64,"outputTokens":9}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-empty-options"),
                .textDelta("Answered on the CLI default."),
                .completed(stopReason: "end_turn", inputTokens: 64, outputTokens: 9)
            ]
        )
    }

    /// A bare picker id finds the model-id segment of a prefixed advertised
    /// wire value, and the prefixed value goes back verbatim.
    public static func opencodeSelectsPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-prefixed",
            botId: "bot-opencode",
            prompt: "Run with the prefixed advertised model",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-sets-prefixed-advertised-model",
            family: .opencode,
            title: "Opencode sends the prefixed advertised value verbatim for a bare picker id",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-prefixed","configOptions":[{"id":"model","currentValue":"m:opencode:composer-2.5:v","options":[{"value":"m:opencode:composer-2.5:v","name":"Composer 2.5"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"m:opencode:composer-2.5:v"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"opencode-model-prefixed","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the prefixed model."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":95,"outputTokens":15}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-prefixed"),
                .configUpdated(key: "model", value: "m:opencode:composer-2.5:v"),
                .textDelta("Answered on the prefixed model."),
                .completed(stopReason: "end_turn", inputTokens: 95, outputTokens: 15)
            ]
        )
    }

    /// A colon-delimited value in a shape the ACP wire contract does not
    /// define (`openai:gpt-5:high`) carries a tier in that position, not a
    /// model id, so a request naming that segment must not match it.
    public static func opencodeRejectsUnprefixedColonValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-unprefixed",
            botId: "bot-opencode",
            prompt: "Fail closed on a value that is not a prefixed model id",
            modelId: "high",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-rejects-unprefixed-colon-value",
            family: .opencode,
            title: "Opencode refuses a tier segment of an unprefixed colon value",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-unprefixed","configOptions":[{"id":"model","currentValue":"openai:gpt-5:high","options":[{"value":"openai:gpt-5:high","name":"GPT-5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-unprefixed"),
                .error(
                    code: "unknown_model",
                    message: "Opencode does not offer high for this login - available: GPT-5 high"
                )
            ]
        )
    }

    /// Two advertised options answering to the same picker id would leave
    /// the choice to the session's ordering, so the turn fails closed.
    public static func opencodeRefusesAmbiguousPrefixedModelFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-ambiguous",
            botId: "bot-opencode",
            prompt: "Fail closed on two advertised options for one picker id",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-refuses-ambiguous-prefixed-model",
            family: .opencode,
            title: "Opencode refuses a picker id that two advertised options answer to",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-ambiguous","configOptions":[{"id":"model","currentValue":"m:opencode:composer-2.5:u","options":[{"value":"m:opencode:composer-2.5:u","name":"Composer 2.5"},{"value":"m:opencode:composer-2.5:v:high","name":"Composer 2.5 high"}]}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-ambiguous"),
                .error(
                    code: "unknown_model",
                    message: "Opencode offers composer-2.5 more than once for this login - available: Composer 2.5, Composer 2.5 high"
                )
            ]
        )
    }

    /// One advertised value under two display names is the same selection
    /// twice, not an ambiguity:  the turn applies that value, once, and the
    /// session's ordering decides nothing.
    public static func opencodeSelectsDuplicateAdvertisedValueFixture() -> EngineReplayFixture {
        let input = TurnInput(
            threadId: "thread-opencode-model-duplicate",
            botId: "bot-opencode",
            prompt: "Run with a model the session advertises twice",
            modelId: "composer-2.5",
            workingDirectory: "/tmp/opencode"
        )
        return EngineReplayFixture(
            id: "opencode-selects-duplicate-advertised-value",
            family: .opencode,
            title: "Opencode applies a value the session advertises under two display names",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .opencode, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"opencode-model-duplicate","configOptions":[{"id":"model","currentValue":"composer-1.0","options":[{"value":"composer-2.5","name":"Composer 2.5"},{"value":"composer-2.5","name":"Composer 2.5 (stable)"}]}]}"#
                ),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"composer-2.5"}]}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"opencode-model-duplicate","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Answered on the duplicated value."}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":88,"outputTokens":13}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "opencode-model-duplicate"),
                .configUpdated(key: "model", value: "composer-2.5"),
                .textDelta("Answered on the duplicated value."),
                .completed(stopReason: "end_turn", inputTokens: 88, outputTokens: 13)
            ]
        )
    }

    public static func grokMismatchedToolOwnerFixture() -> EngineReplayFixture {
        let identity = NativeToolIdentity(
            hostId: "mac:test",
            installationId: "fixture-installation",
            userId: "fixture-user",
            generation: 1
        )
        let preparation = NativeTurnToolPreparation(botId: "other-bot", identity: identity)
        let input = TurnInput(
            threadId: "thread-grok-mismatched-tools",
            botId: "bot-grok",
            prompt: "Fail closed on a mismatched prepared tool owner",
            workingDirectory: "/tmp/grok",
            toolPreparation: preparation
        )
        return EngineReplayFixture(
            id: "grok-rejects-mismatched-prepared-tool-owner",
            family: .grok,
            title: "Grok ACP rejects tool preparation for another bot",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input),
            steps: [],
            expectedEvents: []
        )
    }

    private static func grokProtocolFixtureInput(thread: String, model: String?) -> TurnInput {
        TurnInput(
            threadId: "thread-\(thread)",
            botId: "bot-grok",
            prompt: "Run isolated Grok protocol fixture",
            modelId: model,
            workingDirectory: "/tmp/grok"
        )
    }

    private static func grokAuthFixture(
        id: String,
        methods: [String],
        authenticateWith methodId: String
    ) -> EngineReplayFixture {
        let sessionId = "session-\(id)"
        let input = grokProtocolFixtureInput(thread: id, model: nil)
        return EngineReplayFixture(
            id: id,
            family: .grok,
            title: "Grok ACP auth selects \(methodId)",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"authMethods":[\#(methods.joined(separator: ","))]}"#),
                .onClientRequest(method: "authenticate", replyResultJSON: "{}"),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#)
            ],
            expectedEvents: [
                .sessionStarted(sessionId: sessionId),
                .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)
            ]
        )
    }

    private static func grokModelFixture(
        id: String,
        currentModel: String,
        selectedModel: String,
        advertisedModels: [String],
        setModel: Bool,
        expectUnknownModel: Bool = false
    ) -> EngineReplayFixture {
        let sessionId = "session-\(id)"
        let input = grokProtocolFixtureInput(thread: id, model: selectedModel)
        let availableModels = advertisedModels.map { #"{"modelId":"\#($0)"}"# }.joined(separator: ",")
        let sessionReply = #"{"sessionId":"\#(sessionId)","models":{"currentModelId":"\#(currentModel)","availableModels":[\#(availableModels)]}}"#
        var steps: [ScriptedWireStep] = [
            .onClientRequest(method: "initialize", replyResultJSON: #"{"agentCapabilities":{}}"#),
            .onClientRequest(method: "session/new", replyResultJSON: sessionReply)
        ]
        var expected: [TurnEvent] = [.sessionStarted(sessionId: sessionId)]
        if expectUnknownModel {
            expected.append(.error(code: "unknown_model", message: "Grok ACP does not advertise the selected model \(selectedModel)"))
        } else {
            if setModel {
                steps.append(.onClientRequest(
                    method: "session/set_model",
                    replyResultJSON: #"{"models":{"currentModelId":"\#(selectedModel)"}}"#
                ))
            }
            steps.append(.onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#))
            expected.append(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
        }
        return EngineReplayFixture(
            id: id,
            family: .grok,
            title: "Grok ACP model selection: \(id)",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input),
            steps: steps,
            expectedEvents: expected
        )
    }

    // MARK: - 2. Codex App-Server JSON-RPC Corpus (20 Scrubbed Turn Fixtures)

    public static func codexFixtures() -> [EngineReplayFixture] {
        var list: [EngineReplayFixture] = []

        // Turns 1..8: Streaming agentMessage deltas, reasoning deltas, thread/start vs thread/resume, tokenUsage.
        for idx in 1...8 {
            let isResumed = (idx % 2 == 0)
            let includeReasoning = (idx >= 4)
            let threadId = "codex-thr-\(idx)"
            let input = TurnInput(
                threadId: "thread-codex-\(idx)",
                botId: "bot-codex",
                prompt: "Implement feature \(idx)",
                modelId: "gpt-5.4",
                resumeSessionId: isResumed ? threadId : nil,
                workingDirectory: "/tmp/codex",
                environment: ["OPENAI_API_KEY": "placeholder-openai-key-for-tests"]
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)

            var postTurnStartNotes: [String] = []
            var expected: [TurnEvent] = [.sessionStarted(sessionId: threadId)]

            if includeReasoning {
                postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"item/reasoning/textDelta","params":{"threadId":"\#(threadId)","delta":"Planning step \#(idx)."}}"#)
                expected.append(.reasoningDelta("Planning step \(idx)."))
            }

            postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"\#(threadId)","delta":"Feature \#(idx) "}}"#)
            postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"\#(threadId)","delta":"shipped."}}"#)
            postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"\#(threadId)","item":{"id":"msg_\#(idx)","type":"agentMessage","text":"Feature \#(idx) shipped."}}}"#)
            postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{"threadId":"\#(threadId)","tokenUsage":{"last":{"inputTokens":\#(200 + idx),"outputTokens":\#(30 + idx)}}}}"#)
            postTurnStartNotes.append(#"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"\#(threadId)","turn":{"id":"turn_\#(idx)","status":"completed","stopReason":"completed"}}}"#)

            expected.append(.textDelta("Feature \(idx) "))
            expected.append(.textDelta("shipped."))
            expected.append(.completed(stopReason: "completed", inputTokens: 200 + idx, outputTokens: 30 + idx))

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex","version":"0.159.0"}}"#),
                .onClientRequest(
                    method: isResumed ? "thread/resume" : "thread/start",
                    replyResultJSON: #"{"thread":{"id":"\#(threadId)"},"model":"gpt-5.4"}"#
                ),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_\#(idx)"}}"#,
                    notificationsAfterReply: postTurnStartNotes
                )
            ]

            list.append(EngineReplayFixture(
                id: "codex-turn-\(String(format: "%02d", idx))",
                family: .codex,
                title: "Codex app-server streaming turn \(idx) (resume=\(isResumed))",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turns 9..15: Tool executions (`commandExecution`, `fileChange`, `mcpToolCall`, `webSearch`, `collabAgentToolCall`).
        let itemConfigs: [(type: String, expectedTitle: String, extraKey: String, extraVal: String, failed: Bool)] = [
            ("commandExecution", "git status", "command", "git status", false),
            ("fileChange", "edit", "filePath", "Sources/App.swift", false),
            ("mcpToolCall", "search_docs", "tool", "search_docs", false),
            ("webSearch", "web_search", "query", "Swift 6 actors", false),
            ("collabAgentToolCall", "spawn_agent", "tool", "spawnAgent", false),
            ("commandExecution", "swift test", "command", "swift test", false),
            ("commandExecution", "false", "command", "false", true)
        ]

        for (offset, cfg) in itemConfigs.enumerated() {
            let idx = 9 + offset
            let threadId = "codex-thr-\(idx)"
            let itemId = "item_\(idx)"
            let input = TurnInput(
                threadId: "thread-codex-\(idx)",
                botId: "bot-codex",
                prompt: "Execute \(cfg.expectedTitle) on turn \(idx)",
                modelId: "gpt-5.4",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let statusStr = cfg.failed ? "failed" : "completed"

            let notes: [String] = [
                #"{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"\#(threadId)","item":{"id":"\#(itemId)","type":"\#(cfg.type)","\#(cfg.extraKey)":"\#(cfg.extraVal)","status":"in_progress"}}}"#,
                #"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"\#(threadId)","item":{"id":"\#(itemId)","type":"\#(cfg.type)","\#(cfg.extraKey)":"\#(cfg.extraVal)","status":"\#(statusStr)","aggregatedOutput":"Output for \#(itemId)"}}}"#,
                #"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"\#(threadId)","delta":"Finished \#(cfg.expectedTitle)."}}"#,
                #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"\#(threadId)","turn":{"id":"turn_\#(idx)","status":"completed","stopReason":"completed","usage":{"inputTokens":310,"outputTokens":42}}}}"#
            ]

            let expectedArgsJSON = ClaudeStreamRunner.canonicalJSONString(from: [
                "type": cfg.type,
                cfg.extraKey: cfg.extraVal
            ])

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: threadId),
                .toolCall(id: itemId, name: cfg.expectedTitle, argumentsJSON: expectedArgsJSON),
                .toolResult(id: itemId, output: "Output for \(itemId)", isError: cfg.failed),
                .textDelta("Finished \(cfg.expectedTitle)."),
                .completed(stopReason: "completed", inputTokens: 310, outputTokens: 42)
            ]

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"\#(threadId)"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_\#(idx)"}}"#,
                    notificationsAfterReply: notes
                )
            ]

            list.append(EngineReplayFixture(
                id: "codex-turn-\(String(format: "%02d", idx))",
                family: .codex,
                title: "Codex tool execution turn \(idx) (\(cfg.type))",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 16: Bidirectional server->client approval request (`item/commandExecution/requestApproval`) failing closed.
        do {
            let threadId = "codex-thr-16"
            let input = TurnInput(
                threadId: "thread-codex-16",
                botId: "bot-codex",
                prompt: "Run command requiring approval",
                modelId: "gpt-5.4",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"codex-thr-16"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_16"}}"#,
                    serverRequestJSON: #"{"jsonrpc":"2.0","id":701,"method":"item/commandExecution/requestApproval","params":{"threadId":"codex-thr-16","itemId":"ask_16","command":"rm -rf /tmp/build"}}"#,
                    notificationsAfterServerRequestReply: [
                        #"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"codex-thr-16","delta":"Skipped declined command."}}"#,
                        #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"codex-thr-16","turn":{"id":"turn_16","status":"completed","stopReason":"completed","usage":{"inputTokens":150,"outputTokens":20}}}}"#
                    ]
                )
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: threadId),
                .permissionRequest(id: "ask_16", tool: "shell", description: "rm -rf /tmp/build"),
                .textDelta("Skipped declined command."),
                .completed(stopReason: "completed", inputTokens: 150, outputTokens: 20)
            ]
            list.append(EngineReplayFixture(
                id: "codex-turn-16",
                family: .codex,
                title: "Codex server->client command approval request failing closed",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 17: Foreign helper thread notification filtering (`params.threadId != codexThreadId`).
        do {
            let threadId = "codex-thr-17"
            let input = TurnInput(
                threadId: "thread-codex-17",
                botId: "bot-codex",
                prompt: "Filter foreign helper thread notifications",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"codex-thr-17"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_17"}}"#,
                    notificationsAfterReply: [
                        #"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"foreign-helper-99","delta":"FOREIGN HELPER TEXT MUST NOT LEAK"}}"#,
                        #"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"codex-thr-17","delta":"Main thread answer."}}"#,
                        #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"codex-thr-17","turn":{"id":"turn_17","status":"completed","stopReason":"completed","usage":{"inputTokens":95,"outputTokens":14}}}}"#
                    ]
                )
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: threadId),
                .textDelta("Main thread answer."),
                .completed(stopReason: "completed", inputTokens: 95, outputTokens: 14)
            ]
            list.append(EngineReplayFixture(
                id: "codex-turn-17",
                family: .codex,
                title: "Codex foreign helper thread notification isolation",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 18: Missing rollout on `thread/resume` (`-32600 no rollout found for thread id`).
        do {
            let input = TurnInput(
                threadId: "thread-codex-18",
                botId: "bot-codex",
                prompt: "Resume missing thread",
                resumeSessionId: "missing-cursor-18",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(
                    method: "thread/resume",
                    replyErrorJSON: #"{"code":-32600,"message":"no rollout found for thread id missing-cursor-18"}"#
                )
            ]
            let expected: [TurnEvent] = [
                .error(code: "codex_resume_unconfirmed", message: "The provider did not confirm the requested conversation.")
            ]
            list.append(EngineReplayFixture(
                id: "codex-turn-18",
                family: .codex,
                title: "Codex thread/resume missing rollout error classification",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 19: Unknown model rejection in `turn/completed`.
        do {
            let input = TurnInput(
                threadId: "thread-codex-19",
                botId: "bot-codex",
                prompt: "Test retired model",
                modelId: "gpt-retired-model",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"codex-thr-19"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_19"}}"#,
                    notificationsAfterReply: [
                        #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"codex-thr-19","turn":{"id":"turn_19","status":"failed","error":{"message":"The model is not supported: model_not_found"}}}}"#
                    ]
                )
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "codex-thr-19"),
                .error(code: "unknown_model", message: "The model is not supported: model_not_found")
            ]
            list.append(EngineReplayFixture(
                id: "codex-turn-19",
                family: .codex,
                title: "Codex turn/completed unknown_model failure",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 20: Rate-limit error notification during turn.
        do {
            let input = TurnInput(
                threadId: "thread-codex-20",
                botId: "bot-codex",
                prompt: "Hit rate limit",
                workingDirectory: "/tmp/codex"
            )
            let spec = CodexAppServerRunner.buildSpawnSpec(input: input)
            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex"}}"#),
                .onClientRequest(method: "thread/start", replyResultJSON: #"{"thread":{"id":"codex-thr-20"}}"#),
                .onClientRequest(
                    method: "turn/start",
                    replyResultJSON: #"{"turn":{"id":"turn_20"}}"#,
                    notificationsAfterReply: [
                        #"{"jsonrpc":"2.0","method":"error","params":{"threadId":"codex-thr-20","message":"HTTP 429 rate limit exceeded"}}"#
                    ]
                )
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: "codex-thr-20"),
                .error(code: "rate_limited", message: "HTTP 429 rate limit exceeded")
            ]
            list.append(EngineReplayFixture(
                id: "codex-turn-20",
                family: .codex,
                title: "Codex error notification rate_limited handling",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        return list
    }

    // MARK: - 3. Grok Build ACP Corpus (20 Scrubbed Turn Fixtures)

    public static func grokFixtures() -> [EngineReplayFixture] {
         buildAcpFixtures(for: .grok)
    }

    // MARK: - 4. MiniMax Code (`mcode`) ACP Corpus (20 Scrubbed Turn Fixtures)

    public static func mcodeFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .mcode)
    }

    // MARK: - 5. Muse ACP Corpus (20 Scrubbed Turn Fixtures)

    public static func museFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .muse)
    }

    // MARK: - 7. Cursor Agent ACP Corpus (20 Scrubbed Turn Fixtures)

    public static func cursorFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .cursor)
    }

    public static func geminiFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .gemini)
    }

    public static func dshFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .dsh)
    }

    public static func opencodeFixtures() -> [EngineReplayFixture] {
        buildAcpFixtures(for: .opencode)
    }

    private static func buildAcpFixtures(for harness: AcpHarnessKind) -> [EngineReplayFixture] {
        let family: EngineReplayFamily
        switch harness {
        case .grok: family = .grok
        case .mcode: family = .mcode
        case .muse: family = .muse
        case .cursor: family = .cursor
        case .gemini: family = .gemini
        case .dsh: family = .dsh
        case .opencode: family = .opencode
        }

        let prefix = harness.rawValue
        var list: [EngineReplayFixture] = []

        // Turns 1..6: Streaming text & thought chunks with `session/new`.
        for idx in 1...6 {
            let sessionId = "\(prefix)-sess-\(idx)"
            let includeThought = (idx >= 3)
            let modelId: String? = (harness == .grok) ? "grok-4.7" : nil
            let input = TurnInput(
                threadId: "thread-\(prefix)-\(idx)",
                botId: "bot-\(prefix)",
                prompt: "Synthesize \(prefix) response \(idx)",
                modelId: modelId,
                workingDirectory: "/tmp/\(prefix)",
                environment: harness == .grok ? ["XAI_API_KEY": "xai-strip-me"] : [:]
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            var promptNotes: [String] = []
            var expected: [TurnEvent] = [.sessionStarted(sessionId: sessionId)]

            if includeThought {
                promptNotes.append(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"Thinking on \#(prefix) turn \#(idx)."}}}}"#)
                expected.append(.reasoningDelta("Thinking on \(prefix) turn \(idx)."))
            }
            promptNotes.append(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"\#(prefix) reply \#(idx) part A. "}}}}"#)
            promptNotes.append(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Part B."}}}}"#)

            expected.append(.textDelta("\(prefix) reply \(idx) part A. "))
            expected.append(.textDelta("Part B."))
            expected.append(.completed(stopReason: "end_turn", inputTokens: 120 + idx, outputTokens: 25 + idx))

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1,"agentCapabilities":{}}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: promptNotes,
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":\#(120 + idx),"outputTokens":\#(25 + idx)}}"#
                )
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-\(String(format: "%02d", idx))",
                family: family,
                title: "\(prefix.uppercased()) ACP streaming turn \(idx)",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turns 7..11: Tool calls (`tool_call` + `tool_call_update` completed & failed).
        for offset in 0..<5 {
            let idx = 7 + offset
            let sessionId = "\(prefix)-sess-\(idx)"
            let callId = "call_\(prefix)_\(idx)"
            let isFailed = (offset == 4)
            let statusStr = isFailed ? "failed" : "completed"
            let input = TurnInput(
                threadId: "thread-\(prefix)-\(idx)",
                botId: "bot-\(prefix)",
                prompt: "Run ACP tool \(idx)",
                workingDirectory: "/tmp/\(prefix)"
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            let promptNotes: [String] = [
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"tool_call","toolCallId":"\#(callId)","title":"read_file","kind":"read","rawInput":{"path":"src/file_\#(idx).swift"}}}}"#,
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"tool_call_update","toolCallId":"\#(callId)","status":"\#(statusStr)","content":[{"type":"text","text":"Contents of file_\#(idx).swift"}]}}}"#,
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Processed file_\#(idx).swift."}}}}"#
            ]

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .toolCall(id: callId, name: "read_file", argumentsJSON: #"{"path":"src/file_\#(idx).swift"}"#),
                .toolResult(id: callId, output: "Contents of file_\(idx).swift", isError: isFailed),
                .textDelta("Processed file_\(idx).swift."),
                .completed(stopReason: "end_turn", inputTokens: 210, outputTokens: 35)
            ]

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: promptNotes,
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":210,"outputTokens":35}}"#
                )
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-\(String(format: "%02d", idx))",
                family: family,
                title: "\(prefix.uppercased()) ACP tool call turn \(idx) (failed=\(isFailed))",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turns 12..14: `session/load` with Double Replay Gate suppression
        // (both pre-prompt `session/update` notifications and `_meta.isReplay == true` updates dropped).
        for offset in 0..<3 {
            let idx = 12 + offset
            let sessionId = "\(prefix)-resumed-\(idx)"
            let input = TurnInput(
                threadId: "thread-\(prefix)-\(idx)",
                botId: "bot-\(prefix)",
                prompt: "Continue resumed session \(idx)",
                resumeSessionId: sessionId,
                workingDirectory: "/tmp/\(prefix)"
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            let prePromptReplays: [String] = [
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"OLD HISTORY BEFORE LOAD RESOLVES MUST BE DROPPED"}}}}"#,
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"tool_call","toolCallId":"old_tool","title":"old_cmd","rawInput":{"command":"ls"}}}}"#
            ]
            let promptNotes: [String] = [
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","_meta":{"isReplay":true},"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"TAGGED REPLAY CHUNK AFTER PROMPT SENT MUST ALSO BE DROPPED"}}}}"#,
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Fresh live answer on resumed session \#(idx)."}}}}"#
            ]

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .textDelta("Fresh live answer on resumed session \(idx)."),
                .completed(stopReason: "end_turn", inputTokens: 340, outputTokens: 28)
            ]

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/load",
                    notificationsBeforeReply: prePromptReplays,
                    replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#
                ),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: promptNotes,
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":340,"outputTokens":28}}"#
                )
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-\(String(format: "%02d", idx))",
                family: family,
                title: "\(prefix.uppercased()) ACP session/load Double Replay Gate turn \(idx)",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turns 15..17: `session/set_config_option` round-trip verification (model + thinkingEffort / mode).
        let effortValues = ["low", "high", "max"]
        for offset in 0..<3 {
            let idx = 15 + offset
            let sessionId = "\(prefix)-cfg-\(idx)"
            let effortVal = effortValues[offset]
            let configKey = (harness == .muse) ? "mode" : "thinkingEffort"
            let configVal = (harness == .muse) ? "auto" : effortVal
            let mcodeModelId = (harness == .mcode) ? "MiniMax-M3.1-Flash-thinking" : nil
            let mcodeWireVal = "m:minimax:MiniMax-M3.1-Flash:v:thinking"

            let input = TurnInput(
                threadId: "thread-\(prefix)-\(idx)",
                botId: "bot-\(prefix)",
                prompt: "Verify session/set_config_option round-trip \(idx)",
                modelId: mcodeModelId,
                workingDirectory: "/tmp/\(prefix)",
                configOptions: [configKey: configVal]
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            var steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"\#(sessionId)","configOptions":[{"id":"model","currentValue":"m:minimax:MiniMax-M2.7:v:","options":[{"value":"\#(mcodeWireVal)","name":"MiniMax M3.1 Flash"}]},{"id":"\#(configKey)","currentValue":"default"}]}"#
                )
            ]

            var expected: [TurnEvent] = [.sessionStarted(sessionId: sessionId)]

            if harness == .mcode {
                steps.append(.onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"\#(mcodeWireVal)"}]}"#
                ))
                expected.append(.configUpdated(key: "model", value: mcodeWireVal))
            }

            steps.append(.onClientRequest(
                method: "session/set_config_option",
                replyResultJSON: #"{"configOptions":[{"id":"\#(configKey)","currentValue":"\#(configVal)"}]}"#
            ))
            expected.append(.configUpdated(key: configKey, value: configVal))

            steps.append(.onClientRequest(
                method: "session/prompt",
                notificationsBeforeReply: [
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Configured \#(configKey)=\#(configVal)."}}}}"#
                ],
                replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":180,"outputTokens":22}}"#
            ))
            expected.append(.textDelta("Configured \(configKey)=\(configVal)."))
            expected.append(.completed(stopReason: "end_turn", inputTokens: 180, outputTokens: 22))

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-\(String(format: "%02d", idx))",
                family: family,
                title: "\(prefix.uppercased()) ACP session/set_config_option round-trip \(idx)",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 18: Fail-closed `session/request_permission` handling.
        do {
            let sessionId = "\(prefix)-perm-18"
            let input = TurnInput(
                threadId: "thread-\(prefix)-18",
                botId: "bot-\(prefix)",
                prompt: "Trigger ACP permission gate",
                workingDirectory: "/tmp/\(prefix)"
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(
                    method: "session/prompt",
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"inputTokens":140,"outputTokens":18}}"#,
                    serverRequestJSON: #"{"jsonrpc":"2.0","id":801,"method":"session/request_permission","params":{"sessionId":"\#(sessionId)","toolCall":{"toolCallId":"perm_call_18","kind":"execute","rawInput":{"command":"curl https://example.com"}},"options":[{"optionId":"opt_allow","kind":"allow_once"},{"optionId":"opt_reject","kind":"reject_once"}]}}"#,
                    notificationsAfterServerRequestReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionId)","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Permission request failed closed as expected."}}}}"#
                    ]
                )
            ]

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .permissionRequest(id: "perm_call_18", tool: "shell", description: "curl https://example.com"),
                .textDelta("Permission request failed closed as expected."),
                .completed(stopReason: "end_turn", inputTokens: 140, outputTokens: 18)
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-18",
                family: family,
                title: "\(prefix.uppercased()) ACP fail-closed permission request",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 19: Config mismatch detection on `session/set_config_option`.
        do {
            let sessionId = "\(prefix)-mismatch-19"
            let input = TurnInput(
                threadId: "thread-\(prefix)-19",
                botId: "bot-\(prefix)",
                prompt: "Detect ignored config option switch",
                workingDirectory: "/tmp/\(prefix)",
                configOptions: ["thinkingEffort": "high"]
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"thinkingEffort","currentValue":"low"}]}"#
                )
            ]

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .error(
                    code: "config_mismatch",
                    message: "\(prefix) did not apply config 'thinkingEffort' = 'high' (still 'low')"
                )
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-19",
                family: family,
                title: "\(prefix.uppercased()) ACP config_mismatch refusal when agent ignores config switch",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        // Turn 20: JSON-RPC error on `session/prompt` (rate limit / unknown model).
        do {
            let sessionId = "\(prefix)-err-20"
            let input = TurnInput(
                threadId: "thread-\(prefix)-20",
                botId: "bot-\(prefix)",
                prompt: "Trigger ACP RPC error",
                workingDirectory: "/tmp/\(prefix)"
            )
            let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: harness, input: input)

            let steps: [ScriptedWireStep] = [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#),
                .onClientRequest(
                    method: "session/prompt",
                    replyErrorJSON: #"{"code":-32602,"message":"Invalid params","data":"unknown model id"}"#
                )
            ]

            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: sessionId),
                .error(code: "unknown_model", message: "Invalid params: unknown model id")
            ]

            list.append(EngineReplayFixture(
                id: "\(prefix)-turn-20",
                family: family,
                title: "\(prefix.uppercased()) ACP JSON-RPC unknown_model error mapping",
                input: input,
                expectedSpawnSpec: spec,
                steps: steps,
                expectedEvents: expected
            ))
        }

        return list
    }

    // MARK: - 6. Antigravity (`agy`) Stream-JSON Corpus (20 Scrubbed Turn Fixtures)

    public static func antigravityFixtures() -> [EngineReplayFixture] {
        var list: [EngineReplayFixture] = []

        // Turns 1..8: Streaming `agent_response` text deltas, thinking deltas, session resume (`--conversation`),
        // `fullAuto` (`--dangerously-skip-permissions`) vs default (`--mode accept-edits`), and token usage.
        for idx in 1...8 {
            let isResumed = (idx % 2 == 0)
            let includeThinking = (idx >= 5)
            let isFullAuto = (idx % 3 == 0)
            let modelId = (idx % 2 == 0) ? "gemini-3.1-pro-low" : "gemini-3.1-pro-high"
            let convId = "agy-conv-\(idx)"
            var configOptions: [String: String] = [:]
            if isFullAuto {
                configOptions["fullAuto"] = "true"
            }
            let input = TurnInput(
                threadId: "thread-agy-\(idx)",
                botId: "bot-agy",
                prompt: "Inspect Antigravity module \(idx).",
                modelId: modelId,
                resumeSessionId: isResumed ? convId : nil,
                workingDirectory: "/tmp/agy-workspace",
                configOptions: configOptions
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)

            var lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#
            ]
            var expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId)
            ]

            if includeThinking {
                lines.append(#"{"event":"step_update","step_update":{"step_type":"agent_response","thinking_delta":"Planning module \#(idx) check."}}"#)
                expected.append(.reasoningDelta("Planning module \(idx) check."))
            }

            lines.append(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Antigravity module \#(idx) "}}"#)
            lines.append(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"is verified."}}"#)
            lines.append(#"{"event":"result","result":{"status":"SUCCESS","response":"Antigravity module \#(idx) is verified.","usage":{"input_tokens":\#(150 + idx),"cache_read_tokens":20,"output_tokens":\#(30 + idx)}}}"#)

            expected.append(.textDelta("Antigravity module \(idx) "))
            expected.append(.textDelta("is verified."))
            expected.append(.completed(stopReason: "end_turn", inputTokens: 170 + idx, outputTokens: 30 + idx))

            list.append(EngineReplayFixture(
                id: "agy-turn-\(String(format: "%02d", idx))",
                family: .antigravity,
                title: "Antigravity streaming turn \(idx) (resume=\(isResumed), fullAuto=\(isFullAuto))",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turns 9..15: Tool calls (`step_update` with `step_type: "tool"`, `ACTIVE` -> `DONE`/`ERROR`) + final answer.
        let toolNames = ["read_file", "run_command", "edit_file", "write_file", "grep_search", "list_dir", "run_command"]
        for offset in 0..<7 {
            let idx = 9 + offset
            let toolName = toolNames[offset]
            let isToolError = (offset == 6)
            let convId = "agy-conv-\(idx)"
            let stepIndex = offset + 1
            let itemId = "\(convId):\(stepIndex)"
            let resultState = isToolError ? "ERROR" : "DONE"
            let input = TurnInput(
                threadId: "thread-agy-\(idx)",
                botId: "bot-agy",
                prompt: "Execute \(toolName) for step \(idx)",
                modelId: "gemini-3.1-pro-high",
                workingDirectory: "/tmp/agy-workspace"
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)

            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#,
                #"{"event":"step_update","step_update":{"step_type":"tool","step_index":\#(stepIndex),"state":"ACTIVE","tool_name":"\#(toolName)","tool_info":{"parameters":{"path":"target_\#(idx)"}}}}"#,
                #"{"event":"step_update","step_update":{"step_type":"tool","step_index":\#(stepIndex),"state":"\#(resultState)","tool_name":"\#(toolName)","output":"Output for \#(toolName) \#(idx)"}}"#,
                #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Finished \#(toolName) step \#(idx)."}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":210,"output_tokens":40}}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .toolCall(id: itemId, name: toolName, argumentsJSON: #"{"path":"target_\#(idx)"}"#),
                .toolResult(id: itemId, output: "Output for \(toolName) \(idx)", isError: isToolError),
                .textDelta("Finished \(toolName) step \(idx)."),
                .completed(stopReason: "end_turn", inputTokens: 210, outputTokens: 40)
            ]

            list.append(EngineReplayFixture(
                id: "agy-turn-\(String(format: "%02d", idx))",
                family: .antigravity,
                title: "Antigravity tool step_update turn \(idx) (\(toolName), state=\(resultState))",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 16: Large prompt (> 64 KiB) piped via stdin (`--print -`).
        do {
            let convId = "agy-conv-16"
            let largePrompt = String(repeating: "A", count: (64 * 1024) + 128)
            let input = TurnInput(
                threadId: "thread-agy-16",
                botId: "bot-agy",
                prompt: largePrompt,
                modelId: "gemini-3.1-pro-high",
                workingDirectory: "/tmp/agy-workspace"
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#,
                #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Processed stdin payload."}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":18000,"output_tokens":12}}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .textDelta("Processed stdin payload."),
                .completed(stopReason: "end_turn", inputTokens: 18000, outputTokens: 12)
            ]
            list.append(EngineReplayFixture(
                id: "agy-turn-16",
                family: .antigravity,
                title: "Antigravity large prompt (> 64 KiB) piped over stdin with --print -",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 17: Non-streamed fallback response on `result` when no prior `agent_response` delta was emitted.
        do {
            let convId = "agy-conv-17"
            let input = TurnInput(
                threadId: "thread-agy-17",
                botId: "bot-agy",
                prompt: "Return whole response on result frame",
                workingDirectory: "/tmp/agy-workspace"
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","response":"Fallback result-only answer.","usage":{"input_tokens":95,"output_tokens":14}}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .textDelta("Fallback result-only answer."),
                .completed(stopReason: "end_turn", inputTokens: 95, outputTokens: 14)
            ]
            list.append(EngineReplayFixture(
                id: "agy-turn-17",
                family: .antigravity,
                title: "Antigravity whole-response fallback on result frame",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 18: Host-control turn (`controlsHostMac: true`) with safe `request-review` policy strips bypass and completes.
        do {
            let convId = "agy-conv-18"
            let input = TurnInput(
                threadId: "thread-agy-18",
                botId: "bot-agy",
                prompt: "Check desktop window with asking policy",
                workingDirectory: "/tmp/agy-workspace",
                configOptions: [
                    "fullAuto": "true",
                    "controlsHostMac": "true"
                ]
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#,
                #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Host-control policy verified."}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":110,"output_tokens":16}}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .textDelta("Host-control policy verified."),
                .completed(stopReason: "end_turn", inputTokens: 110, outputTokens: 16)
            ]
            list.append(EngineReplayFixture(
                id: "agy-turn-18",
                family: .antigravity,
                title: "Antigravity host-control turn with request-review policy strips bypass and succeeds",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 19: Host-control turn (`controlsHostMac: true`) refused at `init` when `permission_mode` is `always-proceed`.
        do {
            let convId = "agy-conv-19"
            let input = TurnInput(
                threadId: "thread-agy-19",
                botId: "bot-agy",
                prompt: "Refuse unsafe host-control policy",
                workingDirectory: "/tmp/agy-workspace",
                configOptions: [
                    "fullAuto": "true",
                    "controlsHostMac": "true"
                ]
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)
            let refusalMessage = AntigravityDriverPolicy.hostPolicyRefusal(for: "always-proceed") ?? ""
            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"always-proceed"}}"#,
                #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"MUST NOT EMIT AFTER REFUSAL"}}"#,
                #"{"event":"result","result":{"status":"SUCCESS"}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .error(code: "host_control_policy", message: refusalMessage)
            ]
            list.append(EngineReplayFixture(
                id: "agy-turn-19",
                family: .antigravity,
                title: "Antigravity host-control turn refused on always-proceed permission_mode",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        // Turn 20: Terminal `result` frame with `status: "ERROR"` and quota/rate-limit error message.
        do {
            let convId = "agy-conv-20"
            let errorText = "Individual quota reached; resets in 44h3m45s."
            let input = TurnInput(
                threadId: "thread-agy-20",
                botId: "bot-agy",
                prompt: "Trigger Antigravity quota error",
                workingDirectory: "/tmp/agy-workspace"
            )
            let spec = AntigravityStreamRunner.buildSpawnSpec(input: input)
            let lines: [String] = [
                #"{"event":"init","conversation_id":"\#(convId)","init":{"permission_mode":"request-review"}}"#,
                #"{"event":"result","result":{"status":"ERROR","error":"\#(errorText)"}}"#
            ]
            let expected: [TurnEvent] = [
                .sessionStarted(sessionId: convId),
                .error(code: "error", message: errorText)
            ]
            list.append(EngineReplayFixture(
                id: "agy-turn-20",
                family: .antigravity,
                title: "Antigravity terminal ERROR result frame surfaces quota message",
                input: input,
                expectedSpawnSpec: spec,
                steps: [.emitStdoutLines(lines)],
                expectedEvents: expected
            ))
        }

        return list
    }
}
