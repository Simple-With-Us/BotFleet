import Foundation
import Testing
@testable import CompanionCore

@Suite("Paired Native Chat Interactions", .timeLimit(.minutes(1)))
struct NativeCompanionChatInteractionTests {
    private let botID = "fixture-bot"
    private let threadID = "thread-\u{00E9}"
    private let siblingID = "thread-e\u{0301}"

    @Test(arguments: [false, true], [false, true])
    func windowRetiresItsBrokerBeforeTheNextOwner(cancel: Bool, pairedReplacement: Bool) async throws {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(.init(id: botID, name: "Fixture", threadId: threadID, createdAt: 1, rawJSON: "{}"))
        try await database.upsertThread(.init(id: threadID, title: "Conversation", botId: botID))
        let foreground = NativeForegroundChatActivity()
        let dispatcher = TurnDispatcherActor(database: database)
        let driver = ConsecutiveWindowDriver()
        let chat = NativeCompanionChat(database: database, foreground: foreground, stop: { thread, message in
            await dispatcher.cancelTurn(threadId: thread, userMessageId: message)
        }, send: { bot, thread, text, message in
            let events = try await dispatcher.dispatchTurn(
                input: .init(threadId: thread, botId: bot, prompt: text), fallbackChain: [driver],
                origin: .companion(userMessageId: message, roomId: nil)
            )
            return NativeDesktopChatFrames.frames(from: events, threadId: thread)
        })
        foreground.bindApprovalBroker(chat)
        let access = NativeWindowApprovalAccess()
        access.setLinkedDevices(["linked"])
        await chat.setWindowApprovalAccess(access)
        var frames = await chat.events().makeAsyncIterator()
        var launches = driver.launches.makeAsyncIterator()
        let destination = NativeCompanionChat.Destination(botId: botID, threadId: threadID)
        let input = TurnInput(threadId: threadID, botId: botID, prompt: "First prompt")
        func sendWindow() async throws -> AsyncStream<TurnEvent> {
            let scope = NativeCodexPresetScope(questions: .init(), threadId: input.threadId, botId: input.botId)
            return try await NativeCodexPresetScope.$current.withValue(scope) {
                try await dispatcher.dispatchTurn(input: input, fallbackChain: [driver], origin: .macWindow, foreground: foreground)
            }
        }

        let first = try await sendWindow()
        let firstDrain = Task { for await _ in first {} }
        defer { firstDrain.cancel() }
        let firstLaunch = try #require(await launches.next())
        let generation = try #require(firstLaunch.generation)
        #expect(firstLaunch.isWindow == true)
        await #expect(throws: NativeCompanionChat.Failure.busy) {
            _ = try await chat.submit(destination, text: "Too early", requestID: "early-replacement", deviceID: "linked")
        }
        if cancel { await dispatcher.cancelTurn(threadId: threadID) }
        else { await driver.finish(threadID: threadID) }
        while let event = await frames.next() {
            if case .foregroundTerminal(let ended, let reason) = event, ended == destination {
                #expect(reason == (cancel ? .aborted : .completed))
                break
            }
        }

