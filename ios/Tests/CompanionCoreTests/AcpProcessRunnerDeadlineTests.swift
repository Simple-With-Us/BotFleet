import Foundation
import Testing
@testable import CompanionCore

@Suite("AcpProcessRunner Deadlines (BF-2771)")
struct AcpProcessRunnerDeadlineTests {

    private enum HangMode: Sendable {
        case silentOnInitialize
        case hangOnSessionNew
        case hangOnPrompt
        case streamChunksThenComplete(count: Int, arms: AsyncStream<UInt64>, cancellations: AsyncStream<Void>)
    }

    private actor SessionLifecycleState {
        var cancelCalled = false
        private var exitReason: ProcessExitReason?
        private var exitWaiters: [CheckedContinuation<ProcessExitReason, Never>] = []

        func markCancelled() {
            cancelCalled = true
            finish(with: .cancelled)
        }

        func finish(with reason: ProcessExitReason) {
            guard exitReason == nil else { return }
            exitReason = reason
            let waiters = exitWaiters
            exitWaiters.removeAll()
            for cont in waiters {
                cont.resume(returning: reason)
            }
        }

        func waitForExit() async -> ProcessExitReason {
            if let exitReason { return exitReason }
            return await withCheckedContinuation { cont in
                if let exitReason {
                    cont.resume(returning: exitReason)
                } else {
                    exitWaiters.append(cont)
                }
            }
        }
    }

