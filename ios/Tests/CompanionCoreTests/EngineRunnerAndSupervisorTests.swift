import Foundation
import Testing
#if os(macOS)
import Darwin
#endif
@testable import CompanionCore

@Suite("Engine Runners, Replay Corpus, and ProcessSupervisorActor")
struct EngineRunnerAndSupervisorTests {

    // MARK: - 1. 100-Turn Replay Corpus Verification (20 per Engine Family)

    @Test("Claude Code stream-json 20-turn replay corpus produces exact TurnEvent sequence and spawn spec")
    func claudeReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.claudeFixtures()
        #expect(fixtures.count == 20)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("Codex app-server JSON-RPC 20-turn replay corpus produces exact TurnEvent sequence and spawn spec")
    func codexReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.codexFixtures()
        #expect(fixtures.count == 20)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("Grok Build ACP 20-turn replay corpus produces exact TurnEvent sequence and enforces Double Replay Gate")
    func grokAcpReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.grokFixtures()
        #expect(fixtures.count == 20)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("MiniMax Code (mcode) ACP 20-turn replay corpus verifies session/set_config_option round-trip and replay gate")
    func mcodeAcpReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.mcodeFixtures()
        #expect(fixtures.count == 20)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("Muse ACP 20-turn replay corpus produces exact TurnEvent sequence and fail-closed permissions")
    func museAcpReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.museFixtures()
        #expect(fixtures.count == 20)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("Antigravity (agy) stream-json 20-turn replay corpus produces exact TurnEvent sequence and spawn spec")
    func antigravityReplayCorpusParity() async throws {
        let fixtures = EngineReplayHarness.antigravityFixtures()
        #expect(fixtures.count == 20)
        #expect(EngineReplayHarness.allFixtures().count == 200)

        for fixture in fixtures {
            let result = try await EngineReplayHarness.runFixture(fixture)
            #expect(result.recordedSpawnSpec == fixture.expectedSpawnSpec, "Spawn spec mismatch on \(fixture.id)")
            #expect(result.actualEvents == fixture.expectedEvents, "Event sequence mismatch on \(fixture.id)")
            #expect(result.passed, "Fixture \(fixture.id) failed replay check")
        }
    }

