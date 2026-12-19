import Foundation
import Testing
@testable import CompanionCore

@Suite("Native scheduled turn admission")
struct NativeScheduledAdmissionTests {
    @Test("A busy thread skips the claim and can retry after the current turn finishes")
    func busyAdmissionRetriesAfterTurnFinishes() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "ordinary")
        let ordinary = try await coordinator.sendTurn(input: input)
        try await driver.waitForCall(threadID: input.threadId)
        let claimCount = ScheduledAdmissionCounter()

        let refused = try await coordinator.sendScheduledTurn(input: input) {
            await claimCount.increment()
            return true
        }

        #expect(refused == nil)
        #expect(await claimCount.value == 0)
        #expect(await driver.callCount == 1)

        await driver.finish(threadID: input.threadId)
        for await _ in ordinary {}
        #expect(await coordinator.isBotActive(botId: input.botId) == false)

        let retry = try await coordinator.sendScheduledTurn(input: input) {
            await claimCount.increment()
            return true
        }

        let retryStream = try #require(retry)
        #expect(await claimCount.value == 1)
        try await driver.waitForCall(threadID: input.threadId)
        #expect(await driver.callCount == 2)
        await driver.finish(threadID: input.threadId)
        for await _ in retryStream {}
        #expect(await coordinator.isTurnActive(threadId: input.threadId) == false)
    }

    @Test("The claim window reports busy and blocks ordinary and room sends")
    func claimWindowBlocksConflictingSends() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "scheduled-thread", botId: "bot-a", prompt: "scheduled")

        let scheduled = try await coordinator.sendScheduledTurn(input: input) {
            #expect(await coordinator.isTurnActive(threadId: input.threadId))
            #expect(await coordinator.isBotActive(botId: input.botId))

            await #expect(throws: EngineDriverError.turnAlreadyActive(threadId: input.threadId)) {
                _ = try await coordinator.sendTurn(input: input)
            }
            await #expect(throws: EngineDriverError.turnAlreadyActive(threadId: "room-thread")) {
                _ = try await coordinator.sendRoomTurn(input: TurnInput(
                    threadId: "room-thread", botId: input.botId, prompt: "room"
                ))
            }
            return true
        }

        let scheduledStream = try #require(scheduled)
        try await driver.waitForCall(threadID: input.threadId)
        #expect(await driver.callCount == 1)
        #expect(await coordinator.isBotActive(botId: input.botId))
        await driver.finish(threadID: input.threadId)
        for await _ in scheduledStream {}
        #expect(await coordinator.isBotActive(botId: input.botId) == false)
    }

    @Test("A false claim releases admission without starting the provider")
    func falseClaimReleasesAdmission() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "retry")

        let refused = try await coordinator.sendScheduledTurn(input: input) {
            #expect(await coordinator.isTurnActive(threadId: input.threadId))
            return false
        }

        #expect(refused == nil)
        #expect(await driver.callCount == 0)
        #expect(await coordinator.isTurnActive(threadId: input.threadId) == false)
        #expect(await coordinator.isBotActive(botId: input.botId) == false)

        let accepted = try await coordinator.sendScheduledTurn(input: input) { true }
        let acceptedStream = try #require(accepted)
        try await driver.waitForCall(threadID: input.threadId)
        #expect(await driver.callCount == 1)
        await driver.finish(threadID: input.threadId)
        for await _ in acceptedStream {}
    }

    @Test("A throwing claim releases admission and leaves the provider untouched")
    func throwingClaimReleasesAdmission() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "retry after error")

        await #expect(throws: ScheduledAdmissionTestError.claimFailed) {
            _ = try await coordinator.sendScheduledTurn(input: input) {
                #expect(await coordinator.isBotActive(botId: input.botId))
                throw ScheduledAdmissionTestError.claimFailed
            }
        }

        #expect(await driver.callCount == 0)
        #expect(await coordinator.isTurnActive(threadId: input.threadId) == false)
        #expect(await coordinator.isBotActive(botId: input.botId) == false)

        let retry = try await coordinator.sendScheduledTurn(input: input) { true }
        let retryStream = try #require(retry)
        try await driver.waitForCall(threadID: input.threadId)
        #expect(await driver.callCount == 1)
        await driver.finish(threadID: input.threadId)
        for await _ in retryStream {}
    }

    @Test("Queue shutdown after a claim blocks installation even while the coordinator remains open")
    func stoppingQueueBeforeInstallation() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "stop before launch")
        let queue = NativeMacQueueAuthorization()
        let attempt = NativeMacQueueAuthorization(runtime: queue)
        await #expect(throws: EngineDriverError.cancelled(threadId: input.threadId)) {
            _ = try await coordinator.sendScheduledTurn(input: input, authorization: attempt) {
                queue.invalidate()
                return true
            }
        }
        #expect(await driver.callCount == 0)
        #expect(await coordinator.activeTurnCount() == 0)
        try await coordinator.shutdownAndDrain()
        let afterShutdown = try await coordinator.sendScheduledTurn(input: input) {
            Issue.record("A stopped coordinator must not claim work")
            return true
        }
        #expect(afterShutdown == nil)
    }

    @Test("Cancellation during claim cancels before provider admission")
    func cancellationDuringClaimCancelsScheduledTurn() async throws {
        let driver = ScheduledAdmissionFixtureEngine()
        let coordinator = EngineCoordinatorActor(drivers: [driver], botFallbackChains: ["bot-a": ["fixture"]])
        let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "cancel")

        await #expect(throws: EngineDriverError.cancelled(threadId: input.threadId)) {
            _ = try await coordinator.sendScheduledTurn(input: input) {
                #expect(await coordinator.isBotActive(botId: input.botId))
                await coordinator.cancelTurn(threadId: input.threadId)
                return true
            }
        }

        #expect(await driver.callCount == 0)
        #expect(await coordinator.isTurnActive(threadId: input.threadId) == false)
        #expect(await coordinator.isBotActive(botId: input.botId) == false)
    }
}

private actor ScheduledAdmissionFixtureEngine: EngineDriver {
    nonisolated let engineId = "fixture"
    private(set) var callCount = 0
    private var continuations: [String: AsyncStream<TurnEvent>.Continuation] = [:]

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        callCount += 1
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        continuations[input.threadId] = continuation
        return stream
    }

    func waitForCall(threadID: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while continuations[threadID] == nil {
            if clock.now >= deadline { throw ScheduledAdmissionTestError.driverTimeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish(threadID: String) {
        guard let continuation = continuations.removeValue(forKey: threadID) else { return }
        continuation.yield(.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
        continuation.finish()
    }

    func cancelTurn(threadId: String) async {
        continuations.removeValue(forKey: threadId)?.finish()
    }
}

private actor ScheduledAdmissionCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}

private enum ScheduledAdmissionTestError: Error, Equatable {
    case claimFailed, driverTimeout
}
