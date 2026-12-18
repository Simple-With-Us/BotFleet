import Foundation
import os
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

    @Test("Stop joins an in-flight launch before a Room prompt can reach the process", .timeLimit(.minutes(1)),
          arguments: RoomStopRunner.allCases)
    func stopDrainsLateProcess(_ family: RoomStopRunner) async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let launcher = HeldRoomProcessLauncher()
        let engine = ObservedRoomStopRunner(family.make(launcher: launcher))
        let (service, coordinator) = try await roomService(fixture: fixture, engine: engine)
        let prompt = "fixture prompt must not be sent after Stop"
        let round = try await service.send(roomId: fixture.room.id, threadId: fixture.room.threadId, text: prompt)
        var stop: Task<Void, Never>?

        do {
            try await launcher.launchWaiting.wait("process launch held before handoff")
            let attempt = try #require(await launcher.attempt)
            #expect(attempt.authority?.roomId == fixture.room.id)
            #expect(attempt.authority?.roomThreadId == fixture.room.threadId)
            #expect(attempt.authority?.responderBotId == fixture.member)
            #expect(attempt.authority?.invocationId == attempt.threadId)
            #expect(attempt.threadId != fixture.room.threadId)
            #expect(!attempt.arguments.contains { $0.contains(prompt) })

            stop = Task {
                await round.cancelAndDrain()
                await engine.recordStopReturned()
            }
            try await engine.driverCancelReturned.wait("driver cancellation returned while launch was held")
            #expect(await engine.cancelledThreads == [attempt.threadId])
            #expect(await coordinator.isTurnActive(threadId: attempt.threadId))
            await launcher.releaseLaunch()
            try await launcher.exitWaiting.wait("late process exit wait began")
            #expect(await launcher.cancellations == 1)
            #expect(await launcher.inputWrites == 0)
            #expect(await engine.stopReturned == false)
            #expect(await coordinator.isBotActive(botId: fixture.member))

            await launcher.releaseExit()
            try await engine.stopFinished.wait("Room Stop returned after late process exit")
            await stop?.value
            #expect(await launcher.exitRequests == 1)
            #expect(await launcher.cancellations == 1)
            #expect(await engine.cancelledThreads == [attempt.threadId])
            #expect(await launcher.inputWrites == 0)
            #expect(await coordinator.activeTurnCount() == 0)
            #expect(try await fixture.database.loadThread(id: attempt.threadId) == nil)
            #expect(try await fixture.database.loadMessages(forThread: fixture.room.threadId).map(\.content) == [prompt])
        } catch {
            await launcher.releaseLaunch()
            await launcher.releaseExit()
            if let stop {
                await stop.value
            } else {
                await round.cancelAndDrain()
            }
            throw error
        }
    }

    @Test("Stop revokes a registered process while its first Room prompt waits for stdin", .timeLimit(.minutes(1)),
          arguments: RoomStopRunner.allCases)
    func stopRevokesRegisteredPrompt(_ family: RoomStopRunner) async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let launcher = RegisteredRoomProcessLauncher(family: family)
        let engine = ObservedRoomStopRunner(family.make(launcher: launcher))
        let (service, coordinator) = try await roomService(fixture: fixture, engine: engine)
        let prompt = "Prompt held before writing any bytes"
        let round = try await service.send(roomId: fixture.room.id, threadId: fixture.room.threadId, text: prompt)
        do {
            try await launcher.firstPrompt.blocked.wait("first prompt blocked on stdin")
            let invocation = try #require(await launcher.invocation)
            let stop = Task {
                await round.cancelAndDrain()
                await engine.recordStopReturned()
            }
            try await launcher.hardStopDelivered.wait("hard stop delivered to the registered process")
            launcher.firstPrompt.makeWritable()
            try await launcher.promptReturned.wait("blocked prompt write returned")
            try await launcher.exitWaiting.wait("registered process exit wait began")
            #expect(await launcher.promptCancelled)
            #expect(launcher.firstPrompt.bytesWritten == 0)
            #expect(await launcher.advisoryStops == 0)
            #expect(await engine.stopReturned == false)
            #expect(await coordinator.isBotActive(botId: fixture.member))

            await launcher.releaseExit()
            await stop.value
            #expect(await launcher.hardStops == 1)
            #expect(await launcher.exitRequests == 1)
            #expect(await engine.cancelledThreads == [invocation])
            #expect(await coordinator.activeTurnCount() == 0)
            #expect(try await fixture.database.loadMessages(forThread: fixture.room.threadId).map(\.content) == [prompt])
        } catch {
            launcher.firstPrompt.makeWritable()
            await launcher.releaseExit()
            await round.cancelAndDrain()
            throw error
        }
    }

    @Test("An ACP Room hard stop cannot wait on the advisory cancel frame", .timeLimit(.minutes(1)))
    func acpRoomHardStopDoesNotWriteAdvisoryFrame() async throws {
        let launcher = RegisteredRoomProcessLauncher(family: .acp)
        let engine = RoomStopRunner.acp.make(launcher: launcher)
        let authority = NativeRoomLaunchAuthority(
            roomId: "room", roomThreadId: "saved-thread", invocationId: "private-invocation", responderBotId: "member"
        )
        let events = try await NativeRoomLaunchAuthority.$current.withValue(authority) {
            try await engine.sendTurn(input: .init(threadId: authority.invocationId, botId: "member", prompt: "Fixture"))
        }
        let stopFinished = RoomStopCheckpoint()
        var stop: Task<Void, Never>?
        do {
            try await launcher.firstPrompt.blocked.wait("ACP first prompt blocked on stdin")
            stop = Task {
                await engine.cancelTurn(threadId: authority.invocationId)
                stopFinished.signal()
            }
            try await launcher.hardStopDelivered.wait("ACP hard stop delivered while advisory stdin was held")
            #expect(await launcher.advisoryStops == 0)
            authority.lifetime.promptGate.revoke()
            launcher.firstPrompt.makeWritable()
            try await launcher.promptReturned.wait("blocked ACP prompt write returned")
            try await launcher.exitWaiting.wait("ACP process exit wait began")
            #expect(await launcher.promptCancelled)
            #expect(launcher.firstPrompt.bytesWritten == 0)
            await launcher.releaseExit()
            try await stopFinished.wait("ACP Stop returned after process exit")
            await stop?.value
            for await _ in events {}
            #expect(await launcher.hardStops == 1)
            #expect(await launcher.advisoryStops == 0)
            #expect(await launcher.exitRequests == 1)
        } catch {
            authority.lifetime.promptGate.revoke()
            launcher.firstPrompt.makeWritable()
            await launcher.releaseExit()
            if let stop {
                await stop.value
            } else {
                await engine.cancelTurn(threadId: authority.invocationId)
            }
            throw error
        }
    }

    @Test("Stop still drains the exact process after its Room driver releases the handle", .timeLimit(.minutes(1)))
    func stopDrainsReleasedProcess() async throws {
        let fixture = try await RoomLaunchFixture()
        defer { fixture.cleanup() }
        let launcher = RegisteredRoomProcessLauncher(family: .codex)
        let backing = RoomDriverThatReleasesItsHandle(launcher: launcher)
        let engine = ObservedRoomStopRunner(backing)
        let (service, coordinator) = try await roomService(fixture: fixture, engine: engine)
        let round = try await service.send(roomId: fixture.room.id, threadId: fixture.room.threadId, text: "Fixture")
        var stop: Task<Void, Never>?
        do {
            try await backing.handleReleased.wait("Room driver released its process handle")
            let invocation = try #require(await launcher.invocation)
            stop = Task {
                await round.cancelAndDrain()
                await engine.recordStopReturned()
            }
            try await engine.driverCancelReturned.wait("released driver returned from cancellation")
            try await launcher.exitWaiting.wait("released process exit wait began")
            #expect(await engine.cancelledThreads == [invocation])
            #expect(await launcher.hardStops == 1)
            #expect(await engine.stopReturned == false)
            #expect(await coordinator.isBotActive(botId: fixture.member))
            await launcher.releaseExit()
            try await engine.stopFinished.wait("Room Stop returned after the released process exited")
            await stop?.value
            #expect(await launcher.exitRequests == 1)
            #expect(await launcher.hardStops == 1)
            #expect(await coordinator.activeTurnCount() == 0)
        } catch {
            await launcher.releaseExit()
            if let stop {
                await stop.value
            } else {
                await round.cancelAndDrain()
            }
            throw error
        }
    }

    @Test("Room stdin keeps consecutive JSON-RPC frames whole during backpressure", arguments: RoomWriteResolution.allCases)
    func roomStdinFramesKeepTheirBoundaries(_ resolution: RoomWriteResolution) async throws {
        let gate = NativeRoomPromptGate()
        let writer = NativeRoomStdinWriter(gate: gate)
        let pipe = PartialRoomFrameProbe()
        let prompt = Data("{\"method\":\"turn/start\",\"text\":\"\(String(repeating: "x", count: 128 * 1024))\"}\n".utf8)
        let reply = Data("{\"id\":21,\"result\":\"fixture\"}\n".utf8)
        let first = Task { try await writer.write(prompt, step: pipe.writePrompt) }
        defer { first.cancel() }

        try await waitForRoomStopFixture { pipe.bytes == prompt.prefix(PartialRoomFrameProbe.chunkSize) }
        let second = Task { try await writer.write(reply, step: pipe.writeReply) }
        defer { second.cancel() }
        try await waitForRoomStopFixture { await writer.queuedFrameCount == 1 }
        #expect(pipe.bytes == prompt.prefix(PartialRoomFrameProbe.chunkSize))

        switch resolution {
        case .complete:
            pipe.makeWritable()
            try await first.value
            try await second.value
            #expect(pipe.bytes == prompt + reply)
        case .roomStop:
            gate.revoke()
            pipe.makeWritable()
            await #expect(throws: CancellationError.self) { try await first.value }
            await #expect(throws: CancellationError.self) { try await second.value }
            #expect(pipe.bytes == prompt.prefix(PartialRoomFrameProbe.chunkSize))
        case .cancelWaiting:
            second.cancel()
            await #expect(throws: CancellationError.self) { try await second.value }
            #expect(await writer.queuedFrameCount == 0)
            pipe.makeWritable()
            try await first.value
            #expect(pipe.bytes == prompt)
        case .interruptPartial:
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            await #expect(throws: EngineDriverError.self) { try await second.value }
            #expect(pipe.bytes == prompt.prefix(PartialRoomFrameProbe.chunkSize))
        }
    }

    private func roomService(fixture: RoomLaunchFixture, engine: any EngineDriver) async throws
        -> (NativeDesktopRoomService, EngineCoordinatorActor) {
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
        return (service, coordinator)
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
    case missingCheckpoint(String)
}

