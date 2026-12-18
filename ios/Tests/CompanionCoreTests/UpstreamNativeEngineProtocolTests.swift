import Foundation
import Testing
@testable import CompanionCore

@Suite("Upstream Native Engine Protocol Regressions")
struct UpstreamNativeEngineProtocolTests {
    @Test("Codex withholds the backup prompt unless thread/start confirms the exact model",
          arguments: [
              #"{"thread":{"id":"backup-thread","model":"fixture-mod\u00e9l"}}"#,
              #"{"thread":{"id":"backup-thread"},"model":null}"#,
              #"{"thread":{"id":"backup-thread"},"model":"another-model"}"#,
              #"{"thread":{"id":"backup-thread"},"model":"fixture-mode\u0301l"}"#
          ])
    func codexBackupWithoutExactModelDoesNotSendPrompt(threadStartResult: String) async throws {
        let input = codexBackupInput().requiringConfirmedModel()
        let fixture = codexBackupFixture(input: input, threadStartResult: threadStartResult, expectedEvents: [
            .error(code: "backup_model_unconfirmed", message: "Codex did not confirm the requested backup model")
        ])

        let replay = try await EngineReplayHarness.runFixture(fixture)
        #expect(replay.passed)
        let requests = try rpcRequests(replay.recordedClientStdinLines)
        #expect(requests.map(\.method) == ["initialize", "initialized", "thread/start"])
        #expect(replay.recordedClientStdinLines.allSatisfy { !$0.contains(input.prompt) })
    }

    @Test("Codex pins the confirmed model when sending the backup prompt")
    func codexBackupSendsPromptWithConfirmedModel() async throws {
        let input = codexBackupInput().requiringConfirmedModel()
        let fixture = codexBackupFixture(
            input: input,
            threadStartResult: #"{"thread":{"id":"backup-thread"},"model":"fixture-mod\u00e9l"}"#,
            expectedEvents: codexBackupCompletion
        )

        let replay = try await EngineReplayHarness.runFixture(fixture)
        #expect(replay.passed)
        let requests = try rpcRequests(replay.recordedClientStdinLines)
        #expect(requests.map(\.method) == ["initialize", "initialized", "thread/start", "turn/start"])
        #expect(requests.first(where: { $0.method == "thread/start" })?.params["model"] as? String == input.modelId)
        let turnParams = requests.first(where: { $0.method == "turn/start" })?.params
        #expect(turnParams?["model"] as? String == input.modelId)
        #expect((turnParams?["input"] as? [[String: String]])?.first?["text"] == input.prompt)
    }

    @Test("Codex still submits ordinary turns when thread/start omits a model receipt")
    func codexOrdinaryTurnDoesNotRequireModelReceipt() async throws {
        let fixture = codexBackupFixture(input: codexBackupInput(), expectedEvents: codexBackupCompletion)

        let replay = try await EngineReplayHarness.runFixture(fixture)
        #expect(replay.passed)
        let requests = try rpcRequests(replay.recordedClientStdinLines)
        let turn = try #require(requests.first { $0.method == "turn/start" })
        #expect(turn.params["model"] == nil)
    }