        // Submit at the terminal event rather than waiting on the old consumer.
        let replacement: Task<Void, Never>?
        if pairedReplacement {
            _ = try await chat.submit(destination, text: "Replacement", requestID: "replacement", deviceID: "linked")
            replacement = nil
        } else {
            let next = try await sendWindow()
            replacement = Task { for await _ in next {} }
        }
        defer { replacement?.cancel() }
        let nextLaunch = try #require(await launches.next())
        let nextGeneration = try #require(nextLaunch.generation)
        #expect(nextGeneration != generation)
        #expect(nextLaunch.isWindow == !pairedReplacement)
        await driver.finish(threadID: threadID)
        if pairedReplacement {
            while let event = await frames.next() {
                if case .frame(.runtime(let ending)) = event, ending.type == "turn.completed" { break }
            }
            await waitForIdle(&frames, destination: destination)
        } else {
            await replacement?.value
        }
        await firstDrain.value
    }

    @Test func watchdogDroppingTheWindowQuestionMarkerDoesNotRetryItsPrompt() async throws {
        let database = try DatabaseService(path: ":memory:")
        let foreground = NativeForegroundChatActivity()
        let dispatcher = TurnDispatcherActor(stallTimeoutSeconds: 0.02, maxRetriesPerEngine: 1, retryDelaySeconds: 0)
        let driver = WindowWatchdogDriver()
        let chat = NativeCompanionChat(database: database, foreground: foreground, stop: { _, _ in }, send: { _, _, _, _ in
            throw NativeCompanionChat.Failure.unavailable
        })
        foreground.bindApprovalBroker(chat)
        let access = NativeWindowApprovalAccess()
        access.setLinkedDevices(["linked"])
        await chat.setWindowApprovalAccess(access)
        var pairedEvents = await chat.events().makeAsyncIterator()
        let scope = NativeCodexPresetScope(questions: .init(), threadId: threadID, botId: botID)
        let input = TurnInput(threadId: threadID, botId: botID, prompt: "Question during watchdog teardown")
        let stream = try await NativeCodexPresetScope.$current.withValue(scope) {
            try await dispatcher.dispatchTurn(input: input, fallbackChain: [driver], origin: .macWindow, foreground: foreground)
        }
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }
        #expect(await driver.presentedAtWatchdogStop)
        #expect(await driver.sends == 1)
        #expect(!events.contains(.questionPresented))
        #expect(events.contains { event in
            if case .error(code: "stall_timeout", message: _) = event { return true }
            return false
        })
        // The relay projection can already have been delivered or may be overtaken by teardown.
        // Both cases must produce exactly one terminal event for this generation.
        while let event = await pairedEvents.next() {
            if case .foregroundTerminal(_, let ending) = event {
                #expect(ending == .failed)
                break
            }
        }
    }

    @Test func deferredStreamCanRegisterAWindowApprovalAndPreventRetry() async throws {
        let broker = NativeInteractiveApprovalBroker(timeout: .seconds(2))
        let window = try #require(await broker.openTurn(
            threadID: threadID, botID: botID, generation: UUID(), authorization: nil, isWindow: true
        ))
        let observation = await broker.observation()
        let respond = Task {
            var events = observation.events.makeAsyncIterator()
            guard case .opened(let request) = await events.next() else { return false }
            return await broker.respond(
                threadID: request.threadID, requestID: request.id, generation: request.generation, decision: .deny
            )
        }
        defer { respond.cancel() }

        let dispatcher = TurnDispatcherActor(maxRetriesPerEngine: 1, retryDelaySeconds: 0)
        let driver = DeferredWindowApprovalDriver()
        let input = TurnInput(threadId: threadID, botId: botID, prompt: "Approval during stream consumption")
        let stream = try await window.withProviderContext {
            try await dispatcher.dispatchTurn(input: input, fallbackChain: [driver], origin: .macWindow)
        }
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }
        await broker.closeTurn(window)
        respond.cancel()

        #expect(await respond.value)
        #expect(await driver.decision == .deny)
        #expect(await driver.sends == 1)
        #expect(events == [.error(code: "stall_timeout", message: "Fixture failure after approval")])
    }

    @Test func persistedReplayBelongsToTheOriginalPairing() async throws {
        let (original, driver, database) = try await fixture()
        let destination = NativeCompanionChat.Destination(botId: botID, threadId: threadID)
        let requestID = "fixture-replay"
        let text = "Send once"
        var frames = await original.events().makeAsyncIterator()
        let accepted = try await original.submit(destination, text: text, requestID: requestID, deviceID: "original")
        #expect(accepted.messageId == requestID)
        let echoed = try #require(await nextPrompt(&frames))
        #expect(echoed.id == requestID)
        #expect(echoed.text == text)
        let originalGeneration = try #require(await original.generation(for: destination))
        #expect(await original.interrupt(destination, generation: originalGeneration))

        // A fresh actor has no record of the first admission except the durable prompt.
        let restarted = makeChat(database, driver: driver)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await restarted.submit(destination, text: text, requestID: requestID, deviceID: "replacement")
        }
        let retry = try await restarted.submit(destination, text: text, requestID: requestID, deviceID: "original")
        #expect(retry == accepted)
        #expect(await restarted.generation(for: destination) == nil)
        #expect(try await database.loadRecentMessages(forThread: threadID).messages.map(\.id) == [requestID])

        let independent = try await restarted.submit(
            destination, text: text, requestID: "replacement-send", deviceID: "replacement"
        )
        #expect(independent.messageId == "replacement-send")
        let rows = try await database.loadRecentMessages(forThread: threadID).messages
        #expect(Set(rows.map(\.id)) == [requestID, independent.messageId])
    }

    @Test func anUnownedLegacyPromptCannotSupplyAReplayReceipt() async throws {
        let (chat, _, database) = try await fixture()
        let legacy = MessageRecord(id: "legacy-request", threadId: threadID, role: "user", content: "Stored prompt")
        try await database.insertMessage(legacy)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await chat.submit(
                .init(botId: botID, threadId: threadID), text: legacy.content, requestID: legacy.id,
                deviceID: "fixture"
            )
        }
        #expect(try await database.loadMessage(id: legacy.id) == legacy)
    }

    @Test func onlyTheExactLiveRequestCanDeliverAndSettle() async throws {
        let (chat, driver, database) = try await fixture()
        var events = await chat.events().makeAsyncIterator()
        let device = NativeApprovalAuthorization()
        let revoked = NativeApprovalAuthorization()
        revoked.invalidate()
        let requestID = "fixture-permission"
        await #expect(throws: NativeCompanionChat.Failure.invalidRequestID) {
            _ = try await chat.submit(
                .init(botId: botID, threadId: threadID), text: "Permission", requestID: "native-approval-forged",
                deviceID: "original", authorization: device
            )
        }
        let receipt = try await chat.submit(
            .init(botId: botID, threadId: threadID), text: "Permission", requestID: requestID,
            deviceID: "original", authorization: device
        )
        #expect(receipt.messageId == requestID)
        let opened = try #require(await nextCard(&events, patch: false))
        let card = try #require(opened.card)
        let request = try #require(card.requestId)
        #expect(card.isPending && card.isPermission)
        #expect(card.options == ["Allow Once", "Deny"])
        let linked = await chat.approvalSnapshot(windowAuthorization: NativeApprovalAuthorization())
        #expect(linked.messages[Data(threadID.utf8)] == [opened])
        #expect(linked.windowThreadIDs.isEmpty)
        #expect(await chat.approvalSnapshot().messages[Data(siblingID.utf8)] == nil)
        #expect(!(await chat.respondToApproval(threadId: siblingID, requestId: request, allow: true, authorization: device)))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Allow Once", authorization: device)))
        #expect(!(await chat.respondToApproval(threadId: threadID, requestId: request, allow: true, authorization: revoked)))
        #expect(await chat.respondToApproval(threadId: threadID, requestId: request, allow: false, authorization: device))
        #expect(await driver.deliveries == ["deny"])
        #expect(!(await chat.respondToApproval(threadId: threadID, requestId: request, allow: true, authorization: device)))
        let settled = try #require(await nextCard(&events, patch: true))
        #expect(settled.id == opened.id)
        #expect(settled.card?.answered == "Deny")
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [settled])
        #expect(await chat.approvalSnapshot(windowAuthorization: NativeApprovalAuthorization()).windowThreadIDs.isEmpty)
        #expect(try await database.loadMessage(id: settled.id) == nil)
    }

    @Test func revocationAndStopDismissOnlyTheCapturedTurn() async throws {
        let (chat, driver, _) = try await fixture()
        var events = await chat.events().makeAsyncIterator()
        let oldDevice = NativeApprovalAuthorization()
        let newDevice = NativeApprovalAuthorization()
        let destination = NativeCompanionChat.Destination(botId: botID, threadId: threadID)
        _ = try await chat.submit(destination, text: "Question", requestID: "first", deviceID: "original", authorization: oldDevice)
        let initialGeneration = try #require(await chat.generation(for: destination))
        let first = try #require(await nextCard(&events, patch: false))
        let request = try #require(first.card?.requestId)
        #expect(first.card?.isPermission == false)
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "summary", authorization: newDevice)))
        await chat.closeInteractions(deviceID: "different-device")
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [first])

        oldDevice.invalidate()
        await chat.closeInteractions(deviceID: "original")
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: newDevice)))
        let expired = try #require(await nextCard(&events, patch: true))
        #expect(expired.id == first.id && expired.card?.dismissed == true)
        if await chat.generation(for: destination) != nil { await waitForIdle(&events, destination: destination) }

        _ = try await chat.submit(destination, text: "Question", requestID: "second", deviceID: "replacement", authorization: newDevice)
        let second = try #require(await nextCard(&events, patch: false))
        let secondRequest = try #require(second.card?.requestId)
        #expect(first.id != second.id)
        #expect(!(await chat.interrupt(destination, generation: initialGeneration)))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: newDevice)))
        #expect(await chat.approvalSnapshot().messages[Data(threadID.utf8)] == [second])
        let replacementGeneration = try #require(await chat.generation(for: destination))
        #expect(await chat.interrupt(destination, generation: replacementGeneration))
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: secondRequest, answer: "Summary", authorization: newDevice)))
        let stopped = try #require(await nextCard(&events, patch: true))
        #expect(stopped.id == second.id && stopped.card?.dismissed == true)
        #expect(await driver.stoppedIDs == ["second"])
        #expect(await driver.deliveries.isEmpty)
    }

    @Test func failedProviderDeliveryDoesNotRecordAnAnswer() async throws {
        let (chat, driver, _) = try await fixture(deliver: false)
        var events = await chat.events().makeAsyncIterator()
        let device = NativeApprovalAuthorization()
        _ = try await chat.submit(.init(botId: botID, threadId: threadID), text: "Question", requestID: "failed", deviceID: "fixture")
        let opened = try #require(await nextCard(&events, patch: false))
        let request = try #require(opened.card?.requestId)
        #expect(!(await chat.respondToQuestion(threadId: threadID, requestId: request, answer: "Summary", authorization: device)))
        let settled = try #require(await nextCard(&events, patch: true))
        #expect(settled.id == opened.id)
        #expect(settled.card?.dismissed == true && settled.card?.answered == nil)
        #expect(await driver.deliveries.isEmpty)
    }

    private func fixture(deliver: Bool = true) async throws -> (NativeCompanionChat, PairedInteractionDriver, DatabaseService) {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(.init(id: botID, name: "Fixture", createdAt: 1, rawJSON: "{}"))
        for id in [threadID, siblingID] {
            try await database.upsertThread(.init(id: id, title: "Conversation", botId: botID))
        }
        let driver = PairedInteractionDriver(database: database, deliver: deliver)
        return (makeChat(database, driver: driver), driver, database)
    }

    private func makeChat(_ database: DatabaseService, driver: PairedInteractionDriver) -> NativeCompanionChat {
        NativeCompanionChat(database: database, stop: { _, messageID in
            await driver.stop(messageID)
        }, send: { _, threadID, text, messageID in
            try await driver.start(threadID: threadID, text: text, messageID: messageID)
        })
    }

    private func nextPrompt(_ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator) async -> Message? {
        while let event = await events.next() {
            if case .frame(.message(_, let message)) = event, message.role == .user { return message }
        }
        return nil
    }

    private func nextCard(
        _ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator, patch: Bool
    ) async -> Message? {
        while let event = await events.next() {
            if case .interaction(.message(_, let card)) = event, !patch { return card }
            if case .interaction(.messagePatch(_, let card)) = event, patch { return card }
        }
        return nil
    }

    private func waitForIdle(
        _ events: inout AsyncStream<NativeCompanionChat.Event>.AsyncIterator,
        destination: NativeCompanionChat.Destination
    ) async {
        while let event = await events.next() {
            if case .busy(let thread, false) = event, thread == destination { return }
        }
    }
}

