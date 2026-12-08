import Foundation
import Testing
@testable import CompanionCore

@Suite("Desktop chat on the native engine (BF-2705)")
struct NativeDesktopChatServiceTests {
    @Test("A registered native bot runs the chat message as a turn and the transcript holds both sides")
    func registeredBotRunsTurn() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )

        let stream = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "  hello there  ")
        var events: [TurnEvent] = []
        for await event in stream { events.append(event) }

        #expect(events.contains(.textDelta("hi from the native engine")))
        #expect(events.contains { if case .completed = $0 { return true } else { return false } })
        let prompts = await fixture.engine.prompts
        #expect(prompts == ["hello there"])
        let workingDirectories = await fixture.engine.workingDirectories
        #expect(workingDirectories.count == 1)
        #expect(workingDirectories.first??.hasSuffix("/bot-a") == true)

        let messages = try await fixture.database.loadMessages(forThread: "thread-a")
        #expect(messages.contains { $0.role == "user" && $0.content == "hello there" })
        #expect(messages.contains { $0.role == "assistant" })
        // The switch admission is released once the stream ends.
        #expect(await fixture.coordinator.activeTurnCount() == 0)
    }

    @Test("A trusted prompt ID is committed before acceptance and a replay cannot rerun or rewrite it")
    func trustedUserMessageIDIsInsertOnly() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )

        let messageId = "trusted-phone-message"
        #expect(try await fixture.database.loadMessage(id: messageId) == nil)
        let first = try await fixture.service.send(
            botId: "bot-a", threadId: "thread-a", text: "  original prompt  ", userMessageId: messageId
        )
        let original = try #require(try await fixture.database.loadMessage(id: messageId))
        #expect(original.threadId == "thread-a")
        #expect(original.role == "user")
        #expect(original.kind == "text")
        #expect(original.content == "original prompt")
        for await _ in first {}

        let duplicate = EngineDriverError.protocolError(
            code: "duplicate_user_message_id", message: "The message ID is already in use"
        )
        for prompt in ["original prompt", "replacement prompt"] {
            await #expect(throws: duplicate) {
                _ = try await fixture.service.send(
                    botId: "bot-a", threadId: "thread-a", text: prompt, userMessageId: messageId
                )
            }
        }
        #expect(await fixture.engine.prompts == ["original prompt"])
        #expect(try await fixture.database.loadMessage(id: messageId) == original)
        #expect(try await fixture.database.loadMessage(id: messageId + "\0suffix") == nil)
        #expect(try await fixture.database.loadMessages(forThread: "thread-a").count == 2)
        #expect(await fixture.coordinator.activeTurnCount() == 0)
        // A refused replay must release the native owner lease as well.
        try await fixture.engineSwitch.deleteDesktopBot(botId: "bot-a") { owner in
            #expect(owner == .nativeSwift)
        }
    }

    @Test("A paired Room prompt is stored in the exact member's Room conversation")
    func pairedRoomPromptIsAdmitted() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        let chat = fixture.companionChat()
        let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
        let events = await chat.events()
        async let first = chat.submit(destination, text: " hello ", requestID: "request:one", deviceID: "device-a")
        async let second = chat.submit(destination, text: "hello", requestID: "request:one", deviceID: "device-a")
        let (accepted, repeated) = try await (first, second)
        #expect(accepted.messageId == repeated.messageId)
        #expect(try await fixture.database.loadMessage(id: accepted.messageId)?.content == "hello")

        let seen = try await settledCompanionEvents(events, destination: destination)
        let prompt = seen.firstIndex { event in
            if case .frame(.message(_, let message)) = event { return message.id == accepted.messageId }
            return false
        }
        let delta = seen.firstIndex { event in
            if case .frame(.runtime(let value)) = event { return value.delta == "hi from the native engine" }
            return false
        }
        let assistant = seen.firstIndex { event in
            if case .frame(.message(_, let message)) = event { return message.role == .bot }
            return false
        }
        let completion = seen.firstIndex { event in
            if case .frame(.runtime(let value)) = event { return value.type == "turn.completed" }
            return false
        }
        #expect(try #require(prompt) < #require(delta))
        #expect(try #require(delta) < #require(assistant))
        #expect(try #require(assistant) < #require(completion))

        let reopened = fixture.companionChat()
        let replay = try await reopened.submit(destination, text: "hello", requestID: "request:one", deviceID: "device-a")
        #expect(replay.messageId == accepted.messageId)
        await #expect(throws: NativeCompanionChat.Failure.conflict) {
            _ = try await reopened.submit(destination, text: "changed", requestID: "request:one", deviceID: "device-a")
        }
        #expect(await fixture.engine.prompts == ["hello"])
    }

    enum PriorPrompt: CaseIterable, Sendable {
        case matching, differentText, wrongRole, wrongThread, missing
    }

    @Test("A shared writer's duplicate ID only replays a matching durable user prompt", arguments: PriorPrompt.allCases)
    func pairedChatRechecksDurablePromptOnDuplicate(prior: PriorPrompt) async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        let database = fixture.database
        let service = fixture.service
        let otherThreadId = UUID().uuidString
        try await database.upsertThread(ThreadRecord(id: otherThreadId, title: "Other", botId: "bot-a"))
        let chat = NativeCompanionChat(database: database) { botId, threadId, text, roomId, messageId in
            // The paired runtime already checked for an accepted prompt.
            #expect(try await database.loadMessage(id: messageId) == nil)
            if prior == .missing {
                throw EngineDriverError.protocolError(code: "duplicate_user_message_id", message: "Fixture collision")
            }
            try await database.insertMessage(MessageRecord(
                id: messageId, threadId: prior == .wrongThread ? otherThreadId : threadId,
                role: prior == .wrongRole ? "assistant" : "user",
                content: prior == .differentText ? "Unrelated fixture prompt" : text
            ))
            let events = try await service.send(
                botId: botId, threadId: threadId, text: text, roomId: roomId, userMessageId: messageId
            )
            return NativeDesktopChatFrames.frames(from: events, threadId: threadId)
        }

        let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
        let prompt = "Synthetic prompt \(UUID().uuidString)"
        let requestId = UUID().uuidString
        let deviceId = UUID().uuidString
        if prior == .matching {
            let receipt = try await chat.submit(destination, text: prompt, requestID: requestId, deviceID: deviceId)
            let stored = try #require(try await database.loadMessage(id: receipt.messageId))
            #expect(receipt.threadId == destination.threadId)
            #expect(stored.content == prompt)
            let replay = try await chat.submit(destination, text: prompt, requestID: requestId, deviceID: deviceId)
            #expect(replay.messageId == receipt.messageId)
        } else {
            await #expect(throws: NativeCompanionChat.Failure.conflict) {
                _ = try await chat.submit(destination, text: prompt, requestID: requestId, deviceID: deviceId)
            }
        }
        #expect(await chat.generation(for: destination) == nil)
        #expect(await fixture.coordinator.activeTurnCount() == 0)
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("Only the exact paired conversation can stop its native turn")
    func pairedChatStopsOnlyItsExactTurn() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        let room = try await fixture.service.createRoom(name: "Fixture Room", memberIds: ["bot-a"])
        let messageId = "paired-room-prompt"

        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: room.threadId)) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: room.threadId, text: "room prompt", userMessageId: messageId)
        }
        let stream = try await fixture.service.send(
            botId: "bot-a", threadId: room.threadId, text: "room prompt", roomId: room.id, userMessageId: messageId
        )
        let receipt = try #require(try await fixture.database.loadMessage(id: messageId))
        #expect(receipt.threadId == room.threadId)
        #expect(receipt.content == "room prompt")
        for await _ in stream {}
        #expect(await fixture.engine.prompts == ["room prompt"])
        #expect(try await fixture.database.loadThread(id: room.threadId)?.botId == nil)
        #expect(try await fixture.database.loadMessages(forThread: "thread-a").isEmpty)
    }

    @Test("Only the exact trusted prompt can stop a turn, including during teardown")
    func exactPromptStopLeavesReplacementRunning() async throws {
        let engine = HangingFixtureEngine(holdCancellation: true)
        let fixture = try await makeFixture(engine: engine)
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )

        let firstID = "fixture-first-message"
        let first = try await fixture.service.send(
            botId: "bot-a", threadId: "thread-a", text: "first", userMessageId: firstID
        )
        var firstEvents = first.makeAsyncIterator()
        #expect(await firstEvents.next() == .textDelta("working"))
        await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: "wrong-message")
        await fixture.coordinator.cancelTurn(threadId: "thread-other", userMessageId: firstID)
        #expect(await engine.cancelledThreads.isEmpty)
        #expect(await fixture.coordinator.activeTurnCount() == 1)

        let stop = Task { await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: firstID) }
        for _ in 0..<200 {
            if await engine.cancellationHeld { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.cancellationHeld)
        let repeatedStop = Task { await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: firstID) }
        #expect(await fixture.coordinator.activeTurnCount() == 1)
        await #expect(throws: NativeDesktopChatError.turnAlreadyActive(threadId: "thread-a")) {
            _ = try await fixture.service.send(
                botId: "bot-a", threadId: "thread-a", text: "blocked", userMessageId: "fixture-blocked-message"
            )
        }
        #expect(try await fixture.database.loadMessage(id: "fixture-blocked-message") == nil)
        await engine.releaseCancellation()
        await stop.value
        await repeatedStop.value
        while await firstEvents.next() != nil {}
        #expect(await engine.cancelledThreads == ["thread-a"])

        let secondID = "fixture-second-message"
        let second = try await fixture.service.send(
            botId: "bot-a", threadId: "thread-a", text: "replacement", userMessageId: secondID
        )
        var secondEvents = second.makeAsyncIterator()
        #expect(await secondEvents.next() == .textDelta("working"))
        await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: firstID)
        #expect(await engine.started == 2)
        #expect(await engine.cancelledThreads == ["thread-a"])
        #expect(await fixture.coordinator.activeTurnCount() == 1)

        await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: secondID)
        while await secondEvents.next() != nil {}
        #expect(await engine.cancelledThreads == ["thread-a", "thread-a"])
        #expect(await fixture.coordinator.activeTurnCount() == 0)
        try await fixture.engineSwitch.deleteDesktopBot(botId: "bot-a") { owner in
            #expect(owner == .nativeSwift)
        }
    }

    @Test("Paired Stop reaches the same desktop turn and refuses background work or a replaced generation")
    func pairedStopReachesTheDesktopGeneration() async throws {
        let engine = HangingFixtureEngine()
        let fixture = try await makeFixture(engine: engine)
        defer { fixture.cleanup() }
        let rawBot = #"""
        {"id":"bot-a","threadId":"thread-a","name":"Fixture","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """#
        try await fixture.database.upsertBot(StoredBotRecord(
            id: "bot-a", name: "Fixture", threadId: "thread-a", createdAt: 1, rawJSON: rawBot
        ))
        try await fixture.switchBotToNative()
        try await fixture.database.upsertThread(ThreadRecord(id: "thread-task", title: "Task", botId: "bot-a"))
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        let runtime = NativeRuntimeServices(
            database: fixture.database, engineCoordinator: fixture.coordinator, engineSwitch: fixture.engineSwitch,
            workspaceSource: DatabaseBotWorkspaceSource(database: fixture.database, workspacesRoot: fixture.base),
            processOwnershipSource: NoFixtureProcesses()
        )
        let pairedToken = UUID().uuidString
        let server = NativeCompanionServer(
            database: fixture.database, pairedTokens: [pairedToken], nativeRuntime: runtime,
            nativeChat: fixture.companionChat()
        )
        let authorization = ["Authorization": "Bearer \(pairedToken)"]
        func stop(_ threadId: String, authenticated: Bool = true) async throws -> Int {
            let body = try JSONSerialization.data(withJSONObject: ["threadId": threadId])
            let headers = authenticated ? authorization : [:]
            return await server.handleRequest(CompanionHTTPRequest(
                method: "POST", path: "/api/bots/bot-a/interrupt", headers: headers, body: body
            )).statusCode
        }

        func frames(since: String? = nil) async throws -> [StreamFrame] {
            let response = await server.handleRequest(CompanionHTTPRequest(
                method: "GET", path: "/api/events", queryItems: since.map { ["since": $0] } ?? [:],
                headers: authorization
            ))
            var parser = SSEParser()
            return try response.bodyString.components(separatedBy: "\n").compactMap { line in
                guard let event = parser.line(line) else { return nil }
                return try JSONDecoder().decode(StreamFrame.self, from: Data(event.data.utf8))
            }
        }

        let desktop = try await fixture.service.sendFromMacWindow(
            botId: "bot-a", threadId: "thread-a", text: "Desktop turn"
        )
        let initial = try #require(try await frames().first)
        guard case .hello(let cursor, false) = initial.frame else {
            Issue.record("Expected a fresh paired event cursor")
            return
        }
        let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
        let dispatch = fixture.coordinator
        let generation = try #require(await dispatch.desktopTurnGeneration(for: destination))
        let roster = await server.handleRequest(CompanionHTTPRequest(
            method: "GET", path: "/api/bots", queryItems: ["messages": "0"],
            headers: ["Authorization": "Bearer \(pairedToken)"]
        ))
        struct Roster: Decodable { let bots: [Bot] }
        let bot = try #require(JSONDecoder().decode(Roster.self, from: roster.body).bots.first)
        #expect(bot.busy == true)
        #expect(bot.inflightThreadId == "thread-a")
        #expect(try await stop("thread-a", authenticated: false) == 401)
        #expect(try await stop("thread-task") == 409)
        #expect(await engine.cancelledThreads.isEmpty)
        try #require(try await stop("thread-a") == 200)
        let updates = try await frames(since: cursor)
        #expect(updates.contains { update in
            if case .bot(let bot) = update.frame { return bot.id == "bot-a" && bot.busy == false && bot.inflightThreadId == nil }
            return false
        })
        for await _ in desktop {}

        let replacement = try await fixture.service.sendFromMacWindow(
            botId: "bot-a", threadId: "thread-a", text: "Replacement"
        )
        #expect(await dispatch.stopDesktopTurn(destination, generation: generation) == false)
        #expect(await dispatch.isTurnActive(threadId: "thread-a"))
        #expect(await engine.cancelledThreads == ["thread-a"])
        try #require(try await stop("thread-a") == 200)
        for await _ in replacement {}

        let background = try await dispatch.sendTurn(input: TurnInput(
            threadId: "thread-a", botId: "bot-a", prompt: "Background turn without chat ownership"
        ))
        #expect(try await stop("thread-a") == 409)
        #expect(await dispatch.isTurnActive(threadId: "thread-a"))
        #expect(await engine.cancelledThreads == ["thread-a", "thread-a"])
        await dispatch.cancelTurn(threadId: "thread-a")
        for await _ in background {}

        let unscoped = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "Unscoped service turn")
        #expect(await dispatch.desktopTurnGeneration(for: destination) == nil)
        #expect(try await stop("thread-a") == 409)
        #expect(await dispatch.isTurnActive(threadId: "thread-a"))
        await dispatch.cancelTurn(threadId: "thread-a")
        for await _ in unscoped {}

        let promptID = UUID().uuidString
        let admitted = try await fixture.service.send(
            botId: "bot-a", threadId: "thread-a", text: "Admitted companion turn", userMessageId: promptID
        )
        #expect(try await fixture.database.loadMessage(id: promptID)?.threadId == "thread-a")
        #expect(await dispatch.desktopTurnGeneration(for: destination) == nil)
        #expect(await dispatch.stopDesktopTurn(destination, generation: generation) == false)
        #expect(await dispatch.isTurnActive(threadId: "thread-a"))
        await dispatch.cancelTurn(threadId: "thread-a", userMessageId: promptID)
        for await _ in admitted {}
    }

    private func settledCompanionEvents(
        _ events: AsyncStream<NativeCompanionChat.Event>, destination: NativeCompanionChat.Destination
    ) async throws -> [NativeCompanionChat.Event] {
        try await withThrowingTaskGroup(of: [NativeCompanionChat.Event].self) { group in
            group.addTask {
                var recorded: [NativeCompanionChat.Event] = []
                for await event in events {
                    recorded.append(event)
                    if case .busy(let target, false) = event, target == destination { return recorded }
                }
                throw NativeCompanionChat.Failure.unavailable
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw NativeCompanionChat.Failure.unavailable
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
    }

    @Test("An empty message is refused before any engine runs")
    func emptyMessageRefused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        await #expect(throws: NativeDesktopChatError.emptyMessage) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: " \n ")
        }
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("A bot with no native profile is refused as not registered")
    func unregisteredBotRefused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        await #expect(throws: NativeDesktopChatError.botNotRegistered(botId: "bot-a")) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "hello")
        }
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("A thread owned by another bot is refused")
    func foreignThreadRefused() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.database.upsertBot(StoredBotRecord(id: "bot-b", name: "Other", createdAt: 1, rawJSON: "{}"))
        try await fixture.database.upsertThread(
            ThreadRecord(id: "thread-b", title: "Other", botId: "bot-b", createdAt: 1, updatedAt: 1)
        )
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: "thread-b")) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: "thread-b", text: "hello")
        }
        #expect(try await fixture.database.loadMessages(forThread: "thread-b").isEmpty)
        #expect(try await fixture.database.loadMessages(forThread: "thread-a").isEmpty)
    }

    @Test("Missing engine credentials hold the message instead of running it")
    func missingCredentialsHeld() async throws {
        let fixture = try await makeFixture(credentials: UnavailableNativeServiceCredentials())
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        await #expect(throws: NativeDesktopChatError.held(.credentialsUnavailable)) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "hello")
        }
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("A bot the Node harness still owns is fenced, never switched")
    func nodeOwnedBotFenced() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        await #expect(throws: NativeDesktopChatError.runtimeNotNative(botId: "bot-a")) {
            _ = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "hello")
        }
        #expect(await fixture.engineSwitch.owner(for: "bot-a") == .nodeHarness)
        #expect(await fixture.engine.prompts.isEmpty)
    }

    @Test("Cancelling the chat stream cancels the engine turn")
    func cancellingStreamCancelsTurn() async throws {
        let engine = HangingFixtureEngine()
        let fixture = try await makeFixture(engine: engine)
        defer { fixture.cleanup() }
        try await fixture.switchBotToNative()
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )

        let stream = try await fixture.service.send(botId: "bot-a", threadId: "thread-a", text: "keep going")
        let consumer = Task {
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        // Wait until the engine has the turn, then walk away from the window.
        var waited = 0
        while await engine.started == 0, waited < 200 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        #expect(await engine.started == 1)
        await fixture.coordinator.cancelTurn(threadId: "thread-a", userMessageId: "fixture-paired-message")
        #expect(await engine.cancelledThreads.isEmpty)
        consumer.cancel()
        _ = await consumer.value

        waited = 0
        while await engine.cancelledThreads.isEmpty, waited < 200 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        #expect(await engine.cancelledThreads == ["thread-a"])
    }

    @Test("Wait admission still resolves through the shared turn rule")
    func waitAdmissionUnchanged() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        try await fixture.context.register(
            MacBotExecutionProfile(id: "bot-a", threadId: "thread-a", engineId: "desktop-fixture")
        )
        let ready = try await fixture.context.resolveTurn(botId: "bot-a", threadId: "thread-a", prompt: "go")
        guard case .ready(let input) = ready else {
            Issue.record("expected a ready admission")
            return
        }
        #expect(input.botId == "bot-a")
        #expect(input.threadId == "thread-a")
        #expect(input.prompt == "go")
        #expect(input.environment["FIXTURE_TOKEN"] == "present")

        try await fixture.database.upsertThread(ThreadRecord(id: "thread-x", title: "Other", botId: "bot-a"))
        let wait = NativeEventWait(
            botId: "bot-a", threadId: "thread-x", prompt: "go", predicate: .botIdle, createdAt: 1, deadlineAt: 2
        )
        let wrongThread = try await fixture.context.resolve(wait: wait)
        guard case .held(.credentialsUnavailable) = wrongThread else {
            Issue.record("a thread other than the registered one must be held")
            return
        }
    }

    // MARK: - Fixture

    private struct Fixture {
        let base: URL
        let database: DatabaseService
        let engine: DesktopFixtureEngine
        let coordinator: EngineCoordinatorActor
        let engineSwitch: BotNativeEngineSwitchActor
        let context: MacExecutionContext
        let service: NativeDesktopChatService

        func companionChat() -> NativeCompanionChat {
            let source = NativeDesktopFleetSource(database: database)
            let service = self.service
            let coordinator = self.coordinator
            return NativeCompanionChat(database: database, stop: { threadId, messageId in
                await coordinator.cancelTurn(threadId: threadId, userMessageId: messageId)
            }) { botId, threadId, text, roomId, userMessageId in
                let events = try await service.send(
                    botId: botId, threadId: threadId, text: text, roomId: roomId, userMessageId: userMessageId
                )
                return NativeDesktopChatFrames.frames(
                    from: events, threadId: threadId,
                    settled: { await source.settledFrames(threadId: threadId) }
                )
            }
        }

        func switchBotToNative() async throws {
            let thread = ThreadRecord(id: "thread-a", title: "Fixture", botId: "bot-a", createdAt: 1, updatedAt: 1)
            _ = try await engineSwitch.switchToNativeSwift(
                botId: "bot-a",
                historySnapshot: BotHistoryImportSnapshot(botId: "bot-a", threads: [thread], messagesByThread: [:])
            )
        }

        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeFixture(
        credentials: any NativeServiceCredentialSource = FixtureCredentials(),
        engine driver: (any EngineDriver)? = nil
    ) async throws -> Fixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("desktop-chat-\(UUID().uuidString)", isDirectory: true)
        let workspacesRoot = base.appendingPathComponent("workspaces", isDirectory: true)
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(StoredBotRecord(id: "bot-a", name: "Fixture", createdAt: 1, rawJSON: "{}"))
        try await database.upsertThread(
            ThreadRecord(id: "thread-a", title: "Fixture", botId: "bot-a", createdAt: 1, updatedAt: 1)
        )
        let engine = DesktopFixtureEngine()
        let coordinator = EngineCoordinatorActor(
            drivers: [driver ?? (engine as any EngineDriver)],
            botFallbackChains: ["bot-a": ["desktop-fixture"]],
            dispatcher: TurnDispatcherActor(database: database, maxRetriesPerEngine: 0, requiresDurablePersistence: true)
        )
        let engineSwitch = BotNativeEngineSwitchActor(database: database)
        let context = MacExecutionContext(
            workspaceSource: DatabaseBotWorkspaceSource(database: database, workspacesRoot: workspacesRoot),
            credentials: credentials
        )
        let service = NativeDesktopChatService(
            database: database,
            executionContext: context,
            engineCoordinator: coordinator,
            engineSwitch: engineSwitch
        )
        return Fixture(
            base: base, database: database, engine: engine, coordinator: coordinator,
            engineSwitch: engineSwitch, context: context, service: service
        )
    }
}

