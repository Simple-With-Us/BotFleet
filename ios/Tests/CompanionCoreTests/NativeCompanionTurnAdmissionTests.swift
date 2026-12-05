import Foundation
import SQLite3
import Testing
@testable import CompanionCore

@Suite("Native Companion Turn Admission")
struct NativeCompanionTurnAdmissionTests {
    private let input = TurnInput(threadId: "thread-a", botId: "bot-a", prompt: "paired prompt")
    private let origin = NativeTurnOrigin.companion(userMessageId: "paired-message")
    private let storedBot = StoredBotRecord(id: "bot-a", name: "Fixture", createdAt: 1, rawJSON: "{}")
    private let storedThread = ThreadRecord(id: "thread-a", title: "Original title", botId: "bot-a", createdAt: 1, updatedAt: 1)

    @Test("A receipt transaction failure is surfaced and leaves the same prompt safe to retry")
    func failedWriteRollsBackReceiptAndReportsDrainFailure() async throws {
        let store = try TurnAdmissionStore()
        defer { store.cleanup() }
        let database = try await makeDatabase(path: store.path)
        let engine = TurnAdmissionEngine()
        let coordinator = makeCoordinator(database, engine: engine)
        try store.execute("""
            CREATE TRIGGER reject_receipt_update BEFORE UPDATE OF updated_at ON threads
            BEGIN SELECT RAISE(ABORT, 'fixture receipt write failed'); END;
            """)

        let failure = EngineDriverError.protocolError(
            code: "persistence_failed", message: "Native turn input could not be persisted"
        )
        await #expect(throws: failure) {
            _ = try await coordinator.sendTurn(input: input, origin: origin)
        }
        #expect(try await database.loadMessage(id: "paired-message") == nil)
        #expect(try await database.loadThread(id: input.threadId) == storedThread)
        #expect(await engine.inputs.isEmpty)