    @Test("Codex rejects backup resume before launching the app-server")
    func codexBackupRejectsResume() async throws {
        let input = codexBackupInput(resumeSessionId: "previous-codex-thread").requiringConfirmedModel()
        let launcher = ScriptedProcessLauncher(fixture: codexBackupFixture(input: input, expectedEvents: []))
        let runner = CodexAppServerRunner(launcher: launcher)

        await #expect(throws: EngineDriverError.protocolError(
            code: "backup_resume_unsupported", message: "A Codex backup requires a new provider thread"
        )) {
            _ = try await runner.sendTurn(input: input)
        }
        #expect(await launcher.getCapturedSpawnSpec() == nil)
        #expect(await launcher.getCapturedStdinLines().isEmpty)
    }

    @Test("Codex rejects backup turns without an explicit model before launching the app-server",
          arguments: [nil, "", " \n"] as [String?])
    func codexBackupRejectsMissingModel(modelId: String?) async throws {
        let input = codexBackupInput(modelId: modelId).requiringConfirmedModel()
        let launcher = ScriptedProcessLauncher(fixture: codexBackupFixture(input: input, expectedEvents: []))
        let runner = CodexAppServerRunner(launcher: launcher)

        await #expect(throws: EngineDriverError.protocolError(
            code: "backup_model_required", message: "A Codex backup requires an explicit model"
        )) {
            _ = try await runner.sendTurn(input: input)
        }
        #expect(await launcher.getCapturedSpawnSpec() == nil)
        #expect(await launcher.getCapturedStdinLines().isEmpty)
    }

    @Test("Codex does not replay after a tool action precedes a transient turn/start error")
    func codexEarlyToolDoesNotRetryOrFallback() async throws {
        let fixture = EngineReplayHarness.codexEarlyToolBeforeTurnStartErrorFixture()
        let replay = try await EngineReplayHarness.runFixture(fixture)
        #expect(replay.passed)
        #expect(replay.actualEvents.filter { event in
            if case .toolCall = event { return true }
            return false
        }.count == 1)

        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let codex = CodexAppServerRunner(launcher: launcher)
        let fallback = CountingCompletedDriver()
        let dispatcher = TurnDispatcherActor(stallTimeoutSeconds: 5, maxRetriesPerEngine: 1, retryDelaySeconds: 0)
        let stream = try await dispatcher.dispatchTurn(input: fixture.input, fallbackChain: [codex, fallback])
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }

        let fallbackCalls = await fallback.callCount
        let requests = try rpcRequests(await launcher.getCapturedStdinLines())
        #expect(fallbackCalls == 0)
        #expect(requests.filter { $0.method == "turn/start" }.count == 1)
        #expect(events.filter { event in
            if case .toolCall = event { return true }
            return false
        }.count == 1)
        #expect(events.last == .error(code: "rate_limited", message: "HTTP 429 rate limit exceeded"))
    }

    @Test("Grok chooses cached_token before grok.com and uses grok.com only as fallback")
    func grokAuthMethodPriority() async throws {
        let preferred = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokAuthPriorityFixture())
        #expect(preferred.passed)
        let preferredRequests = try rpcRequests(preferred.recordedClientStdinLines)
        #expect(preferredRequests.map(\.method) == ["initialize", "authenticate", "session/new", "session/prompt"])
        let preferredAuth = preferredRequests.first(where: { $0.method == "authenticate" })?.params
        #expect(preferredAuth?.count == 1)
        #expect(preferredAuth?["methodId"] as? String == "cached_token")

        let fallback = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokAuthMethodFallbackFixture())
        #expect(fallback.passed)
        let fallbackRequests = try rpcRequests(fallback.recordedClientStdinLines)
        let fallbackAuth = fallbackRequests.first(where: { $0.method == "authenticate" })?.params
        #expect(fallbackAuth?.count == 1)
        #expect(fallbackAuth?["methodId"] as? String == "grok.com")

        let unsupported = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokUnsupportedAuthMethodFixture())
        #expect(unsupported.passed)
        let unsupportedRequests = try rpcRequests(unsupported.recordedClientStdinLines)
        #expect(unsupportedRequests.map(\.method) == ["initialize"])

        let otherEngine = try await EngineReplayHarness.runFixture(EngineReplayHarness.mcodeIgnoresGrokAuthMethodsFixture())
        #expect(otherEngine.passed)
        let otherRequests = try rpcRequests(otherEngine.recordedClientStdinLines)
        #expect(!otherRequests.contains { $0.method == "authenticate" })
    }

    @Test("Grok skips an already selected model and sets only an advertised different model")
    func grokModelSelection() async throws {
        let alreadySelected = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokAlreadySelectedModelFixture())
        #expect(alreadySelected.passed)
        let unchangedRequests = try rpcRequests(alreadySelected.recordedClientStdinLines)
        #expect(!unchangedRequests.contains { $0.method == "session/set_model" })

        let needsSwitch = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokSelectsAdvertisedModelFixture())
        #expect(needsSwitch.passed)
        let changedRequests = try rpcRequests(needsSwitch.recordedClientStdinLines)
        #expect(changedRequests.map(\.method) == ["initialize", "session/new", "session/set_model", "session/prompt"])
        #expect(changedRequests.first(where: { $0.method == "session/set_model" })?.params["modelId"] as? String == "grok-4.7")

        let unsupported = try await EngineReplayHarness.runFixture(EngineReplayHarness.grokRejectsUnadvertisedModelFixture())
        #expect(unsupported.passed)
        let unsupportedRequests = try rpcRequests(unsupported.recordedClientStdinLines)
        #expect(unsupportedRequests.map(\.method) == ["initialize", "session/new"])
    }

    @Test("ACP rejects tool preparation owned by another bot before launcher invocation")
    func mismatchedToolPreparationFailsClosed() async throws {
        let fixture = EngineReplayHarness.grokMismatchedToolOwnerFixture()
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let runner = AcpProcessRunner(harnessKind: .grok, launcher: launcher)
        await #expect(throws: NativeTurnToolError.wrongIdentity) {
            _ = try await runner.sendTurn(input: fixture.input)
        }
        #expect(await launcher.getCapturedSpawnSpec() == nil)
        #expect(await launcher.getCapturedStdinLines().isEmpty)
    }

    @Test("ACP sends only validated bot-scoped mounts on new and resumed sessions")
    func preparedAcpMountsAreSerializedWithoutCredentials() async throws {
        let identity = NativeToolIdentity(
            hostId: "mac:test",
            installationId: "fixture-installation",
            userId: "fixture-user",
            generation: 1
        )
        let mount = NativeMCPServerMount(
            name: "docs",
            botId: "bot-grok",
            identity: identity,
            endpoint: .loopbackHTTP(url: "http://127.0.0.1:18181/mcp")
        )
        let preparation = NativeTurnToolPreparation(botId: "bot-grok", identity: identity, mounts: [mount])

        for resumed in [false, true] {
            let sessionId = resumed ? "grok-resumed-with-mount" : "grok-new-with-mount"
            let input = TurnInput(
                threadId: "thread-\(sessionId)",
                botId: "bot-grok",
                prompt: "Use the prepared local docs mount",
                resumeSessionId: resumed ? sessionId : nil,
                workingDirectory: "/tmp/grok",
                toolPreparation: preparation
            )
            let fixture = EngineReplayFixture(
                id: sessionId,
                family: .grok,
                title: "Grok prepared MCP mount on \(resumed ? "session/load" : "session/new")",
                input: input,
                expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input),
                steps: [
                    .onClientRequest(method: "initialize", replyResultJSON: #"{"agentCapabilities":{}}"#),
                    .onClientRequest(
                        method: resumed ? "session/load" : "session/new",
                        replyResultJSON: #"{"sessionId":"\#(sessionId)"}"#
                    ),
                    .onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#)
                ],
                expectedEvents: [
                    .sessionStarted(sessionId: sessionId),
                    .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)
                ]
            )
            let replay = try await EngineReplayHarness.runFixture(fixture)
            #expect(replay.passed)
            let requests = try rpcRequests(replay.recordedClientStdinLines)
            let sessionRequest = requests.first(where: { $0.method == (resumed ? "session/load" : "session/new") })
            let serializedMounts = sessionRequest?.params["mcpServers"] as? [[String: Any]]
            #expect(serializedMounts?.count == 1)
            let serialized = serializedMounts?.first
            #expect(serialized?["type"] as? String == "http")
            #expect(serialized?["name"] as? String == "docs")
            #expect(serialized?["url"] as? String == "http://127.0.0.1:18181/mcp")
            #expect((serialized?["headers"] as? [Any])?.isEmpty == true)
            #expect(serialized?["authorization"] == nil)
        }
    }
}