    private actor ScriptedDeadlineLauncher: EngineProcessLauncher {
        private let mode: HangMode
        let lifecycle = SessionLifecycleState()

        init(mode: HangMode) {
            self.mode = mode
        }

        func launch(
            spec: EngineSpawnSpec,
            threadId: String,
            engineId: String
        ) async throws -> EngineProcessSession {
            let (stdoutLines, stdoutCont) = AsyncStream<String>.makeStream()
            let (stderrChunks, stderrCont) = AsyncStream<String>.makeStream()
            stderrCont.finish()

            let mode = self.mode
            let lifecycle = self.lifecycle

            return EngineProcessSession(
                pid: 44_001,
                stdoutLines: stdoutLines,
                stderrChunks: stderrChunks,
                writeStdinLine: { line in
                    await Self.handleStdin(line: line, mode: mode, stdoutCont: stdoutCont)
                },
                closeStdin: {
                    if case .streamChunksThenComplete = mode {
                        stdoutCont.finish()
                        await lifecycle.finish(with: .exited(code: 0))
                    }
                    // For hanging modes, deliberately ignore stdin EOF to prove the runner
                    // actively cancels the stalled child process instead of hanging in waitForExit().
                },
                cancel: {
                    stdoutCont.finish()
                    await lifecycle.markCancelled()
                },
                waitForExit: {
                    await lifecycle.waitForExit()
                }
            )
        }

        private static func handleStdin(
            line: String,
            mode: HangMode,
            stdoutCont: AsyncStream<String>.Continuation
        ) async {
            guard let data = line.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let method = json["method"] as? String,
                  let id = json["id"] as? Int else {
                return
            }

            switch (mode, method) {
            case (.silentOnInitialize, _):
                // Never reply to initialize.
                return

            case (.hangOnSessionNew, "initialize"):
                stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":1}}"#)

            case (.hangOnSessionNew, _):
                // Never reply to session/new.
                return

            case (.hangOnPrompt, "initialize"):
                stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":1}}"#)

            case (.hangOnPrompt, "session/new"):
                stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"sessionId":"sess-hang-prompt"}}"#)

            case (.hangOnPrompt, _):
                // Never reply to session/prompt.
                return

            case (.streamChunksThenComplete, "initialize"):
                stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":1}}"#)

            case (.streamChunksThenComplete, "session/new"):
                stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"sessionId":"sess-stream-ok"}}"#)

            case (.streamChunksThenComplete(let count, let arms, let cancellations), "session/prompt"):
                Task {
                    var timers = arms.makeAsyncIterator()
                    var cancelled = cancellations.makeAsyncIterator()
                    for index in 1...count {
                        guard let interval = await timers.next() else { return }
                        if index > 1, await cancelled.next() == nil { return }
                        #expect(interval == 140_000_000)
                        stdoutCont.yield(
                            #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"chunk-\#(index) "}}}}"#
                        )
                    }
                    // Even the last chunk must have replaced the idle deadline.
                    guard let finalInterval = await timers.next(), await cancelled.next() != nil else { return }
                    #expect(finalInterval == 140_000_000)
                    stdoutCont.yield(#"{"jsonrpc":"2.0","id":\#(id),"result":{"stopReason":"end_turn"}}"#)
                }

            default:
                return
            }
        }
    }

    @Test("Initialize hang terminates with acp_timeout naming the engine, cancels child, and releases thread")
    func initializeHangEmitsTimeoutAndCancelsProcess() async throws {
        let launcher = ScriptedDeadlineLauncher(mode: .silentOnInitialize)
        let deadlines = AcpRpcDeadlines(
            initializeSeconds: 0.08,
            sessionHandshakeSeconds: 0.08,
            promptIdleSeconds: 0.08,
            promptWallSeconds: 0.5
        )
        let runner = AcpProcessRunner(
            harnessKind: .dsh,
            launcher: launcher,
            deadlines: deadlines
        )

        let input = TurnInput(threadId: "t-init-hang", botId: "bot-dsh", prompt: "hello")
        let stream = try await runner.sendTurn(input: input)
        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        #expect(await launcher.lifecycle.cancelCalled)
        #expect(events.count == 1)
        if case .error(let code, let message)? = events.last {
            #expect(code == "acp_timeout")
            #expect(message.contains("dsh"))
            #expect(message.contains("initialize"))
        } else {
            Issue.record("Expected terminal acp_timeout error event, got \(events)")
        }

        // Verify the thread was released so a retry is not blocked by turnAlreadyActive.
        let retryStream = try await runner.sendTurn(input: input)
        for await _ in retryStream {}
    }

    @Test("Session handshake hang terminates with acp_timeout naming the engine and method")
    func sessionNewHangEmitsTimeout() async throws {
        let launcher = ScriptedDeadlineLauncher(mode: .hangOnSessionNew)
        let deadlines = AcpRpcDeadlines(
            initializeSeconds: 0.5,
            sessionHandshakeSeconds: 0.08,
            promptIdleSeconds: 0.5,
            promptWallSeconds: 1.0
        )
        let runner = AcpProcessRunner(
            harnessKind: .cursor,
            launcher: launcher,
            deadlines: deadlines
        )

        let stream = try await runner.sendTurn(
            input: TurnInput(threadId: "t-sess-hang", botId: "bot-cursor", prompt: "hello")
        )
        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        #expect(await launcher.lifecycle.cancelCalled)
        if case .error(let code, let message)? = events.last {
            #expect(code == "acp_timeout")
            #expect(message.contains("cursor"))
            #expect(message.contains("session/new"))
        } else {
            Issue.record("Expected terminal acp_timeout error event for session/new, got \(events)")
        }
    }

    @Test("Silent session/prompt terminates with stall_timeout naming the engine and cancels child")
    func promptIdleStallEmitsStallTimeout() async throws {
        let launcher = ScriptedDeadlineLauncher(mode: .hangOnPrompt)
        let deadlines = AcpRpcDeadlines(
            initializeSeconds: 0.5,
            sessionHandshakeSeconds: 0.5,
            promptIdleSeconds: 0.08,
            promptWallSeconds: 2.0
        )
        let runner = AcpProcessRunner(
            harnessKind: .grok,
            launcher: launcher,
            deadlines: deadlines
        )

        let stream = try await runner.sendTurn(
            input: TurnInput(threadId: "t-prompt-hang", botId: "bot-grok", prompt: "hello")
        )
        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        #expect(await launcher.lifecycle.cancelCalled)
        #expect(events.contains(.sessionStarted(sessionId: "sess-hang-prompt")))
        if case .error(let code, let message)? = events.last {
            #expect(code == "stall_timeout")
            #expect(message.contains("grok"))
            #expect(message.contains("session/prompt"))
        } else {
            Issue.record("Expected terminal stall_timeout error event, got \(events)")
        }
    }

    @Test("Streaming session/prompt renews its idle deadline across multiple chunks and completes cleanly")
    func streamingPromptRenewsIdleDeadline() async throws {
        // Release one chunk per timer arm, including the initial arm.  Missing
        // any renewal prevents completion and the independent wall limit fails
        // the test, regardless of how quickly the host schedules the producer.
        let (arms, arm) = AsyncStream<UInt64>.makeStream()
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        defer {
            arm.finish()
            cancelled.finish()
        }
        let launcher = ScriptedDeadlineLauncher(
            mode: .streamChunksThenComplete(count: 3, arms: arms, cancellations: cancellations)
        )
        let deadlines = AcpRpcDeadlines(
            initializeSeconds: 10,
            sessionHandshakeSeconds: 10,
            promptIdleSeconds: 0.14,
            promptWallSeconds: 10
        )
        let runner = AcpProcessRunner(
            harnessKind: .mcode,
            launcher: launcher,
            deadlines: deadlines
        )

        let stream = try await AcpPromptIdleTimer.$sleep.withValue({ interval in
            arm.yield(interval)
            // Renewal cancels the previous wait.  The silent-child test above
            // exercises actual expiration with the production sleeper.
            await withTaskCancellationHandler {
                // Simulate a sleeper that can return normally after cancellation.
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            } onCancel: {
                cancelled.yield(())
            }
        }) {
            try await runner.sendTurn(
                input: TurnInput(threadId: "t-prompt-stream", botId: "bot-mcode", prompt: "hello")
            )
        }
        var events: [TurnEvent] = []
        for await event in stream {
            events.append(event)
        }

        #expect(events.contains(.sessionStarted(sessionId: "sess-stream-ok")))
        #expect(events.contains(.textDelta("chunk-1 ")))
        #expect(events.contains(.textDelta("chunk-2 ")))
        #expect(events.contains(.textDelta("chunk-3 ")))
        #expect(events.last == .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
    }

    @Test("EngineReplayCatalog.measure records a failure reason naming the stalled engine when a scripted fixture never answers")
    func replayCatalogRecordsStalledEngineFailureReason() async {
        let input = TurnInput(threadId: "t-replay-silent", botId: "bot-dsh", prompt: "ping")
        let spec = AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input)
        let silentFixture = EngineReplayFixture(
            id: "dsh-silent-handshake",
            family: .dsh,
            title: "Silent DSH ACP handshake",
            input: input,
            expectedSpawnSpec: spec,
            steps: [],
            expectedEvents: [.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)]
        )

        let tightDeadlines = AcpRpcDeadlines(
            initializeSeconds: 0.08,
            sessionHandshakeSeconds: 0.08,
            promptIdleSeconds: 0.08,
            promptWallSeconds: 0.3
        )
        let outcome = await EngineReplayCatalog.measure(silentFixture, acpDeadlines: tightDeadlines)

        #expect(!outcome.passed)
        #expect(!outcome.eventsMatched)
        let reason = outcome.failureReason ?? ""
        #expect(reason.contains("acp_timeout"), "Expected acp_timeout in failureReason, got: \(reason)")
        #expect(reason.contains("dsh"), "Expected stalled engine 'dsh' in failureReason, got: \(reason)")
        #expect(reason.contains("initialize"), "Expected stalled method 'initialize' in failureReason, got: \(reason)")
    }
}
