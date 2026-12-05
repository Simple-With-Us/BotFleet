import Foundation
import Testing
@testable import CompanionCore

@Suite("A room's turn launches its answering bot's process")
struct RoomTurnLaunchTests {
    @Test("A room's thread carries no bot, so the ledger needs the answering bot named")
    func roomThreadNeedsTheAnsweringBot() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("room-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let database = try DatabaseService(path: base.appendingPathComponent("native.sqlite").path)
        let botId = "bot-room"
        try await database.upsertBot(StoredBotRecord(
            id: botId, name: "Room Bot", threadId: "thread-bot", createdAt: 1, rawJSON: "{}"
        ))
        try await database.upsertThread(ThreadRecord(
            id: "thread-bot", title: "Room Bot", botId: botId, createdAt: 1, updatedAt: 1
        ))
        // A room's thread belongs to the room and carries no bot of its own.
        try await database.upsertThread(ThreadRecord(
            id: "thread-room", title: "Room", botId: nil, createdAt: 1, updatedAt: 1
        ))

        let ledger = NativeHostProcessLedger(supervisor: ProcessSupervisorActor(), database: database)
        let spec = EngineSpawnSpec(executable: "/bin/echo", arguments: ["room-turn"])

        // The room's turn launches:  the ledger reads the owning bot off the
        // thread, and a room's thread has none, so the answering bot is
        // named instead.
        let session = try await ledger.launch(
            spec: spec, threadId: "thread-room", engineId: "muse", botId: botId
        )
        _ = await session.waitForExit()

        // A thread with no bot of its own and no named bot is still refused.
        await #expect(throws: NativeRuntimeServicesError.stopped) {
            try await ledger.launch(spec: spec, threadId: "thread-room", engineId: "muse", botId: "")
        }