private struct NoFixtureProcesses: NativeEventWaitProcessOwnershipSource {
    func hasFinishedProcess(pid: Int32, startTime: Double, ownedByBotId botId: String) async -> Bool { false }
}

private struct FixtureCredentials: NativeServiceCredentialSource {
    func credentials(forBotId botId: String) async throws -> NativeServiceCredentialResult {
        .available(environment: ["FIXTURE_TOKEN": "present"])
    }
}

private actor DesktopFixtureEngine: EngineDriver {
    nonisolated let engineId = "desktop-fixture"
    private(set) var prompts: [String] = []
    private(set) var workingDirectories: [String?] = []

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        prompts.append(input.prompt)
        workingDirectories.append(input.workingDirectory)
        return AsyncStream { continuation in
            continuation.yield(.textDelta("hi from the native engine"))
            continuation.yield(.completed(stopReason: "end_turn", inputTokens: 1, outputTokens: 1))
            continuation.finish()
        }
    }

    func cancelTurn(threadId: String) async {}
}

/// Holds its turn open until the coordinator cancels it.
private actor HangingFixtureEngine: EngineDriver {
    nonisolated let engineId = "desktop-fixture"
    private(set) var started = 0
    private(set) var cancelledThreads: [String] = []
    private var continuation: AsyncStream<TurnEvent>.Continuation?
    private var holdCancellation: Bool
    private var cancellationWaiter: CheckedContinuation<Void, Never>?

    init(holdCancellation: Bool = false) {
        self.holdCancellation = holdCancellation
    }

    var cancellationHeld: Bool { cancellationWaiter != nil }

    func releaseCancellation() {
        holdCancellation = false
        cancellationWaiter?.resume()
        cancellationWaiter = nil
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        started += 1
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        self.continuation = continuation
        continuation.yield(.textDelta("working"))
        return stream
    }

    func cancelTurn(threadId: String) async {
        cancelledThreads.append(threadId)
        continuation?.finish()
        continuation = nil
        if holdCancellation {
            await withCheckedContinuation { cancellationWaiter = $0 }
        }
    }
}