private func codexBackupInput(modelId: String? = "fixture-mod\u{00E9}l", resumeSessionId: String? = nil) -> TurnInput {
    TurnInput(
        threadId: "local-thread", botId: "codex-backup-bot", prompt: "Backup prompt fixture",
        modelId: modelId, resumeSessionId: resumeSessionId, workingDirectory: "/tmp/codex"
    )
}

private let codexBackupCompletion: [TurnEvent] = [
    .sessionStarted(sessionId: "backup-thread"),
    .completed(stopReason: "completed", inputTokens: nil, outputTokens: nil)
]

private func codexBackupFixture(
    input: TurnInput,
    threadStartResult: String = #"{"thread":{"id":"backup-thread"}}"#,
    expectedEvents: [TurnEvent]
) -> EngineReplayFixture {
    EngineReplayFixture(
        id: "codex-backup-model-confirmation",
        family: .codex,
        title: "Codex backup model confirmation",
        input: input,
        expectedSpawnSpec: CodexAppServerRunner.buildSpawnSpec(input: input),
        steps: [
            .onClientRequest(method: "initialize", replyResultJSON: #"{}"#),
            .onClientRequest(method: "thread/start", replyResultJSON: threadStartResult),
            .onClientRequest(
                method: "turn/start",
                replyResultJSON: #"{"turn":{"id":"backup-turn"}}"#,
                notificationsAfterReply: [
                    #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"backup-thread","turn":{"id":"backup-turn","status":"completed","stopReason":"completed"}}}"#
                ]
            )
        ],
        expectedEvents: expectedEvents
    )
}

private struct RpcRequestRecord {
    let method: String
    let params: [String: Any]
}

private func rpcRequests(_ lines: [String]) throws -> [RpcRequestRecord] {
    try lines.compactMap { line in
        guard let data = line.data(using: .utf8),
              let message = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else { return nil }
        return RpcRequestRecord(method: method, params: message["params"] as? [String: Any] ?? [:])
    }
}

private actor CountingCompletedDriver: EngineDriver {
    nonisolated let engineId = "fallback-fixture"
    private(set) var callCount = 0

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        callCount += 1
        return AsyncStream { continuation in
            continuation.yield(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
            continuation.finish()
        }
    }

    func cancelTurn(threadId: String) async {}
}