        // A bot's own thread still launches under its own name.
        let ownSession = try await ledger.launch(
            spec: spec, threadId: "thread-bot", engineId: "muse", botId: botId
        )
        _ = await ownSession.waitForExit()
    }

    @Test("A scoped Room launch uses the private invocation as its cancellable process key")
    func roomAuthorityPreservesPrivateProcessIdentity() async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let authority = NativeRoomLaunchAuthority(
            roomId: fixture.room.id, roomThreadId: fixture.room.threadId,
            invocationId: "fixture-private-invocation", responderBotId: fixture.member
        )
        let session = try await NativeRoomLaunchAuthority.$current.withValue(authority) {
            try await fixture.ledger.launch(
                spec: EngineSpawnSpec(executable: "/bin/cat", arguments: []),
                threadId: authority.invocationId, engineId: "fixture", botId: fixture.member
            )
        }

        #expect(await fixture.supervisor.activePID(forThread: authority.invocationId) == session.pid)
        #expect(await fixture.supervisor.activePID(forThread: fixture.room.threadId) == nil)
        #expect(try await fixture.database.loadThread(id: authority.invocationId) == nil)
        await session.cancel()
        _ = await session.waitForExit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await fixture.supervisor.activePID(forThread: authority.invocationId) != nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await fixture.supervisor.activePID(forThread: authority.invocationId) == nil)
    }

    @Test("Only the exact stored Room member and private invocation can use Room launch authority")
    func mismatchedOrAbsentAuthorityRefusesLaunch() async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let authority = NativeRoomLaunchAuthority(
            roomId: fixture.room.id, roomThreadId: fixture.room.threadId,
            invocationId: "room-turn-fixture", responderBotId: fixture.member
        )
        let outsider = NativeRoomLaunchAuthority(
            roomId: fixture.room.id, roomThreadId: fixture.room.threadId,
            invocationId: authority.invocationId, responderBotId: fixture.nonmember
        )
        let missingRoom = NativeRoomLaunchAuthority(
            roomId: "missing-room", roomThreadId: fixture.room.threadId,
            invocationId: authority.invocationId, responderBotId: fixture.member
        )
        let foreignThread = NativeRoomLaunchAuthority(
            roomId: fixture.room.id, roomThreadId: fixture.foreignRoomThread,
            invocationId: authority.invocationId, responderBotId: fixture.member
        )
        let storedInvocation = NativeRoomLaunchAuthority(
            roomId: fixture.room.id, roomThreadId: fixture.room.threadId,
            invocationId: fixture.nonmemberThread, responderBotId: fixture.member
        )
        let attempts: [(NativeRoomLaunchAuthority?, String, String)] = [
            (storedInvocation, storedInvocation.invocationId, fixture.member),
            (authority, "different-invocation", fixture.member),
            (authority, authority.invocationId, fixture.nonmember),
            (outsider, outsider.invocationId, fixture.nonmember),
            (missingRoom, missingRoom.invocationId, fixture.member),
            (foreignThread, foreignThread.invocationId, fixture.member),
            (nil, authority.invocationId, fixture.member),
        ]
        for (scope, invocationId, botId) in attempts {
            await #expect(throws: NativeRuntimeServicesError.stopped) {
                try await fixture.attemptLaunch(scope, threadId: invocationId, botId: botId)
            }
        }
        await #expect(throws: NativeRuntimeServicesError.stopped) {
            let session = try await NativeRoomLaunchAuthority.$current.withValue(authority) {
                try await fixture.ledger.launch(
                    spec: EngineSpawnSpec(executable: "/bin/echo", arguments: ["fixture"]),
                    threadId: fixture.nonmemberThread, engineId: "fixture"
                )
            }
            _ = await session.waitForExit()
        }
        #expect(try await fixture.database.loadThread(id: authority.invocationId) == nil)
    }

    @Test("A removed legacy Room member loses launch authority before its invocation starts")
    func roomMembershipIsRecheckedAtLaunch() async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        var room = Room(
            id: "legacy-room", threadId: "legacy-room-thread", name: "Legacy Fixture Room",
            memberIds: [fixture.member], defaultResponder: GroupResponder(kind: "member", botId: fixture.member),
            bulletin: "", unread: false, createdAt: 1000
        )
        let authority = NativeRoomLaunchAuthority(
            roomId: room.id, roomThreadId: room.threadId,
            invocationId: "private-legacy-invocation", responderBotId: fixture.member
        )
        try await fixture.database.upsertThread(ThreadRecord(id: room.threadId, title: room.name))
        try await fixture.storeLegacyRoom(room)
        try await fixture.attemptLaunch(authority, threadId: authority.invocationId, botId: fixture.member)

        room.memberIds = [fixture.nonmember]
        try await fixture.storeLegacyRoom(room)
        await #expect(throws: NativeRuntimeServicesError.stopped) {
            try await fixture.attemptLaunch(authority, threadId: authority.invocationId, botId: fixture.member)
        }
    }

    @Test("Stop joins an in-flight launch before a Room prompt can reach the process", arguments: RoomStopRunner.allCases)
    func stopDrainsLateProcess(_ family: RoomStopRunner) async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let launcher = HeldRoomProcessLauncher()
        let engine = ObservedRoomStopRunner(family.make(launcher: launcher))
        let coordinator = EngineCoordinatorActor(drivers: [engine], dispatcher: TurnDispatcherActor(database: fixture.database))
        await coordinator.setFallbackChain(forBot: fixture.member, engineIds: [engine.engineId])
        let context = MacExecutionContext(workspaceSource: fixture, credentials: fixture)
        let engineSwitch = BotNativeEngineSwitchActor(database: fixture.database)
        let main = ThreadRecord(id: "fixture-main", title: "Member", botId: fixture.member)
        let bot = Bot(id: fixture.member, threadId: main.id, name: "Member", title: "", description: "",
                      notifications: false, color: "blue", unread: false,
                      modelSelection: .init(instanceId: engine.engineId, model: "fixture"), createdAt: 1)
        try await fixture.database.upsertBot(StoredBotRecord(
            id: bot.id, name: bot.name, threadId: main.id, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(bot), as: UTF8.self)
        ))
        try await context.register(.init(id: bot.id, threadId: main.id, engineId: engine.engineId))
        try await engineSwitch.switchToNativeSwift(
            botId: bot.id, historySnapshot: .init(botId: bot.id, threads: [main], messagesByThread: [:])
        )
        let service = NativeDesktopRoomService(database: fixture.database, engineCoordinator: coordinator,
                                               executionContext: context, engineSwitch: engineSwitch)
        let prompt = "fixture prompt must not be sent after Stop"
        let round = try await service.send(roomId: fixture.room.id, threadId: fixture.room.threadId, text: prompt)

        do {
            try await waitForRoomStopFixture { await launcher.attempt != nil }
            let attempt = try #require(await launcher.attempt)
            #expect(attempt.authority?.roomId == fixture.room.id)
            #expect(attempt.authority?.roomThreadId == fixture.room.threadId)
            #expect(attempt.authority?.responderBotId == bot.id)
            #expect(attempt.authority?.invocationId == attempt.threadId)
            #expect(attempt.threadId != fixture.room.threadId)
            #expect(!attempt.arguments.contains { $0.contains(prompt) })

            let stop = Task {
                await round.cancelAndDrain()
                await engine.recordStopReturned()
            }
            try await waitForRoomStopFixture { await engine.cancelledThreads == [attempt.threadId] }
            #expect(await coordinator.isTurnActive(threadId: attempt.threadId))
            await launcher.releaseLaunch()
            try await waitForRoomStopFixture { await launcher.exitRequests > 0 }
            #expect(await launcher.cancellations == 1)
            #expect(await launcher.inputWrites == 0)
            #expect(await engine.stopReturned == false)
            #expect(await coordinator.isBotActive(botId: bot.id))

            await launcher.releaseExit()
            await stop.value
            #expect(await launcher.exitRequests == 1)
            #expect(await launcher.inputWrites == 0)
            #expect(await coordinator.activeTurnCount() == 0)
            #expect(try await fixture.database.loadThread(id: attempt.threadId) == nil)
            #expect(try await fixture.database.loadMessages(forThread: fixture.room.threadId).map(\.content) == [prompt])
        } catch {
            await launcher.releaseLaunch()
            await launcher.releaseExit()
            await round.cancelAndDrain()
            throw error
        }
    }
}