    @Test("AntigravityStreamRunner builds spawn spec with stdin fallback, host-control bypass stripping, and stream-json event parsing")
    func antigravityStreamRunnerSpawnSpecAndParser() async throws {
        // 1. Default <= 64 KiB prompt passes on argv with --mode accept-edits and default model
        let defaultInput = TurnInput(
            threadId: "t-agy-default",
            botId: "bot-agy",
            prompt: "Run status check",
            workingDirectory: "/tmp/ws-agy",
            environment: [
                "CUSTOM_ENV": "keep-me",
                "INFISICAL_CLIENT_SECRET": "strip-me",
                "XAI_API_KEY": "strip-me"
            ]
        )
        let defaultSpec = AntigravityStreamRunner.buildSpawnSpec(input: defaultInput)
        #expect(defaultSpec.executable == "agy")
        #expect(defaultSpec.arguments == [
            "--print", "Run status check",
            "--output-format", "stream-json",
            "--print-timeout", "11m",
            "--add-dir", "/tmp/ws-agy",
            "--mode", "accept-edits",
            "--model", "gemini-4-hydrogen-high"
        ])
        #expect(defaultSpec.unsetEnvironmentKeys == AntigravityStreamRunner.workspaceCredentialEnvKeys)
        #expect(defaultSpec.environment["CUSTOM_ENV"] == "keep-me")
        #expect(defaultSpec.environment["INFISICAL_CLIENT_SECRET"] == nil)
        #expect(defaultSpec.environment["XAI_API_KEY"] == nil)

        // 2. > 64 KiB prompt uses `--print -` and pipes over stdin; fullAuto without host control adds bypass
        let hugePrompt = String(repeating: "X", count: AntigravityStreamRunner.maxArgvPromptUTF8Bytes + 1)
        let stdinInput = TurnInput(
            threadId: "t-agy-stdin",
            botId: "bot-agy",
            prompt: hugePrompt,
            modelId: "gemini-3.1-pro-low",
            resumeSessionId: "conv-resume-99",
            workingDirectory: "/tmp/ws-agy",
            configOptions: [
                "fullAuto": "true",
                "printTimeoutSeconds": "660"
            ]
        )
        let stdinSpec = AntigravityStreamRunner.buildSpawnSpec(input: stdinInput)
        #expect(stdinSpec.arguments == [
            "--print", "-",
            "--output-format", "stream-json",
            "--print-timeout", "12m",
            "--add-dir", "/tmp/ws-agy",
            "--dangerously-skip-permissions",
            "--model", "gemini-3.1-pro-low",
            "--conversation", "conv-resume-99"
        ])

        // 3. Host-control turn strips `--dangerously-skip-permissions` when not auto-approved,
        // and allows `--dangerously-skip-permissions` when `isAutoApproved` is true and attended.
        let hostControlInput = TurnInput(
            threadId: "t-agy-host",
            botId: "bot-agy",
            prompt: "Inspect desktop",
            workingDirectory: "/tmp/ws-agy",
            configOptions: [
                "fullAuto": "true",
                "controlsHostMac": "true"
            ]
        )
        let hostControlSpec = AntigravityStreamRunner.buildSpawnSpec(
            input: hostControlInput,
            isAutoApproved: false
        )
        #expect(!hostControlSpec.arguments.contains("--dangerously-skip-permissions"))
        #expect(hostControlSpec.arguments.contains("--mode"))
        #expect(hostControlSpec.arguments.contains("accept-edits"))

        let hostAutoApprovedSpec = AntigravityStreamRunner.buildSpawnSpec(
            input: hostControlInput,
            isAutoApproved: true
        )
        #expect(hostAutoApprovedSpec.arguments.contains("--dangerously-skip-permissions"))
        #expect(!hostAutoApprovedSpec.arguments.contains("--mode"))

        // 4. Host-control parser refuses `always-proceed` even when auto-approved, matching EngineMatrixRegistry
        var autoApprovedHostState = AntigravityStreamRunner.AntigravityStreamParserState(
            controlsHostMac: true,
            isAutoApproved: true
        )
        let refusedEvents = AntigravityStreamRunner.parseLine(
            #"{"event":"init","conversation_id":"conv-host-auto","init":{"permission_mode":"always-proceed"}}"#,
            state: &autoApprovedHostState
        )
        #expect(autoApprovedHostState.hostPolicyRefused)
        #expect(autoApprovedHostState.sawTerminalEvent)
        #expect(refusedEvents.count == 2)
        if case .error(let code, let message) = refusedEvents.last {
            #expect(code == "host_control_policy")
            #expect(message.contains("always-proceed"))
        } else {
            Issue.record("Expected host_control_policy error event")
        }

        // 5. Host-control parser refuses `proceed-in-sandbox` and ignores trailing lines
        var hostState = AntigravityStreamRunner.AntigravityStreamParserState(
            controlsHostMac: true,
            isAutoApproved: false
        )
        let initEvents = AntigravityStreamRunner.parseLine(
            #"{"event":"init","conversation_id":"conv-host-1","init":{"permission_mode":"proceed-in-sandbox"}}"#,
            state: &hostState
        )
        #expect(hostState.hostPolicyRefused)
        #expect(hostState.sawTerminalEvent)
        #expect(initEvents.count == 2)
        #expect(initEvents.first == .sessionStarted(sessionId: "conv-host-1"))
        if case .error(let code, let message) = initEvents.last {
            #expect(code == "host_control_policy")
            #expect(message.contains("proceed-in-sandbox"))
        } else {
            Issue.record("Expected host_control_policy error event")
        }
        let trailingEvents = AntigravityStreamRunner.parseLine(
            #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"Ignored"}}"#,
            state: &hostState
        )
        #expect(trailingEvents.isEmpty)

        // 6. Missing step_index disambiguates sequential tool calls instead of dropping the second
        var toolState = AntigravityStreamRunner.AntigravityStreamParserState(
            conversationId: "conv-tool"
        )
        let tool1Events = AntigravityStreamRunner.parseLine(
            #"{"event":"step_update","step_update":{"step_type":"tool","tool_name":"bash","state":"ACTIVE","tool_input":{"cmd":"pwd"}}}"#,
            state: &toolState
        )
        let tool2Events = AntigravityStreamRunner.parseLine(
            #"{"event":"step_update","step_update":{"step_type":"tool","tool_name":"bash","state":"ACTIVE","tool_input":{"cmd":"whoami"}}}"#,
            state: &toolState
        )
        #expect(tool1Events.count == 1)
        #expect(tool2Events.count == 1)
        if case .toolCall(let id1, let name1, _) = tool1Events.first,
           case .toolCall(let id2, let name2, _) = tool2Events.first {
            #expect(name1 == "bash")
            #expect(name2 == "bash")
            #expect(id1 == "conv-tool:bash_0")
            #expect(id2 == "conv-tool:bash_1")
            #expect(id1 != id2)
        } else {
            Issue.record("Expected two distinct toolCall events with disambiguated IDs")
        }
    }

    // MARK: - 2. ProcessSupervisorActor Hostile Process Tests

    #if os(macOS)
    @Test("50 consecutive mid-tool-call cancels leave zero descendant processes within 5 seconds")
    func fiftyConsecutiveMidToolCallCancelsLeaveZeroDescendants() async throws {
        let supervisor = ProcessSupervisorActor(
            config: ProcessSupervisorConfig(
                maxLineBytes: 16 * 1024 * 1024,
                sigtermGraceSeconds: 0.04,
                pollIntervalMilliseconds: 4
            )
        )

        var allSpawnedLeaders: [Int32] = []
        var allObservedDescendants: Set<Int32> = []

        for iteration in 1...50 {
            // Spawn a shell that forks a background subshell child and emits a tool_call marker on stdout.
            let script = """
            /bin/sleep 30 &
            child_pid=$!
            echo "{\\"iteration\\":\(iteration),\\"child_pid\\":$child_pid}"
            wait $child_pid
            """
            let spec = EngineSpawnSpec(
                executable: "/bin/sh",
                arguments: ["-c", script]
            )

            let session = try await supervisor.launch(
                spec: spec,
                threadId: "cancel-thread-\(iteration)",
                engineId: "hostile-cancel"
            )
            allSpawnedLeaders.append(session.pid)

            var iterator = session.stdoutLines.makeAsyncIterator()
            if let firstLine = await iterator.next(),
               let data = firstLine.data(using: .utf8),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let childPid = json["child_pid"] as? Int {
                allObservedDescendants.insert(Int32(childPid))
            }

            let treeBeforeCancel = ProcessSupervisorActor.discoverDescendantAndGroupPIDs(
                rootPid: session.pid,
                pgid: session.pid
            )
            allObservedDescendants.formUnion(treeBeforeCancel)

            // Cancel mid-tool-call while the subshell child is sleeping.
            await session.cancel()
            let exitReason = await session.waitForExit()
            #expect(exitReason == .cancelled)
        }

        // Verify zero surviving leaders or descendants within the 5-second ceiling.
        let verifyStart = DispatchTime.now().uptimeNanoseconds
        let fiveSecondsNanos: UInt64 = 5_000_000_000

        while DispatchTime.now().uptimeNanoseconds - verifyStart < fiveSecondsNanos {
            let aliveLeaders = allSpawnedLeaders.filter { ProcessSupervisorActor.isProcessAlive($0) }
            let aliveDescendants = allObservedDescendants.filter { ProcessSupervisorActor.isProcessAlive($0) }
            if aliveLeaders.isEmpty && aliveDescendants.isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let remainingLeaders = allSpawnedLeaders.filter { ProcessSupervisorActor.isProcessAlive($0) }
        let remainingDescendants = allObservedDescendants.filter { ProcessSupervisorActor.isProcessAlive($0) }

        #expect(remainingLeaders.isEmpty, "Found surviving leader PIDs: \(remainingLeaders)")
        #expect(remainingDescendants.isEmpty, "Found surviving descendant PIDs: \(remainingDescendants)")
        #expect(await supervisor.activeProcessCount() == 0)
    }

    @Test("SIGKILL mid-stream yields a terminal .error event within < 2 seconds and the next turn succeeds immediately")
    func sigkillMidStreamEmitsErrorUnderTwoSecondsAndRecovers() async throws {
        let supervisor = ProcessSupervisorActor(config: .testing)

        let crashSpec = EngineSpawnSpec(
            executable: "/bin/sh",
            arguments: ["-c", "echo 'READY'; /bin/sleep 30"]
        )

        let stream = try await supervisor.runSupervisedTurnStream(
            spec: crashSpec,
            threadId: "thread-sigkill",
            engineId: "test-engine"
        ) { line in
            if line == "READY" {
                return [.textDelta("READY")]
            }
            return []
        }

        var receivedEvents: [TurnEvent] = []
        var killedAt: UInt64?
        for await event in stream {
            receivedEvents.append(event)
            if event == .textDelta("READY") {
                let activePID = await supervisor.activePID(forThread: "thread-sigkill")
                let pid = try #require(activePID)
                // Measure post-signal recovery, excluding process launch and readiness scheduling.
                let signalAt = DispatchTime.now().uptimeNanoseconds
                try #require(Darwin.kill(pid, SIGKILL) == 0)
                killedAt = signalAt
            }
        }

        let startNanos = try #require(killedAt)
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000_000.0
        #expect(elapsedSeconds < 2.0, "Expected SIGKILL recovery in < 2.0s, took \(elapsedSeconds)s")
        #expect(receivedEvents.first == .textDelta("READY"))

        let hasSignalError = receivedEvents.contains { event in
            if case .error(let code, _) = event {
                return code == "process_signal"
            }
            return false
        }
        #expect(hasSignalError, "Expected .error(code: \"process_signal\", ...), got \(receivedEvents)")

        // Immediately run the next turn on the same thread and verify clean completion.
        let nextSpec = EngineSpawnSpec(
            executable: "/bin/sh",
            arguments: ["-c", "echo 'NEXT_OK'"]
        )
        let nextStream = try await supervisor.runSupervisedTurnStream(
            spec: nextSpec,
            threadId: "thread-sigkill",
            engineId: "test-engine"
        ) { line in
            if line == "NEXT_OK" {
                return [
                    .textDelta("Next turn succeeded."),
                    .completed(stopReason: "end_turn", inputTokens: 10, outputTokens: 5)
                ]
            }
            return []
        }

        var nextEvents: [TurnEvent] = []
        for await event in nextStream {
            nextEvents.append(event)
        }
        #expect(nextEvents == [
            .textDelta("Next turn succeeded."),
            .completed(stopReason: "end_turn", inputTokens: 10, outputTokens: 5)
        ])
    }

    @Test("1 MB of stderr concurrent with a single 5 MB stdout JSON line completes without deadlock or truncation")
    func concurrentOneMegabyteStderrAndFiveMegabyteStdoutLine() async throws {
        let supervisor = ProcessSupervisorActor(config: .testing)
        let targetStdoutPayloadBytes = 5 * 1024 * 1024
        let targetStderrBytes = 1 * 1024 * 1024

        // Use perl (always shipped at /usr/bin/perl on macOS) to write 1 MB of stderr interleaved
        // with a single 5 MB JSON line on stdout so both kernel pipe buffers are stressed simultaneously.
        let perlScript = """
        $| = 1;
        my $errChunk = "E" x 65536;
        my $outChunk = "A" x 327680;
        print STDOUT qq({"type":"huge","payload":");
        for (my $i = 0; $i < 16; $i++) {
            syswrite(STDERR, $errChunk);
            print STDOUT $outChunk;
        }
        print STDOUT qq("}\\n);
        """

        let spec = EngineSpawnSpec(
            executable: "/usr/bin/perl",
            arguments: ["-e", perlScript]
        )

        let session = try await supervisor.launch(
            spec: spec,
            threadId: "thread-large-pipes",
            engineId: "pipe-stress"
        )

        async let stdoutLinesTask: [String] = {
            var lines: [String] = []
            for await line in session.stdoutLines {
                lines.append(line)
            }
            return lines
        }()

        async let stderrBytesTask: Int = {
            var totalBytes = 0
            for await chunk in session.stderrChunks {
                totalBytes += chunk.utf8.count
            }
            return totalBytes
        }()

        let (lines, totalStderrBytes) = await (stdoutLinesTask, stderrBytesTask)
        let exitReason = await session.waitForExit()

        #expect(exitReason == .exited(code: 0))
        #expect(totalStderrBytes == targetStderrBytes, "Expected \(targetStderrBytes) stderr bytes, got \(totalStderrBytes)")
        #expect(lines.count == 1, "Expected exactly 1 single 5 MB stdout line, got \(lines.count)")

        guard let singleLine = lines.first else {
            Issue.record("Missing stdout line")
            return
        }
        #expect(singleLine.utf8.count > targetStdoutPayloadBytes)

        let jsonData = try #require(singleLine.data(using: .utf8))
        let parsed = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        #expect((parsed["type"] as? String) == "huge")
        let payload = try #require(parsed["payload"] as? String)
        #expect(payload.utf8.count == targetStdoutPayloadBytes)
    }
    #endif

    // MARK: - 3. Coordinator Failover, Backpressure Coalescing, and SQLite Persistence

    @Test("EngineCoordinatorActor automatically fails over on pre-output error and persists transcript to DatabaseService")
    func coordinatorFailoverAndDatabasePersistence() async throws {
        let db = try DatabaseService(path: ":memory:")
        let dispatcher = TurnDispatcherActor(
            database: db,
            stallTimeoutSeconds: 5.0,
            maxRetriesPerEngine: 0,
            retryDelaySeconds: 0.01
        )

        // Primary Claude fixture fails with `unknown_model` before emitting any textDelta.
        let failingClaudeFixture = EngineReplayHarness.claudeFixtures()[17] // Turn 18: unknown_model
        let claudeLauncher = ScriptedProcessLauncher(fixture: failingClaudeFixture)
        let primaryDriver = ClaudeStreamRunner(engineId: "claude", launcher: claudeLauncher)

        // Fallback Grok fixture succeeds and streams a full answer.
        let succeedingGrokFixture = EngineReplayHarness.grokFixtures()[0] // Turn 1: streaming success
        let grokLauncher = ScriptedProcessLauncher(fixture: succeedingGrokFixture)
        let fallbackDriver = AcpProcessRunner(harnessKind: .grok, engineId: "grok", launcher: grokLauncher)

        let coordinator = EngineCoordinatorActor(
            drivers: [primaryDriver, fallbackDriver],
            botFallbackChains: ["bot-multi": ["claude", "grok"]],
            dispatcher: dispatcher
        )

        let input = TurnInput(
            threadId: "thread-failover-1",
            botId: "bot-multi",
            prompt: "Explain failover behavior.",
            modelId: "grok-4.7",
            workingDirectory: "/tmp/grok"
        )

        let stream = try await coordinator.sendTurn(input: input)
        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        // Verify the stream completed using the fallback Grok driver.
        #expect(events.contains(.textDelta("grok reply 1 part A. ")))
        #expect(events.contains(.textDelta("Part B.")))
        #expect(events.last == .completed(stopReason: "end_turn", inputTokens: 121, outputTokens: 26))

        // Verify both user prompt and assistant response were persisted to SQLite DatabaseService.
        let storedMessages = try await db.loadMessages(forThread: "thread-failover-1")
        #expect(storedMessages.count == 2)
        #expect(storedMessages[0].role == "user")
        #expect(storedMessages[0].content == "Explain failover behavior.")
        #expect(storedMessages[1].role == "assistant")
        #expect(storedMessages[1].content == "grok reply 1 part A. Part B.")
        let reply = try #require(NativeDesktopFleetSource.message(from: storedMessages[1]))
        let timing = try #require(reply.replyTiming)
        #expect(timing.attempts == 2)
        let firstText = try #require(timing.firstTextMS)
        #expect(firstText <= timing.elapsedMS)
        #expect(timing.reportedInputTokens == 121)
        #expect(timing.reportedOutputTokens == 26)
        #expect(NativeDesktopFleetSource.message(from: storedMessages[0])?.replyTiming == nil)
    }

    @Test("BoundedTurnEventBuffer coalesces adjacent text deltas under backpressure without dropping tool calls")
    func boundedTurnEventBufferCoalescing() {
        var buffer = BoundedTurnEventBuffer(capacity: 4)
        buffer.enqueue(.sessionStarted(sessionId: "s1"))
        buffer.enqueue(.textDelta("Hello "))
        buffer.enqueue(.textDelta("world"))
        buffer.enqueue(.toolCall(id: "t1", name: "Bash", argumentsJSON: "{}"))
        // Buffer is now at capacity (4). Adding another event triggers compaction of "Hello " + "world".
        buffer.enqueue(.completed(stopReason: "end_turn", inputTokens: 10, outputTokens: 5))

        let drained = buffer.drainAll()
        #expect(drained == [
            .sessionStarted(sessionId: "s1"),
            .textDelta("Hello world"),
            .toolCall(id: "t1", name: "Bash", argumentsJSON: "{}"),
            .completed(stopReason: "end_turn", inputTokens: 10, outputTokens: 5)
        ])
        #expect(buffer.coalescedDeltaCount >= 1)
    }

    @Test("NativeProtocolRecord redacts embedded API keys and tokens before diagnostic logging")
    func nativeProtocolRedaction() {
        let embeddedToken = "sk-" + "testtoken000000000000"
        let raw = #"{"apiKey":"secret-value-123","prompt":"Use "# + embeddedToken + #""}"#
        let record = NativeProtocolRecord(
            engineId: "claude",
            threadId: "t-redact",
            direction: .outbound,
            line: raw
        )
        #expect(!record.redactedLine.contains("secret-value-123"))
        #expect(!record.redactedLine.contains(embeddedToken))
        #expect(record.redactedLine.contains("[REDACTED]"))
    }

    // MARK: - 4. Ambient Credential Containment, Session Ownership, and Silent Termination

    @Test("Codex and Grok spawn specs declare the ambient API keys that must not reach the child")
    func spawnSpecsDeclareAmbientApiKeysToUnset() {
        let base = TurnInput(threadId: "thread-unset-spec", botId: "bot", prompt: "p")

        let codexSpec = CodexAppServerRunner.buildSpawnSpec(input: base)
        #expect(codexSpec.unsetEnvironmentKeys == ["OPENAI_API_KEY"])

        let codexKeepKey = CodexAppServerRunner.buildSpawnSpec(
            input: TurnInput(
                threadId: "thread-unset-spec",
                botId: "bot",
                prompt: "p",
                configOptions: ["keepOpenAIKey": "true"]
            )
        )
        #expect(codexKeepKey.unsetEnvironmentKeys.isEmpty)

        let grokSpec = AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: base)
        #expect(grokSpec.unsetEnvironmentKeys == ["XAI_API_KEY"])

        let mcodeSpec = AcpProcessRunner.buildSpawnSpec(harnessKind: .mcode, input: base)
        #expect(mcodeSpec.unsetEnvironmentKeys.isEmpty)
    }

    #if os(macOS)
    @Test("ProcessSupervisorActor removes the keys a spawn spec marks unset from the child environment")
    func supervisorRemovesUnsetKeysFromChildEnvironment() async throws {
        let key = "BOTFLEET_TEST_AMBIENT_API_KEY"
        setenv(key, "must-not-reach-the-child", 1)
        defer { unsetenv(key) }

        let supervisor = ProcessSupervisorActor()
        let spec = EngineSpawnSpec(
            executable: "/usr/bin/env",
            arguments: [],
            unsetEnvironmentKeys: [key]
        )
        let session = try await supervisor.launch(spec: spec, threadId: "thread-unset-env", engineId: "test")

        var childEnvironment = ""
        for await line in session.stdoutLines {
            childEnvironment += line
            childEnvironment += "\n"
        }
        _ = await session.waitForExit()

        #expect(
            !childEnvironment.contains(key),
            "Child environment must not carry a key the spawn spec marks unset"
        )

        // Control: without the unset declaration the ambient key really is inherited, so the
        // assertion above is proving the removal and not an environment that never had the key.
        let controlSession = try await supervisor.launch(
            spec: EngineSpawnSpec(executable: "/usr/bin/env", arguments: []),
            threadId: "thread-unset-env-control",
            engineId: "test"
        )
        var controlEnvironment = ""
        for await line in controlSession.stdoutLines {
            controlEnvironment += line
            controlEnvironment += "\n"
        }
        _ = await controlSession.waitForExit()

        #expect(
            controlEnvironment.contains(key),
            "Control: the ambient key is inherited when the spawn spec does not mark it unset"
        )
    }
    #endif

    @Test("A stream that ends silently after visible output ends the turn instead of failing over")
    func silentTerminationAfterVisibleOutputDoesNotFailOver() async throws {
        let primary = SilentEndingDriver(engineId: "primary", events: [.textDelta("partial answer")])
        let fallback = SilentEndingDriver(
            engineId: "fallback",
            events: [.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1)]
        )

        let dispatcher = TurnDispatcherActor(
            stallTimeoutSeconds: 5.0,
            maxRetriesPerEngine: 0,
            retryDelaySeconds: 0
        )
        let input = TurnInput(threadId: "thread-silent-after-output", botId: "bot", prompt: "p")
        let stream = try await dispatcher.dispatchTurn(input: input, fallbackChain: [primary, fallback])

        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        let fallbackUsed = await fallback.wasUsed
        #expect(
            !fallbackUsed,
            "Fallback engine must not run once visible output exists: re-running the prompt would duplicate it"
        )
        #expect(events.contains(.textDelta("partial answer")))
        #expect(
            events.contains { event in
                guard case .error(let code, _) = event else { return false }
                return code == "eof_before_result"
            },
            "Silent termination after visible output must end the turn with a terminal error"
        )
    }

    @Test("A stream that ends silently before any output fails over to the next engine")
    func silentTerminationBeforeVisibleOutputFailsOver() async throws {
        let primary = SilentEndingDriver(engineId: "primary", events: [])
        let fallback = SilentEndingDriver(
            engineId: "fallback",
            events: [.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1)]
        )

        let dispatcher = TurnDispatcherActor(
            stallTimeoutSeconds: 5.0,
            maxRetriesPerEngine: 0,
            retryDelaySeconds: 0
        )
        let input = TurnInput(threadId: "thread-silent-before-output", botId: "bot", prompt: "p")
        let stream = try await dispatcher.dispatchTurn(input: input, fallbackChain: [primary, fallback])

        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        let fallbackUsed = await fallback.wasUsed
        #expect(fallbackUsed, "Nothing was produced, so the next engine can safely take the turn")
        #expect(events.last == .completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
    }

    @Test("Codex spawn spec refuses an effort value that would inject extra config overrides")
    func codexSpawnSpecRejectsInjectedEffort() {
        let injected = "x\", approval_policy=\"never, sandbox=\"danger-full-access"
        let spec = CodexAppServerRunner.buildSpawnSpec(
            input: TurnInput(
                threadId: "thread-effort",
                botId: "bot",
                prompt: "p",
                configOptions: ["effort": injected]
            )
        )
        #expect(
            !spec.arguments.contains { $0.contains("approval_policy") },
            "An effort value must never inject extra Codex config overrides"
        )
        #expect(!spec.arguments.contains { $0.contains("danger-full-access") })

        let valid = CodexAppServerRunner.buildSpawnSpec(
            input: TurnInput(
                threadId: "thread-effort",
                botId: "bot",
                prompt: "p",
                configOptions: ["effort": "high"]
            )
        )
        #expect(valid.arguments.contains("model_reasoning_effort=\"high\""))
    }

    @Test("Diagnostic redaction covers bearer tokens and provider key shapes")
    func redactionCoversBearerTokensAndProviderKeys() {
        // scan:allow(redaction test fixture with fake placeholder tokens, not credentials)
        let raw = "Authorization: Bearer abcdefghijklmnop and xai-abcdefghijklmnop and gsk_abcdefghijklmnop and AIzaSyAbcdefGhiJklmnop1234"
        let redacted = NativeProtocolRecord.redactSecrets(in: raw)
        #expect(!redacted.contains("abcdefghijklmnop"))
        #expect(!redacted.contains("AIzaSyAbcdefGhiJklmnop1234"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("A Claude assistant thinking block becomes a reasoning delta")
    func claudeThinkingBlockBecomesReasoningDelta() {
        var state = ClaudeStreamRunner.ClaudeStreamParserState(requestedModel: nil)
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Working it out."}]}}"#
        let events = ClaudeStreamRunner.parseLine(line, state: &state)
        #expect(events.contains(.reasoningDelta("Working it out.")))
    }

    @Test("An ACP agent that omits the requested config id is a config mismatch, not a silent success")
    func acpConfigOptionWithoutMatchingIdIsAMismatch() async throws {
        let input = TurnInput(
            threadId: "thread-config-ack",
            botId: "bot",
            prompt: "p",
            configOptions: ["thinkingEffort": "low"]
        )
        let fixture = EngineReplayFixture(
            id: "acp-config-unacknowledged",
            family: .grok,
            title: "Agent omits the requested config id",
            input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .grok, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(
                    method: "session/new",
                    replyResultJSON: #"{"sessionId":"cfg-ack-1","configOptions":[{"id":"model","currentValue":"m:minimax:MiniMax-M3:v:","options":[{"value":"m:minimax:MiniMax-M3:v:","name":"MiniMax M3"}]}]}"#
                ),
                // The agent answers with a `configOptions` array that does NOT carry `thinkingEffort`.
                .onClientRequest(
                    method: "session/set_config_option",
                    replyResultJSON: #"{"configOptions":[{"id":"model","currentValue":"m:minimax:MiniMax-M3:v:"}]}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "cfg-ack-1"),
                .error(code: "config_mismatch", message: "grok did not acknowledge config 'thinkingEffort' = 'low'")
            ]
        )

        let result = try await EngineReplayHarness.runFixture(fixture)
        #expect(result.actualEvents == fixture.expectedEvents)
    }

    @Test("A cancelled turn's teardown does not clear the session a newer turn owns for the same thread")    func cancelledTurnTeardownDoesNotClearNewerSession() async throws {
        let launcher = BlockingExitLauncher()
        let runner = ClaudeStreamRunner(engineId: "claude", launcher: launcher)
        let input = TurnInput(threadId: "thread-session-ownership", botId: "bot", prompt: "p")

        let streamA = try await runner.sendTurn(input: input)
        let drainA = Task { for await _ in streamA {} }

        // Cancelling unregisters the first turn's session but leaves the turn winding down.
        await runner.cancelTurn(threadId: "thread-session-ownership")

        // A newer turn claims the same thread while the cancelled turn is still tearing down.
        _ = try await runner.sendTurn(input: input)

        // Release only the cancelled turn so its teardown runs against a thread the newer turn owns.
        await launcher.release(0)
        await drainA.value

        do {
            _ = try await runner.sendTurn(input: input)
            Issue.record("The cancelled turn's teardown cleared the newer turn's session")
        } catch let error as EngineDriverError {
            #expect(error == .turnAlreadyActive(threadId: "thread-session-ownership"))
        }
    }
}

