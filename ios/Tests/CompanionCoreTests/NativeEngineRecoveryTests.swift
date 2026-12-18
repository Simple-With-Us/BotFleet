import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Usage Limit Recovery")
struct NativeEngineRecoveryTests {
    @Test("Concurrency has a short retry while explicit quota retains its reset")
    func classification() {
        #expect(NativeEngineLimitClassifier.classify(code: "rpc_error", message: "HTTP 429: concurrency limit reached; retry after 120 seconds") ==
                NativeEngineLimit(kind: .capacity, retryAfterSeconds: 120))
        #expect(NativeEngineLimitClassifier.classify(code: "rate_limited", message: "retry-after: 0")?.retryAfterSeconds == 1)
        #expect(NativeEngineLimitClassifier.classify(code: "rpc_error", message: "Weekly usage limit reached; resets in 2 hours") ==
                NativeEngineLimit(kind: .quota, retryAfterSeconds: 7_200))
        #expect(NativeEngineLimitClassifier.classify(code: "rpc_error", message: "Session limit reached; resets in 1 minute")?.kind == .capacity)
        #expect(NativeEngineLimitClassifier.classify(code: "rate_limited", message: "retry-after: 120.")?.retryAfterSeconds == 120)
        #expect(NativeEngineLimitClassifier.classify(code: "rate_limited", message: "retry after 120 requests")?.retryAfterSeconds == 5)
        #expect(NativeEngineLimitClassifier.classify(code: "auth_required", message: "Sign in required") == nil)
        for token in ["quota_exceeded", "usage_limit_exceeded", "enforced_spend_limit_reached", "insufficient_quota", "insufficient_balance", "insufficient_funds"] {
            #expect(NativeEngineLimitClassifier.classify(code: "rate_limited", message: "HTTP 429: \(token)")?.kind == .quota)
            #expect(NativeEngineLimitClassifier.classify(code: token, message: "Provider refused the request")?.kind == .quota)
        }
        #expect(!NativeEngineLimitClassifier.isWorkTool("hookRun: inProgress"))
        #expect(!NativeEngineLimitClassifier.isWorkTool("reminderChild"))
        #expect(!NativeEngineLimitClassifier.isWorkTool("subagent"))
        #expect(!NativeEngineLimitClassifier.isWorkTool("subagent: completed"))
        #expect(!NativeEngineLimitClassifier.isWorkTool("spawn_agent"))
        #expect(NativeEngineLimitClassifier.isWorkTool("workflowSearch"))
        #expect(NativeEngineLimitClassifier.isWorkTool("bash"))
    }

    @Test("Only another active bot on the exact model route suppresses a capacity hold")
    func healthySibling() async {
        let recovery = NativeEngineRecoveryActor()
        let now = Date()
        let route = NativeEngineRoute(botId: "a", engineId: "muse", modelId: "wonder")
        let peer = NativeEngineRoute(botId: "b", engineId: "muse", modelId: "wonder")
        let otherModel = NativeEngineRoute(botId: "c", engineId: "muse", modelId: "spark")
        let capacity = NativeEngineLimit(kind: .capacity, retryAfterSeconds: 120)
        await recovery.markHealthy(route: otherModel, now: now)
        #expect(await recovery.recordFailure(route: route, limit: capacity, activeSiblingBots: ["c"], now: now) != nil)
        await recovery.markHealthy(route: peer, now: now.addingTimeInterval(1))
        #expect(await recovery.hold(for: route, now: now.addingTimeInterval(1)) == nil)
        #expect(await recovery.recordFailure(route: route, limit: capacity, activeSiblingBots: ["b"], now: now.addingTimeInterval(2)) == nil)
        #expect(await recovery.recordFailure(route: route, limit: capacity, activeSiblingBots: [], now: now.addingTimeInterval(3)) != nil)
        #expect(await recovery.hold(for: route, now: now.addingTimeInterval(124)) == nil)
    }

    @Test("A newly observed healthy sibling clears existing shared capacity suppression only on its exact route")
    func healthySiblingClearsExistingCapacity() async {
        let recovery = NativeEngineRecoveryActor()
        let now = Date()
        let route = NativeEngineRoute(botId: "a", engineId: "muse", modelId: "wonder")
        let peer = NativeEngineRoute(botId: "b", engineId: "muse", modelId: "wonder")
        let anotherHeldBot = NativeEngineRoute(botId: "c", engineId: "muse", modelId: "wonder")
        let quotaRoute = NativeEngineRoute(botId: "quota", engineId: "muse", modelId: "wonder")
        let otherModel = NativeEngineRoute(botId: "a", engineId: "muse", modelId: "spark")
        let otherEngine = NativeEngineRoute(botId: "a", engineId: "grok", modelId: "wonder")
        let capacity = NativeEngineLimit(kind: .capacity, retryAfterSeconds: 120)
        await recovery.markHealthy(route: peer, now: now)
        let refusedAt = now.addingTimeInterval(1)
        #expect(await recovery.recordFailure(route: route, limit: capacity, now: refusedAt) != nil)
        #expect(await recovery.recordFailure(route: anotherHeldBot, limit: capacity, now: refusedAt) != nil)
        let quota = await recovery.recordFailure(route: quotaRoute, limit: .init(kind: .quota, retryAfterSeconds: 3_600), now: refusedAt)
        let modelHold = await recovery.recordFailure(route: otherModel, limit: capacity, now: refusedAt)
        let engineHold = await recovery.recordFailure(route: otherEngine, limit: capacity, now: refusedAt)
        #expect(quota?.kind == .quota)
        #expect(modelHold?.kind == .capacity)
        #expect(engineHold?.kind == .capacity)
        #expect(await recovery.hold(for: route, now: refusedAt)?.kind == .capacity)

        let observedAt = now.addingTimeInterval(2)
        #expect(await recovery.recordFailure(route: route, limit: capacity, activeSiblingBots: [peer.botId], now: observedAt) == nil)
        #expect(await recovery.hold(for: route, now: observedAt) == nil)
        #expect(await recovery.hold(for: anotherHeldBot, now: observedAt) == nil)
        #expect(await recovery.hold(for: peer, now: observedAt) == nil)
        #expect(await recovery.hold(for: quotaRoute, now: observedAt) == quota)
        #expect(await recovery.recordFailure(route: quotaRoute, limit: capacity, activeSiblingBots: [peer.botId], now: observedAt) == quota)
        #expect(await recovery.hold(for: otherModel, now: observedAt) == modelHold)
        #expect(await recovery.hold(for: otherEngine, now: observedAt) == engineHold)
    }

    @Test("Own stale activity cannot clear quota, and only quota survives restart")
    func persistedQuota() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bf-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = directory.appendingPathComponent("holds.json")
        let recovery = NativeEngineRecoveryActor(storageURL: storage)
        let route = NativeEngineRoute(botId: "a", engineId: "muse", modelId: "wonder")
        await recovery.markHealthy(route: route)
        #expect(await recovery.recordFailure(route: route, limit: .init(kind: .capacity, retryAfterSeconds: 120), activeSiblingBots: ["a"]) != nil)
        await recovery.recordFailure(route: route, limit: .init(kind: .quota, retryAfterSeconds: 3_600))
        await recovery.markHealthy(route: .init(botId: "b", engineId: "muse", modelId: "wonder"))
        #expect(await recovery.hold(for: route)?.kind == .quota)
        await recovery.recordFailure(route: route, limit: .init(kind: .capacity, retryAfterSeconds: 1))
        #expect(await recovery.hold(for: route)?.kind == .quota)
        await recovery.recordFailure(route: .init(botId: "c", engineId: "grok", modelId: nil), limit: .init(kind: .capacity, retryAfterSeconds: 120))
        let restored = NativeEngineRecoveryActor(storageURL: storage)
        #expect(await restored.snapshot().count == 1)
        #expect(await restored.hold(for: route)?.kind == .quota)
        #expect(await recovery.persistenceFailed == false)
    }

    @Test("A repeated unnamed quota refusal never shortens an existing longer reset")
    func quotaResetCannotShorten() async {
        let recovery = NativeEngineRecoveryActor()
        let now = Date()
        let route = NativeEngineRoute(botId: "a", engineId: "claude", modelId: "opus")
        let first = await recovery.recordFailure(route: route, limit: .init(kind: .quota, retryAfterSeconds: 21_600), now: now)
        let unnamed = await recovery.recordFailure(route: route,
            limit: NativeEngineLimitClassifier.classify(code: "quota_exceeded", message: "Usage limit reached")!, now: now.addingTimeInterval(60))
        #expect(unnamed?.retryAt == first?.retryAt)
        let later = await recovery.recordFailure(route: route, limit: .init(kind: .quota, retryAfterSeconds: 43_200), now: now.addingTimeInterval(120))
        #expect(later?.retryAt == now.addingTimeInterval(43_320))
    }

    @Test("Usage refusal advances once, skips the held route next turn, and uses the backup's own defaults")
    func dispatcherRecovery() async throws {
        let database = try DatabaseService(path: ":memory:")
        let primary = RecoveryFixtureEngine(id: "muse", turns: [[
            .error(code: "quota_exceeded", message: "Weekly usage limit reached"),
            .completed(stopReason: "error", inputTokens: nil, outputTokens: nil)
        ]])
        let backup = RecoveryFixtureEngine(id: "grok", turns: [
            [.textDelta("done"), .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)],
            [.textDelta("next answer"), .completed(stopReason: "end_turn", inputTokens: 25, outputTokens: 2)],
        ])
        let dispatcher = TurnDispatcherActor(database: database, stallTimeoutSeconds: 1, retryDelaySeconds: 0)
        let coordinator = EngineCoordinatorActor(drivers: [primary, backup], botFallbackChains: ["bot": ["muse", "grok"]], dispatcher: dispatcher)
        for index in 0..<2 {
            let stream = try await coordinator.sendTurn(input: .init(threadId: "t\(index)", botId: "bot", prompt: "act", modelId: "muse-wonder", resumeSessionId: "muse-session"))
            var events: [TurnEvent] = []
            for await event in stream { events.append(event) }
            #expect(events.filter { if case .completed = $0 { return true }; return false }.count == 1)
        }
        #expect(await primary.recordedInputs().count == 1)
        let inputs = await backup.recordedInputs()
        #expect(inputs.count == 2)
        #expect(inputs.allSatisfy { $0.modelId == nil && $0.resumeSessionId == nil })
        let rows = try await database.loadAllMessages(forThread: "t0")
        let reply = try #require(rows.first { $0.role == "assistant" })
        #expect(reply.content == "done")
        #expect(reply.model == nil)
        #expect(StoredTranscriptMessage(reply).metadata["modelSelection"] == nil)
        let first = try #require(NativeDesktopFleetSource.message(from: reply)?.replyTiming)
        #expect(first.attempts == 2)
        #expect(first.reportedInputTokens == nil)
        let next = try await database.loadAllMessages(forThread: "t1")
        let answer = try #require(next.first { $0.role == "assistant" })
        let second = try #require(NativeDesktopFleetSource.message(from: answer)?.replyTiming)
        // The primary was on hold and never called during the second turn.
        #expect(answer.content == "next answer")
        #expect(second.attempts == 1)
        #expect(second.reportedInputTokens == 25)
        #expect(second.reportedOutputTokens == 2)
    }

    @Test("First visible text stays bound to the accumulated reply across attempts")
    func firstVisibleTextSurvivesAnotherAttempt() throws {
        let start = ContinuousClock.now
        var measurement = NativeReplyMeasurement()
        measurement.beginAttempt(at: start)
        measurement.observeText("first", at: start.advanced(by: .milliseconds(50)))
        measurement.beginAttempt(at: start.advanced(by: .milliseconds(100)))
        measurement.observeText("second", at: start.advanced(by: .milliseconds(150)))
        let timing = try #require(measurement.completed(input: nil, output: nil, at: start.advanced(by: .milliseconds(200))))
        #expect(timing.firstTextMS == 50)
        #expect(timing.attempts == 2)
    }

    @Test("A driver that throws before returning a stream does not count as an opened attempt")
    func failedLaunchDoesNotCountAsAnAttempt() async throws {
        let database = try DatabaseService(path: ":memory:")
        let primary = RecoveryLaunchFailure()
        let backup = RecoveryFixtureEngine(id: "grok", turns: [
            [.textDelta("started"), .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)]
        ])
        let dispatcher = TurnDispatcherActor(database: database, stallTimeoutSeconds: 1, retryDelaySeconds: 0)
        let coordinator = EngineCoordinatorActor(drivers: [primary, backup],
            botFallbackChains: ["bot": [primary.engineId, "grok"]], dispatcher: dispatcher)
        for await _ in try await coordinator.sendTurn(input: .init(threadId: "t", botId: "bot", prompt: "act")) {}
        let rows = try await database.loadAllMessages(forThread: "t")
        let answer = try #require(rows.first { $0.role == "assistant" })
        #expect(answer.content == "started")
        #expect(NativeDesktopFleetSource.message(from: answer)?.replyTiming?.attempts == 1)
    }

    @Test("A successful reply measures from the first provider call and uses only its final usage report")
    func measuredReplyWithRetry() throws {
        let start = ContinuousClock.now
        var measurement = NativeReplyMeasurement()
        #expect(measurement.completed(input: 1, output: 1, at: start) == nil)
        measurement.beginAttempt(at: start)
        measurement.beginAttempt(at: start.advanced(by: .milliseconds(500)))
        measurement.observeText(" \n\t ", at: start.advanced(by: .milliseconds(510)))
        measurement.observeText("First", at: start.advanced(by: .milliseconds(750)))
        measurement.observeText("Second", at: start.advanced(by: .milliseconds(990)))
        let timing = try #require(measurement.completed(input: 76, output: 12, at: start.advanced(by: .milliseconds(2_060))))
        #expect(timing.attempts == 2)
        #expect(timing.elapsedMS == 2_060)
        #expect(timing.firstTextMS == 750)
        #expect(timing.reportedInputTokens == 76)
        #expect(timing.reportedOutputTokens == 12)
    }

    @Test("A completed native reply stores the engine and model supplied to the winning driver")
    func dispatcherPersistsSuccessfulRoute() async throws {
        let database = try DatabaseService(path: ":memory:")
        let primary = RecoveryFixtureEngine(id: "muse", turns: [[
            .textDelta("done"), .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil),
        ]])
        let dispatcher = TurnDispatcherActor(database: database)
        let stream = try await dispatcher.dispatchTurn(
            input: .init(threadId: "primary-reply", botId: "bot", prompt: "act", modelId: "muse-wonder"),
            fallbackChain: [primary]
        )
        for await _ in stream {}
        let rows = try await database.loadAllMessages(forThread: "primary-reply")
        let prompt = try #require(rows.first { $0.role == "user" })
        let reply = try #require(rows.first { $0.role == "assistant" })
        let selection = try #require(StoredTranscriptMessage(reply).metadata["modelSelection"] as? [String: String])
        #expect(prompt.metadataJSON == nil)
        #expect(reply.model == "muse-wonder")
        #expect(selection == ["instanceId": "muse", "model": "muse-wonder"])
    }

    @Test("A quota error after a tool never replays the action on a fallback")
    func sideEffectsStaySingle() async throws {
        let primary = RecoveryFixtureEngine(id: "codex", turns: [[
            .toolCall(id: "effect", name: "write_file", argumentsJSON: "{}"),
            .error(code: "quota_exceeded", message: "Usage limit reached"),
            .completed(stopReason: "error", inputTokens: nil, outputTokens: nil)
        ]])
        let backup = RecoveryFixtureEngine(id: "grok", turns: [])
        let dispatcher = TurnDispatcherActor(retryDelaySeconds: 0)
        let stream = try await dispatcher.dispatchTurn(input: .init(threadId: "effect", botId: "bot", prompt: "write"), fallbackChain: [primary, backup])
        for await _ in stream {}
        #expect(await primary.recordedInputs().count == 1)
        #expect(await backup.recordedInputs().isEmpty)
    }

    @Test("A cancelled completion neither clears hard quota nor supplies sibling health or fallback")
    func cancelledCompletionIsNotHealthy() async throws {
        let recovery = NativeEngineRecoveryActor()
        let primary = RecoveryControlledEngine()
        let backup = RecoveryFixtureEngine(id: "backup", turns: [])
        let dispatcher = TurnDispatcherActor(stallTimeoutSeconds: 1, retryDelaySeconds: 0, recovery: recovery)
        let input = TurnInput(threadId: "cancelled", botId: "bot", prompt: "work", modelId: "model")
        let stream = try await dispatcher.dispatchTurn(input: input, fallbackChain: [primary, backup])
        let collected = Task { () -> [TurnEvent] in var events: [TurnEvent] = []; for await event in stream { events.append(event) }; return events }
        try await primary.waitForInputs(1)
        let own = NativeEngineRoute(botId: "bot", engineId: "controlled", modelId: "model")
        let peer = NativeEngineRoute(botId: "peer", engineId: "controlled", modelId: "model")
        await recovery.recordFailure(route: own, limit: .init(kind: .quota, retryAfterSeconds: 3_600))
        await recovery.recordFailure(route: peer, limit: .init(kind: .capacity, retryAfterSeconds: 120))
        await primary.finish(index: 0, reason: "cancelled")
        let events = await collected.value
        #expect(await recovery.hold(for: own)?.kind == .quota)
        #expect(await recovery.hold(for: peer)?.kind == .capacity)
        #expect(await backup.recordedInputs().isEmpty)
        #expect(events == [.error(code: "cancelled", message: "Engine turn was cancelled")])
    }

    @Test("A cancelled old dispatch cannot finish or cancel its replacement on the same thread")
    func dispatchGenerationOwnership() async throws {
        let primary = RecoveryControlledEngine(holdFirstStart: true)
        // The replacement is intentionally silent until the old reader retires.
        // A one-second quiet cutoff could independently cancel that replacement
        // during scheduler contention, indistinguishable from a stale Stop.
        let dispatcher = TurnDispatcherActor(retryDelaySeconds: 0)
        let input = TurnInput(threadId: "same-thread", botId: "bot", prompt: "old")
        let oldStream = try await dispatcher.dispatchTurn(input: input, fallbackChain: [primary])
        let oldReader = Task { for await _ in oldStream {} }
        try await primary.waitForInputs(1)
        await dispatcher.cancelTurn(threadId: input.threadId)
        let newStream = try await dispatcher.dispatchTurn(input: .init(threadId: input.threadId, botId: "bot", prompt: "new"), fallbackChain: [primary])
        let newReader = Task { for await _ in newStream {} }
        try await primary.waitForInputs(2)
        oldReader.cancel()
        await oldReader.value
        for _ in 0..<10 { await Task.yield() }
        #expect(await primary.cancellations == 1)
        await primary.releaseFirstStart()
        try await primary.waitForFirstStartReleased()
        for _ in 0..<10 { await Task.yield() }
        #expect(await dispatcher.isTurnActive(threadId: input.threadId))
        #expect(await dispatcher.isBotActive(botId: input.botId))
        do {
            _ = try await dispatcher.dispatchTurn(input: input, fallbackChain: [primary])
            Issue.record("An old dispatch removed its replacement's active-turn guard")
        } catch {
            guard let engineError = error as? EngineDriverError, case .turnAlreadyActive(let thread) = engineError else { Issue.record("Unexpected active-turn error"); return }
            #expect(thread == input.threadId)
        }
        await primary.finish(index: 1)
        await newReader.value
        #expect(await primary.cancellations == 1)
        #expect(await dispatcher.isTurnActive(threadId: input.threadId) == false)
    }
}

