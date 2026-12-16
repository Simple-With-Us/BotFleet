import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Interactive Approvals", .timeLimit(.minutes(1)))
struct NativeInteractiveApprovalTests {
    @Test func anUnobservedTurnCannotBlockTheProvider() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let turn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()))
        #expect(await turn.request(tool: "shell", description: "No answer surface") == nil)
    }

    @Test func revocationWinsAgainstAnAlreadyAuthenticatedDecision() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let turn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let waiter = Task { await turn.request(tool: "Fixture Tool", description: "Review fixture update") }
        guard case .opened(let request) = await events.next() else { Issue.record("No pending approval"); return }
        let authorization = NativeApprovalAuthorization()
        #expect(authorization.revoke(ifPersisted: { true }))
        #expect(!(await broker.respond(threadID: "thread", requestID: request.id, generation: turn.generation,
                                       decision: .allowOnce, authorization: authorization)))
        #expect(await broker.pendingRequests() == [request])
        #expect(await broker.respond(threadID: "thread", requestID: request.id, decision: .deny))
        #expect(await waiter.value == .deny)
    }

    @Test func requestsAreExactOneShotAndDoNotCrossTurnGenerations() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let generation = UUID()
        let turn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: generation))
        #expect(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()) == nil)
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let waiter = Task { await turn.request(tool: "shell", description: "Fixture request") }
        guard case .opened(let request) = await events.next() else { Issue.record("No pending approval"); return }
        #expect(request.generation == generation)
        #expect(await broker.observation().pending == [request])
        #expect(!(await broker.respond(threadID: "other", requestID: request.id, decision: .allowOnce)))
        #expect(!(await broker.respond(threadID: "thread", requestID: request.id, generation: UUID(), decision: .allowOnce)))
        async let allow = broker.respond(threadID: "thread", requestID: request.id, decision: .allowOnce)
        async let deny = broker.respond(threadID: "thread", requestID: request.id, decision: .deny)
        let (didAllow, didDeny) = await (allow, deny)
        #expect(didAllow != didDeny)
        let decision: NativeInteractiveApprovalBroker.Decision = didAllow ? .allowOnce : .deny
        #expect(await waiter.value == decision)
        #expect(await events.next() == .settled(request, decision))

        await broker.closeTurn(turn)
        let nextTurn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()))
        await broker.closeTurn(turn)
        #expect(await turn.request(tool: "shell", description: "Expired") == nil)
        let nextWaiter = Task { await nextTurn.request(tool: "shell", description: "Fixture request") }
        guard case .opened(let nextRequest) = await events.next() else { Issue.record("No next approval"); return }
        #expect(nextRequest.id != request.id)
        #expect(!(await broker.respond(threadID: "thread", requestID: request.id, decision: .allowOnce)))
        await broker.closeTurn(nextTurn)
        #expect(await nextWaiter.value == nil)
        #expect(await events.next() == .settled(nextRequest, nil))
    }

    @Test func providerClosureRejectsQuestionAnswerBeforeWaiterCancellation() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let turn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()))
        let question = try #require(NativeInteractiveApprovalBroker.Question(
            title: "Report format", prompt: "Which format should I use?",
            choices: [.init(label: "Summary", detail: "Include the main points.")]
        ))
        let providerGate = NativeApprovalAuthorization()
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let waiter = Task { await turn.ask(question, providerGate: providerGate) }
        let opened = await events.next()
        guard case .opened(let request) = opened else {
            Issue.record("No pending question")
            waiter.cancel()
            return
        }

        providerGate.invalidate()
        let accepted = await broker.answer(
            threadID: "thread", requestID: request.id, generation: turn.generation,
            choice: "Summary", authorization: nil
        )
        #expect(!accepted)
        #expect(await waiter.value == nil)
        #expect(await events.next() == .questionSettled(request, nil))
        #expect(await turn.ask(question, providerGate: providerGate) == nil)
        #expect(await broker.pendingRequests().isEmpty)
    }

    @Test func timeoutAndCancellationReleaseWaitersWithoutApproval() async throws {
        let broker = NativeInteractiveApprovalBroker(timeout: .milliseconds(20))
        let turn = try #require(await broker.openTurn(threadID: "thread", botID: "bot", generation: UUID()))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        #expect(await turn.request(tool: "shell", description: "Wait for timeout") == nil)
        guard case .opened(let request) = await events.next() else { Issue.record("No pending approval"); return }
        #expect(await events.next() == .settled(request, nil))
        #expect(!(await broker.respond(threadID: "thread", requestID: request.id, decision: .allowOnce)))

        let waiter = Task { await turn.request(tool: "shell", description: "Wait for cancellation") }
        guard case .opened(let cancelled) = await events.next() else { Issue.record("No pending approval"); return }
        waiter.cancel()
        #expect(await waiter.value == nil)
        #expect(await events.next() == .settled(cancelled, nil))
    }

    @Test func aTurnStopInvalidatesAnAlreadyClaimedProviderWrite() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let stopGate = NativeApprovalAuthorization()
        let deviceGate = NativeApprovalAuthorization()
        let turn = try #require(await broker.openTurn(
            threadID: "original", botID: "bot", generation: UUID(), authorization: stopGate,
            deviceAuthorization: deviceGate
        ))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let waiter = Task { await turn.requestForDelivery(tool: "Fixture Tool", description: "Fixture request") }
        guard case .opened(let request) = await events.next() else { throw FixtureError.missingApproval }
        let accepted = Task {
            await broker.respondAndWaitForDelivery(
                threadID: "original", requestID: request.id, generation: turn.generation,
                decision: .allowOnce, authorization: deviceGate
            )
        }
        let response = try #require(await waiter.value)
        #expect(response.value == .allowOnce)
        #expect(response.canDeliver)
        stopGate.invalidate()
        #expect(!response.canDeliver)
        response.recordDelivery(false)
        #expect(!(await accepted.value))
        #expect(await events.next() == .settled(request, nil))
        await broker.closeTurn(turn)
    }

    @Test func threadKeysAndCloseUseExactUTF8() async throws {
        let broker = NativeInteractiveApprovalBroker()
        let original = "Café"
        let lookalike = original.decomposedStringWithCanonicalMapping
        let first = try #require(await broker.openTurn(threadID: original, botID: "first", generation: UUID()))
        let second = try #require(await broker.openTurn(threadID: lookalike, botID: "second", generation: UUID()))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let waiter = Task { await second.request(tool: "Fixture Tool", description: "Fixture request") }
        guard case .opened(let request) = await events.next() else { throw FixtureError.missingApproval }
        #expect(!(await broker.respond(threadID: original, requestID: request.id, decision: .allowOnce)))
        await broker.closeTurn(first)
        #expect(await broker.pendingRequests() == [request])
        #expect(await broker.respond(threadID: lookalike, requestID: request.id, decision: .deny))
        #expect(await waiter.value == .deny)
        await broker.closeTurn(second)
    }

    @Test(arguments: [NativeInteractiveApprovalBroker.Decision.allowOnce, .deny])
    func acpSelectsOnlyTheExactOneShotOption(decision: NativeInteractiveApprovalBroker.Decision) async throws {
        let original = try #require(EngineReplayHarness.grokFixtures().first { $0.id == "grok-turn-18" })
        let request = #"{"jsonrpc":"2.0","id":"provider-id","method":"session/request_permission","params":{"sessionId":"fixture-session","toolCall":{"toolCallId":"internal-ask","kind":"edit","title":"Fixture edit"},"options":[{"optionId":"always","kind":"allow_always"},{"optionId":"once","kind":"allow_once"},{"optionId":"never","kind":"reject_always"},{"optionId":"reject","kind":"reject_once"}]}}"#
        let fixture = EngineReplayFixture(
            id: original.id, family: original.family, title: original.title, input: original.input,
            expectedSpawnSpec: original.expectedSpawnSpec,
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"fixture-session"}"#),
                .onClientRequest(method: "session/prompt", replyResultJSON: #"{"stopReason":"end_turn"}"#, serverRequestJSON: request),
            ], expectedEvents: []
        )
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let driver = AcpProcessRunner(harnessKind: .grok, launcher: launcher)
        let reply = try await decide(fixture: fixture, driver: driver, launcher: launcher, decision: decision)
        #expect(reply["id"] as? String == "provider-id")
        let result = try #require(reply["result"] as? [String: Any])
        let outcome = try #require(result["outcome"] as? [String: String])
        #expect(outcome == ["outcome": "selected", "optionId": decision == .allowOnce ? "once" : "reject"])
    }

    @Test(arguments: [NativeInteractiveApprovalBroker.Decision.allowOnce, .deny])
    func codexRespondsToTheExactProviderRequest(decision: NativeInteractiveApprovalBroker.Decision) async throws {
        let fixture = try #require(EngineReplayHarness.codexFixtures().first { $0.id == "codex-turn-16" })
        let launcher = ScriptedProcessLauncher(fixture: fixture)
        let driver = CodexAppServerRunner(launcher: launcher)
        let reply = try await decide(fixture: fixture, driver: driver, launcher: launcher, decision: decision)
        #expect(reply["id"] as? Int == 701)
        #expect(reply["result"] as? [String: String] == ["decision": decision == .allowOnce ? "accept" : "decline"])
    }

    private func decide(
        fixture: EngineReplayFixture, driver: any EngineDriver, launcher: ScriptedProcessLauncher,
        decision: NativeInteractiveApprovalBroker.Decision
    ) async throws -> [String: Any] {
        let input = fixture.input
        let broker = NativeInteractiveApprovalBroker(timeout: .seconds(5))
        let generation = UUID()
        let turn = try #require(await broker.openTurn(threadID: input.threadId, botID: input.botId, generation: generation))
        let observation = await broker.observation()
        var events = observation.events.makeAsyncIterator()
        let stream = try await turn.withProviderContext { try await driver.sendTurn(input: input) }
        let finished = Task {
            for await _ in stream {}
        }
        guard case .opened(let request) = await events.next() else { throw FixtureError.missingApproval }
        #expect(request.threadID == input.threadId)
        #expect(request.botID == input.botId)
        #expect(request.generation == generation)
        #expect(await broker.respondAndWaitForDelivery(
            threadID: input.threadId, requestID: request.id, generation: generation,
            decision: decision, authorization: nil
        ))
        await finished.value
        await broker.closeTurn(turn)
        let raw = try #require(await launcher.getCapturedStdinLines().last)
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }
}

private enum FixtureError: Error {
    case missingApproval
}
