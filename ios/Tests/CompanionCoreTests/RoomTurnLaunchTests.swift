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
}