private actor RecoveryControlledEngine: EngineDriver {
    nonisolated let engineId = "controlled"
    private let holdFirstStart: Bool
    private var starts: [AsyncStream<TurnEvent>.Continuation] = []
    private var firstRelease: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private(set) var cancellations = 0
    init(holdFirstStart: Bool = false) { self.holdFirstStart = holdFirstStart }
    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        starts.append(continuation)
        if starts.count == 1, holdFirstStart {
            await withCheckedContinuation { firstRelease = $0 }
            firstReleased = true
        }
        return stream
    }
    func cancelTurn(threadId: String) async { cancellations += 1 }
    func releaseFirstStart() { firstRelease?.resume(); firstRelease = nil }
    func finish(index: Int, reason: String = "end_turn") {
        starts[index].yield(.completed(stopReason: reason, inputTokens: nil, outputTokens: nil))
        starts[index].finish()
    }
    func waitForInputs(_ count: Int) async throws {
        for _ in 0..<300 {
            if starts.count >= count { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        Issue.record("A fixture dispatch did not start")
    }
    func waitForFirstStartReleased() async throws {
        for _ in 0..<300 {
            if firstReleased { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        Issue.record("The old dispatch did not release")
    }
}

private actor RecoveryLaunchFailure: EngineDriver {
    nonisolated let engineId = "unavailable"
    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        throw EngineDriverError.protocolError(code: "missing_thread_id", message: "No thread opened")
    }
    func cancelTurn(threadId: String) async {}
}

private actor RecoveryFixtureEngine: EngineDriver {
    nonisolated let engineId: String
    private var turns: [[TurnEvent]]
    private var inputs: [TurnInput] = []
    init(id: String, turns: [[TurnEvent]]) { engineId = id; self.turns = turns }
    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        inputs.append(input)
        let events = turns.isEmpty ? [.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)] : turns.removeFirst()
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
    func cancelTurn(threadId: String) async {}
    func recordedInputs() -> [TurnInput] { inputs }
}