private struct RoomStopCheckpoint: Sendable {
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func signal() {
        events.continuation.yield(())
        events.continuation.finish()
    }

    func wait(_ phase: String) async throws {
        var iterator = events.stream.makeAsyncIterator()
        guard let _ = await iterator.next() else { throw RoomStopFixtureError.missingCheckpoint(phase) }
    }
}

enum RoomWriteResolution: CaseIterable, Sendable {
    case complete, roomStop, cancelWaiting, interruptPartial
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
    nonisolated let driverCancelReturned = RoomStopCheckpoint()
    nonisolated let stopFinished = RoomStopCheckpoint()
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
        driverCancelReturned.signal()
    }

    func recordStopReturned() {
        stopReturned = true
        stopFinished.signal()
    }
}

/// Models a protocol error that has already cleared the runner's handle while
/// the actual process is still alive and the caller can still stop the round.
private actor RoomDriverThatReleasesItsHandle: EngineDriver {
    nonisolated let engineId = "fixture-early-release"
    private let launcher: RegisteredRoomProcessLauncher
    nonisolated let handleReleased = RoomStopCheckpoint()
    private var output: AsyncStream<TurnEvent>.Continuation?

    init(launcher: RegisteredRoomProcessLauncher) { self.launcher = launcher }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        _ = try await launcher.launchTurn(
            spec: EngineSpawnSpec(executable: "fixture", arguments: []),
            threadId: input.threadId, engineId: engineId, botId: input.botId
        )
        let (stream, continuation) = AsyncStream<TurnEvent>.makeStream()
        output = continuation
        handleReleased.signal()
        return stream
    }

    func cancelTurn(threadId: String) async {
        output?.finish()
        output = nil
    }
}

