import Foundation
import Testing
@testable import CompanionCore

/// The live Muse turn on the native engine (`BF-2737`).
///
/// The app's own composition is rebuilt here in an isolated fixture:  the real
/// `DatabaseCliLoginCredentials`, the real `AcpProcessRunner` over the real
/// `ProcessSupervisorActor`, and the real `NativeDesktopChatService`.  Only
/// the store and the workspace are temporary, and the turn runs against the
/// Muse Code installed on this host.
///
/// The turn spends a real Meta account, so it runs only when the host asks
/// for it:
///
///     BOTFLEET_LIVE_MUSE_TURN=1 swift test --filter RealMuseTurnTests
@Suite("Real Muse turn on the native engine (BF-2737)")
struct RealMuseTurnTests {
    /// Whether this host runs the live turn.
    static var liveTurnsEnabled: Bool {
        ProcessInfo.processInfo.environment["BOTFLEET_LIVE_MUSE_TURN"] == "1"
    }

    @Test(
        "A registered Muse bot answers a turn on the native engine",
        .enabled(if: RealMuseTurnTests.liveTurnsEnabled)
    )
    func museBotAnswers() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("real-muse-turn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let database = try DatabaseService(
            path: base.appendingPathComponent("native.sqlite").path
        )
        let botId = "bot-muse"
        let threadId = "thread-muse"
        // The model the fleet's Muse bots save, and the one the community
        // adapter does not advertise.
        let botJSON = """
        {"id":"\(botId)","threadId":"\(threadId)","name":"Muse Bot","title":"Muse Bot",
        "description":"","notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"muse","model":"muse-wonder-1.0-contributor"},
        "createdAt":1}
        """
        try await database.upsertBot(StoredBotRecord(
            id: botId, name: "Muse Bot", threadId: threadId, createdAt: 1, rawJSON: botJSON
        ))
        try await database.upsertThread(
            ThreadRecord(id: threadId, title: "Muse Bot", botId: botId, createdAt: 1, updatedAt: 1)
        )

        let runtime = NativeMacCompanionRuntime(
            database: database,
            workspacesRoot: base.appendingPathComponent("workspaces", isDirectory: true),
            processSupervisor: ProcessSupervisorActor(),
            credentials: DatabaseCliLoginCredentials(database: database)
        )
        let report = await runtime.registerStoredBots()
        print("LIVE registration: registered=\(report.registered) skipped=\(report.skipped) loadFailure=\(String(describing: report.loadFailure))")

        let host = NativeMacRuntimeHost {
            (database, runtime)
        }
        let opened = try host.open()
        let chat = NativeDesktopChat(opened: opened)
        _ = try await chat.start()

        var events: [String] = []
        let stream = try await chat.send(botId: botId, threadId: threadId, text: "Reply with one short sentence: what is 2 plus 2?")
        for await frame in stream {
            events.append("\(frame)")
            if events.count > 40 { break }
        }
        print("LIVE frames: \(events.count)")
        for event in events { print("LIVE frame: \(event)") }

        let messages = try await database.loadMessages(forThread: threadId)
        print("LIVE stored messages: \(messages.count)")
        for message in messages {
            print("LIVE message [\(message.role)] \(message.content.prefix(120))")
        }

        #expect(!messages.isEmpty)
        #expect(messages.contains { $0.role == "assistant" && !$0.content.isEmpty })
    }
}