private actor ConsecutiveWindowDriver: EngineDriver {
    struct Launch: Sendable {
        let generation: UUID?
        let isWindow: Bool?
    }

    nonisolated let engineId = "window-fixture"
    private nonisolated let channel = AsyncStream<Launch>.makeStream()
    nonisolated var launches: AsyncStream<Launch> { channel.stream }
    private var running: [String: AsyncStream<TurnEvent>.Continuation] = [:]

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        let turn = NativeInteractiveApprovalBroker.providerTurn
        let (events, continuation) = AsyncStream<TurnEvent>.makeStream()
        running[input.threadId] = continuation
        channel.continuation.yield(Launch(generation: turn?.generation, isWindow: turn?.isWindow))
        return events
    }

    func finish(threadID: String) {
        let continuation = running.removeValue(forKey: threadID)
        continuation?.yield(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
        continuation?.finish()
    }

    func cancelTurn(threadId: String) async { running.removeValue(forKey: threadId)?.finish() }
}

private actor WindowWatchdogDriver: EngineDriver {
    nonisolated let engineId = "window-watchdog-fixture"
    private let watchdogStopped = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let presented = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var stalledEvents: AsyncStream<TurnEvent>.Continuation?
    private(set) var sends = 0
    private(set) var presentedAtWatchdogStop = false

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        sends += 1
        guard sends == 1, let turn = NativeInteractiveApprovalBroker.providerTurn,
              let question = NativeInteractiveApprovalBroker.Question(
                  title: "Choose", prompt: "Which option?", choices: [.init(label: "First", detail: "")]
              ) else {
            return AsyncStream { continuation in
                continuation.yield(.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil))
                continuation.finish()
            }
        }
        let (events, continuation) = AsyncStream<TurnEvent>.makeStream()
        stalledEvents = continuation
        Task {
            defer { presented.continuation.finish() }
            var stopped = watchdogStopped.stream.makeAsyncIterator()
            _ = await stopped.next()
            _ = await turn.askForDelivery(question) { [presented] in
                presented.continuation.yield(())
                presented.continuation.finish()
            }
        }
        return events
    }

    func cancelTurn(threadId: String) async {
        var opened = presented.stream.makeAsyncIterator()
        watchdogStopped.continuation.yield(())
        watchdogStopped.continuation.finish()
        presentedAtWatchdogStop = await opened.next() != nil
        stalledEvents?.yield(.questionPresented)
        stalledEvents?.finish()
        stalledEvents = nil
    }
}