/// Test double for a driver whose stream ends without a terminal event.
private actor SilentEndingDriver: EngineDriver {
    let engineId: String
    private let events: [TurnEvent]
    private(set) var wasUsed = false

    init(engineId: String, events: [TurnEvent]) {
        self.engineId = engineId
        self.events = events
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        wasUsed = true
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        for event in events {
            continuation.yield(event)
        }
        continuation.finish()
        return stream
    }

    func cancelTurn(threadId: String) async {}
}

/// A launcher whose sessions block in `waitForExit` until the test releases them, so a turn's
/// teardown can be sequenced after a newer turn has already claimed the same thread.
private actor BlockingExitLauncher: EngineProcessLauncher {
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<Int> = []
    private var launchCount = 0

    func launch(
        spec: EngineSpawnSpec,
        threadId: String,
        engineId: String
    ) async throws -> EngineProcessSession {
        let index = launchCount
        launchCount += 1

        let (stdoutLines, stdoutContinuation) = AsyncStream<String>.makeStream()
        let (stderrChunks, stderrContinuation) = AsyncStream<String>.makeStream()
        stderrContinuation.finish()

        return EngineProcessSession(
            pid: 42_100 + Int32(index),
            stdoutLines: stdoutLines,
            stderrChunks: stderrChunks,
            writeStdinLine: { _ in },
            closeStdin: { stdoutContinuation.finish() },
            cancel: { stdoutContinuation.finish() },
            waitForExit: { [weak self] in
                await self?.waitForRelease(index)
                return .exited(code: 0)
            }
        )
    }

    /// Releases the turn at `index` so its teardown can run.
    func release(_ index: Int) {
        released.insert(index)
        gates.removeValue(forKey: index)?.resume()
    }

    private func waitForRelease(_ index: Int) async {
        if released.contains(index) { return }
        await withCheckedContinuation { continuation in
            gates[index] = continuation
        }
    }
}