private func waitForRoomStopFixture(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !(await ready()) {
        guard ContinuousClock.now < deadline else { throw RoomStopFixtureError.timedOut }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private enum RoomStopFixtureError: Error {
    case timedOut, unscopedLaunch, unexpectedInput
}

enum RoomStopRunner: CaseIterable, Sendable {
    case acp, antigravity, claude, codex

    func make(launcher: any EngineProcessLauncher) -> any EngineDriver {
        switch self {
        case .acp: AcpProcessRunner(harnessKind: .muse, launcher: launcher)
        case .antigravity: AntigravityStreamRunner(launcher: launcher)
        case .claude: ClaudeStreamRunner(launcher: launcher)
        case .codex: CodexAppServerRunner(launcher: launcher)
        }
    }
}

private actor ObservedRoomStopRunner: EngineDriver {
    nonisolated let engineId: String
    private let runner: any EngineDriver
    private(set) var cancelledThreads: [String] = []
    private(set) var stopReturned = false

    init(_ runner: any EngineDriver) {
        self.runner = runner
        engineId = runner.engineId
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        try await runner.sendTurn(input: input)
    }

    func cancelTurn(threadId: String) async {
        await runner.cancelTurn(threadId: threadId)
        cancelledThreads.append(threadId)
    }

    func recordStopReturned() { stopReturned = true }
}

private actor HeldRoomProcessLauncher: EngineProcessLauncher {
    struct Attempt {
        let threadId: String
        let arguments: [String]
        let authority: NativeRoomLaunchAuthority?
    }

    private(set) var attempt: Attempt?
    private(set) var inputWrites = 0
    private(set) var cancellations = 0
    private(set) var exitRequests = 0
    private var launchGate: CheckedContinuation<Void, Never>?
    private var exitGate: CheckedContinuation<Void, Never>?
    private var launchReleased = false
    private var exitReleased = false

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) throws -> EngineProcessSession {
        throw RoomStopFixtureError.unscopedLaunch
    }

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String, botId: String) async throws -> EngineProcessSession {
        let (stdout, output) = AsyncStream<String>.makeStream()
        let session = EngineProcessSession(
            pid: -1, stdoutLines: stdout, stderrChunks: AsyncStream { $0.finish() },
            writeStdinLine: { _ in
                await self.recordWrite()
                throw RoomStopFixtureError.unexpectedInput
            },
            closeStdin: { output.finish() },
            cancel: { await self.recordCancellation(); output.finish() },
            waitForExit: { await self.waitForExit(); return .cancelled }
        )
        attempt = Attempt(threadId: threadId, arguments: spec.arguments, authority: NativeRoomLaunchAuthority.current)
        if !launchReleased { await withCheckedContinuation { launchGate = $0 } }
        return session
    }

    private func recordWrite() { inputWrites += 1 }
    private func recordCancellation() { cancellations += 1 }

    private func waitForExit() async {
        exitRequests += 1
        if !exitReleased { await withCheckedContinuation { exitGate = $0 } }
    }

    func releaseLaunch() {
        launchReleased = true
        launchGate?.resume()
        launchGate = nil
    }

    func releaseExit() {
        exitReleased = true
        exitGate?.resume()
        exitGate = nil
    }
}