private final class BlockedRoomPrompt: Sendable {
    private struct State: Sendable {
        var reached = false
        var writable = false
        var bytesWritten = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let blocked = RoomStopCheckpoint()

    var bytesWritten: Int { state.withLock { $0.bytesWritten } }

    func makeWritable() {
        state.withLock { $0.writable = true }
    }

    func write(_ data: Data, from offset: Int) -> Int {
        let (count, firstBlock) = state.withLock { state -> (Int, Bool) in
            guard state.writable else {
                let firstBlock = !state.reached
                state.reached = true
                return (0, firstBlock)
            }
            let count = data.count - offset
            state.bytesWritten += count
            return (count, false)
        }
        if firstBlock { blocked.signal() }
        return count
    }
}

private final class PartialRoomFrameProbe: Sendable {
    static let chunkSize = 4_096
    private struct State: Sendable {
        var writable = false
        var bytes = Data()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var bytes: Data { state.withLock { $0.bytes } }

    func makeWritable() {
        state.withLock { $0.writable = true }
    }

    func writePrompt(_ data: Data, from offset: Int) -> Int {
        state.withLock {
            let end: Int
            if offset == 0 {
                end = Self.chunkSize
            } else if $0.writable {
                end = data.count
            } else {
                return 0
            }
            $0.bytes.append(data[offset..<end])
            return end - offset
        }
    }