private actor DeferredWindowApprovalDriver: EngineDriver {
    nonisolated let engineId = "deferred-window-approval"
    private(set) var sends = 0
    private(set) var decision: NativeInteractiveApprovalBroker.Decision?
    private var emitted = false

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        sends += 1
        emitted = false
        let turn = try #require(NativeInteractiveApprovalBroker.providerTurn)
        return AsyncStream(unfolding: { await self.requestApproval(turn) })
    }

    private func requestApproval(_ turn: NativeInteractiveApprovalBroker.Turn) async -> TurnEvent? {
        guard !emitted else { return nil }
        emitted = true
        decision = await turn.request(tool: "Fixture Tool", description: "Fixture request")
        // The broker card is visible even if the driver never reports a permission event.
        return .error(code: "stall_timeout", message: "Fixture failure after approval")
    }

    func cancelTurn(threadId: String) async {}
}

private actor PairedInteractionDriver {
    private let database: DatabaseService
    private let deliver: Bool
    private(set) var deliveries: [String] = []
    private(set) var stoppedIDs: [String] = []

    init(database: DatabaseService, deliver: Bool) {
        self.database = database
        self.deliver = deliver
    }

    func start(threadID: String, text: String, messageID: String) async throws -> AsyncStream<Frame> {
        try await database.insertMessage(.init(id: messageID, threadId: threadID, role: "user", content: text))
        let (stream, frames) = AsyncStream<Frame>.makeStream()
        Task {
            await ask(text: text)
            frames.yield(.runtime(.init(type: "turn.completed", threadId: threadID)))
            frames.finish()
        }
        return stream
    }

    func stop(_ messageID: String) { stoppedIDs.append(messageID) }

    private func ask(text: String) async {
        guard let turn = NativeInteractiveApprovalBroker.providerTurn else { return }
        if text == "Permission" {
            guard let reply = await turn.requestForDelivery(tool: "Fixture Tool", description: "Approve a fixture?") else { return }
            let delivered = deliver && reply.canDeliver
            if delivered { deliveries.append(reply.value == .allowOnce ? "allow" : "deny") }
            reply.recordDelivery(delivered)
        } else if let question = NativeInteractiveApprovalBroker.Question(
            title: "Choose Format", prompt: "What shape?", choices: [.init(label: "Summary", detail: "A short reply")]
        ), let reply = await turn.askForDelivery(question) {
            let delivered = deliver && reply.canDeliver
            if delivered { deliveries.append(reply.value) }
            reply.recordDelivery(delivered)
        }
    }
}