        try store.execute("DROP TRIGGER reject_receipt_update;")
        let stream = try await coordinator.sendTurn(input: input, origin: origin)
        for await _ in stream {}
        #expect(try await database.loadMessage(id: "paired-message")?.content == input.prompt)
        #expect(await engine.inputs == [input])
        let drainFailure = EngineDriverError.protocolError(
            code: "persistence_failed", message: "Native turn persistence did not complete"
        )
        await #expect(throws: drainFailure) { try await coordinator.shutdownAndDrain() }
    }

    @Test("A thread removed with its bot cannot be recreated by a paired receipt")
    func deletedBotLeavesNoThreadAndNoReceipt() async throws {
        let database = try await makeDatabase()
        let engine = TurnAdmissionEngine()
        let coordinator = makeCoordinator(database, engine: engine)
        try await database.deleteDesktopBot(id: input.botId)

        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: input.threadId)) {
            _ = try await coordinator.sendTurn(input: input, origin: origin)
        }
        #expect(try await database.loadThread(id: input.threadId) == nil)
        #expect(try await database.loadMessage(id: "paired-message") == nil)
        #expect(await engine.inputs.isEmpty)
        try await coordinator.shutdownAndDrain()
    }

    @Test("A change of conversation owner during tool preparation prevents acceptance")
    func ownershipIsRecheckedAfterToolPreparation() async throws {
        let store = try TurnAdmissionStore()
        defer { store.cleanup() }
        let database = try await makeDatabase(path: store.path)
        let owner = "bot-\u{00E9}"
        let newOwner = "bot-e\u{0301}"
        #expect(owner == newOwner)
        #expect(!owner.utf8.elementsEqual(newOwner.utf8))
        for bot in [owner, newOwner] {
            try await database.upsertBot(StoredBotRecord(id: bot, name: "Fixture owner", createdAt: 1, rawJSON: "{}"))
        }
        try await database.upsertThread(ThreadRecord(id: input.threadId, title: storedThread.title, botId: owner))
        let requested = TurnInput(threadId: input.threadId, botId: owner, prompt: input.prompt)
        let clock = PreparationClock()
        let tools = try await makePreparedTools(botId: owner, clock: clock)
        clock.onNextRead {
            try? store.execute("UPDATE threads SET bot_id = 'bot-e\u{0301}' WHERE id = 'thread-a';")
        }
        let engine = TurnAdmissionEngine()
        let coordinator = makeCoordinator(database, engine: engine, tools: tools)

        await #expect(throws: NativeDesktopChatError.threadNotOwned(threadId: input.threadId)) {
            _ = try await coordinator.sendTurn(input: requested, origin: origin)
        }
        let thread = try #require(try await database.loadThread(id: input.threadId))
        #expect(thread.botId?.utf8.elementsEqual(newOwner.utf8) == true)
        #expect(try await database.loadMessage(id: "paired-message") == nil)
        #expect(await engine.inputs.isEmpty)
        try await coordinator.shutdownAndDrain()
    }

    @Test("Preparation can be corrected before acceptance, but a failed accepted turn keeps its receipt")
    func safePreparationRetryAndAcceptedFailureDedupe() async throws {
        let database = try await makeDatabase()
        let engine = TurnAdmissionEngine(events: [
            .toolCall(id: "fixture-side-effect", name: "fixture-tool", argumentsJSON: "{}"),
            .error(code: "fixture_failure", message: "fixture engine failed")
        ])
        let coordinator = makeCoordinator(database, engine: engine)
        let forged = TurnInput(
            threadId: input.threadId, botId: input.botId, prompt: input.prompt,
            toolPreparation: NativeTurnToolPreparation(
                botId: "another-bot", identity: NativeToolIdentity(hostId: "mac", installationId: "fixture", userId: "owner", generation: 1)
            )
        )
        let preparationFailure = EngineDriverError.protocolError(
            code: "tool_preparation_failed", message: "Native turn tools could not be prepared"
        )
        await #expect(throws: preparationFailure) {
            _ = try await coordinator.sendTurn(input: forged, origin: origin)
        }
        #expect(try await database.loadMessage(id: "paired-message") == nil)
        #expect(await engine.inputs.isEmpty)

        let stream = try await coordinator.sendTurn(input: input, origin: origin)
        let receipt = try #require(try await database.loadMessage(id: "paired-message"))
        var failure: TurnEvent?
        for await event in stream {
            if case .error = event { failure = event }
        }
        #expect(failure == .error(code: "fixture_failure", message: "fixture engine failed"))
        let duplicate = EngineDriverError.protocolError(
            code: "duplicate_user_message_id", message: "The message ID is already in use"
        )
        await #expect(throws: duplicate) { _ = try await coordinator.sendTurn(input: input, origin: origin) }
        #expect(try await database.loadMessage(id: "paired-message") == receipt)
        #expect(await engine.inputs == [input])
        try await coordinator.shutdownAndDrain()
    }

    @Test("Direct and room-owned turns each read the prepared tool snapshot once")
    func nonCompanionToolsArePreparedOnce() async throws {
        let database = try await makeDatabase()
        let clock = PreparationClock()
        let tools = try await makePreparedTools(botId: input.botId, clock: clock)
        let start = clock.readCount
        let engine = TurnAdmissionEngine()
        let coordinator = EngineCoordinatorActor(
            drivers: [engine], botFallbackChains: [input.botId: [engine.engineId]],
            dispatcher: TurnDispatcherActor(database: database), turnTools: tools
        )
        for await _ in try await coordinator.sendTurn(input: input) {}
        for await _ in try await coordinator.sendRoomTurn(input: input) {}
        #expect(clock.readCount == start + 2)
        #expect(await engine.inputs.count == 2)
        #expect(await engine.inputs.allSatisfy { $0.toolPreparation?.botId == input.botId })
    }

    private func makeDatabase(path: String? = nil) async throws -> DatabaseService {
        let database = try DatabaseService(path: path)
        try await database.upsertBot(storedBot)
        try await database.upsertThread(storedThread)
        return database
    }

    private func makeCoordinator(
        _ database: DatabaseService, engine: TurnAdmissionEngine, tools: NativeTurnToolsActor? = nil
    ) -> EngineCoordinatorActor {
        EngineCoordinatorActor(
            drivers: [engine],
            dispatcher: TurnDispatcherActor(database: database, maxRetriesPerEngine: 0, requiresDurablePersistence: true),
            turnTools: tools
        )
    }

    private func makePreparedTools(botId: String, clock: PreparationClock) async throws -> NativeTurnToolsActor {
        let tools = NativeTurnToolsActor(client: OfflineToolFixture(), now: { clock.now() })
        let identity = NativeToolIdentity(hostId: "mac", installationId: "fixture", userId: "owner", generation: 1)
        try await tools.configure(NativeBotToolConfiguration(botId: botId, identity: identity, routes: []))
        await tools.refresh(botId: botId)
        return tools
    }
}

private actor TurnAdmissionEngine: EngineDriver {
    nonisolated let engineId = "admission-fixture"
    private(set) var inputs: [TurnInput] = []
    private let events: [TurnEvent]

    init(events: [TurnEvent] = [.completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)]) {
        self.events = events
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        inputs.append(input)
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancelTurn(threadId: String) async {}
}

private struct OfflineToolFixture: NativeTurnToolHTTPClient {
    func execute(_ request: URLRequest) async throws -> NativeMCPHTTPResponse {
        Issue.record("The turn admission fixture must stay offline")
        throw NativeTurnToolError.invalidResponse
    }
}

private final class PreparationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var onRead: (@Sendable () -> Void)?

    var readCount: Int { lock.withLock { count } }

    func onNextRead(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { onRead = action }
    }

    func now() -> Date {
        let action = lock.withLock {
            count += 1
            let action = onRead
            onRead = nil
            return action
        }
        action?()
        return Date(timeIntervalSince1970: 1_000)
    }
}

private struct TurnAdmissionStore: Sendable {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    var path: String { directory.appendingPathComponent("fixture.sqlite").path }

    func execute(_ sql: String) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        try #require(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}