    func writeReply(_ data: Data, from offset: Int) -> Int {
        state.withLock {
            $0.bytes.append(data.dropFirst(offset))
            return data.count - offset
        }
    }
}

private actor RegisteredRoomProcessLauncher: EngineProcessLauncher {
    private let family: RoomStopRunner
    nonisolated let firstPrompt = BlockedRoomPrompt()
    nonisolated let hardStopDelivered = RoomStopCheckpoint()
    nonisolated let promptReturned = RoomStopCheckpoint()
    nonisolated let exitWaiting = RoomStopCheckpoint()
    private(set) var invocation: String?
    private(set) var hardStops = 0
    private(set) var advisoryStops = 0
    private(set) var exitRequests = 0
    private(set) var promptCancelled = false
    private var exitReleased = false
    private var exitGates: [CheckedContinuation<Void, Never>] = []
    private var advisoryGates: [CheckedContinuation<Void, Never>] = []

    init(family: RoomStopRunner) { self.family = family }

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) throws -> EngineProcessSession {
        throw RoomStopFixtureError.unscopedLaunch
    }

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String, botId: String) throws -> EngineProcessSession {
        guard let authority = NativeRoomLaunchAuthority.current else { throw RoomStopFixtureError.unscopedLaunch }
        invocation = threadId
        let writer = NativeRoomStdinWriter(gate: authority.lifetime.promptGate)
        let (stdout, output) = AsyncStream<String>.makeStream()
        return EngineProcessSession(
            pid: -1, stdoutLines: stdout, stderrChunks: AsyncStream { $0.finish() },
            writeStdinLine: { line in try await self.receive(line, writer: writer, output: output) },
            closeStdin: { output.finish() },
            cancel: { await self.hardStop(output: output) },
            waitForExit: { await self.waitForExit(); return .cancelled }
        )
    }

    private func receive(_ line: String, writer: NativeRoomStdinWriter,
                         output: AsyncStream<String>.Continuation) async throws {
        if family == .claude || family == .antigravity {
            try await writePrompt(line, writer: writer)
            return
        }
        let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        let result: [String: Any]
        switch request?["method"] as? String {
        case "initialize": result = ["protocolVersion": 1]
        case "initialized": return
        case "session/new": result = ["sessionId": "fixture-session"]
        case "thread/start": result = ["thread": ["id": "fixture-thread"]]
        case "session/prompt", "turn/start":
            try await writePrompt(line, writer: writer)
            return
        case "session/cancel":
            advisoryStops += 1
            if !exitReleased { await withCheckedContinuation { advisoryGates.append($0) } }
            return
        default: throw RoomStopFixtureError.unexpectedInput
        }
        guard let id = request?["id"] as? Int else { throw RoomStopFixtureError.unexpectedInput }
        let reply = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        output.yield(String(decoding: reply, as: UTF8.self))
    }

    private func writePrompt(_ line: String, writer: NativeRoomStdinWriter) async throws {
        defer { promptReturned.signal() }
        do {
            try await writer.write(Data(line.utf8), step: firstPrompt.write)
        } catch {
            promptCancelled = error is CancellationError
            throw error
        }
    }

    private func hardStop(output: AsyncStream<String>.Continuation) {
        hardStops += 1
        output.finish()
        hardStopDelivered.signal()
    }

    private func waitForExit() async {
        exitRequests += 1
        if !exitReleased {
            await withCheckedContinuation {
                exitGates.append($0)
                exitWaiting.signal()
            }
        }
    }

    func releaseExit() {
        exitReleased = true
        for gate in exitGates { gate.resume() }
        exitGates.removeAll()
        for gate in advisoryGates { gate.resume() }
        advisoryGates.removeAll()
    }
}

private actor HeldRoomProcessLauncher: EngineProcessLauncher {
    struct Attempt {
        let threadId: String
        let arguments: [String]
        let authority: NativeRoomLaunchAuthority?
    }

    nonisolated let launchWaiting = RoomStopCheckpoint()
    nonisolated let exitWaiting = RoomStopCheckpoint()
    private(set) var attempt: Attempt?
    private(set) var inputWrites = 0
    private(set) var cancellations = 0
    private(set) var exitRequests = 0
    private var launchGates: [CheckedContinuation<Void, Never>] = []
    private var exitGates: [CheckedContinuation<Void, Never>] = []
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
        if !launchReleased {
            await withCheckedContinuation {
                launchGates.append($0)
                launchWaiting.signal()
            }
        }
        return session
    }

    private func recordWrite() { inputWrites += 1 }
    private func recordCancellation() { cancellations += 1 }

    private func waitForExit() async {
        exitRequests += 1
        if !exitReleased {
            await withCheckedContinuation {
                exitGates.append($0)
                exitWaiting.signal()
            }
        }
    }

    func releaseLaunch() {
        launchReleased = true
        for gate in launchGates { gate.resume() }
        launchGates.removeAll()
    }

    func releaseExit() {
        exitReleased = true
        for gate in exitGates { gate.resume() }
        exitGates.removeAll()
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