private struct RoomLaunchFixture: NativeEventWaitWorkspaceSource, NativeServiceCredentialSource {
    let directory: URL
    let database: DatabaseService
    let supervisor: ProcessSupervisorActor
    let ledger: NativeHostProcessLedger
    let room: Room
    let member = "fixture-member"
    let nonmember = "fixture-nonmember"
    let nonmemberThread = "fixture-nonmember-thread"
    let foreignRoomThread = "fixture-foreign-room-thread"

    init() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("room-authority-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try DatabaseService(path: directory.appendingPathComponent("fixture.sqlite").path)
        supervisor = ProcessSupervisorActor(baseEnvironment: [
            "HOME": directory.path, "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"
        ])
        ledger = NativeHostProcessLedger(supervisor: supervisor, database: database)
        for id in [member, nonmember] {
            try await database.upsertBot(StoredBotRecord(id: id, name: id, createdAt: 1, rawJSON: "{}"))
        }
        try await database.upsertThread(ThreadRecord(id: nonmemberThread, title: "Other Bot", botId: nonmember))
        room = Room(
            id: "fixture-room", threadId: "fixture-room-thread", name: "Fixture Room",
            memberIds: [member], defaultResponder: GroupResponder(kind: "member", botId: member),
            bulletin: "", unread: false, createdAt: 1000
        )
        try await database.insertNativeRoom(room)
        try await database.insertNativeRoom(Room(
            id: "fixture-foreign-room", threadId: foreignRoomThread, name: "Other Room",
            memberIds: [member], defaultResponder: GroupResponder(kind: "member", botId: member),
            bulletin: "", unread: false, createdAt: 1000
        ))
    }

    func attemptLaunch(_ authority: NativeRoomLaunchAuthority?, threadId: String, botId: String) async throws {
        let session = try await NativeRoomLaunchAuthority.$current.withValue(authority) {
            try await ledger.launch(
                spec: EngineSpawnSpec(executable: "/bin/echo", arguments: ["fixture"]),
                threadId: threadId, engineId: "fixture", botId: botId
            )
        }
        _ = await session.waitForExit()
    }

    func storeLegacyRoom(_ room: Room) async throws {
        let raw = String(decoding: try JSONEncoder().encode(room), as: UTF8.self)
        try await database.upsertRoom(StoredRoomRecord(
            id: room.id, name: room.name, threadId: room.threadId, createdAt: room.createdAt, rawJSON: raw
        ))
    }

    func workspaceRoot(forRegisteredBotId botId: String) -> URL? { directory }
    func credentials(forBotId botId: String) -> NativeServiceCredentialResult { .available(environment: [:]) }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }

}
