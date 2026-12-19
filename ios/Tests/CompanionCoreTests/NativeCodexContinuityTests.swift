#if os(macOS)
import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Mac Codex Continuity", .timeLimit(.minutes(1)))
struct NativeCodexContinuityTests {
    private static let botID = "continuity-bot"
    private static let threadID = "continuity-chat"
    private static let handshake = ["initialize", "initialized", "account/read"]

    @Test func consecutiveForegroundTurnsResumeWithOnlyTheCurrentPrompt() async throws {
        let launcher = CodexContinuityLauncher(scripts: [
            .init(reply: "First reply"), .init(reply: "Second reply", nestedWorkspace: true), .init(reply: "Third reply")
        ])
        let fixture = try await makeChat(launcher)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let prompts = ["First prompt", "Follow-up prompt", "One more prompt"]
        let replies = ["First reply", "Second reply", "Third reply"]
        for (prompt, reply) in zip(prompts, replies) {
            let frames = try await send(prompt, through: fixture.chat)
            expectCompletion(frames, reply: reply)
            expectNoProviderDetails(String(reflecting: frames))
        }

        let requests = await launcher.requests
        #expect(requests.map { $0.map(\.method) } == [
            Self.handshake + ["thread/start", "turn/start"],
            Self.handshake + ["thread/resume", "thread/turns/list", "turn/start"],
            Self.handshake + ["thread/resume", "thread/turns/list", "turn/start"]
        ])
        expectReadOnlyAccountChecks(requests)
        let resumeRequests = requests.flatMap { $0 }.filter { $0.method == "thread/resume" }
        #expect(resumeRequests.compactMap { $0.params?.threadId } == ["thread-123", "thread-123"])
        let history = requests.flatMap { $0 }.filter { $0.method == "thread/turns/list" }
        #expect(history.count == 2)
        for request in history {
            #expect(request.params?.threadId == "thread-123")
            #expect(request.params?.itemsView == "notLoaded")
            #expect(request.params?.limit == 1)
            #expect(request.params?.sortDirection == "desc")
        }
        let turnRequests = requests.flatMap { $0 }.filter { $0.method == "turn/start" }
        #expect(turnRequests.compactMap { $0.params?.threadId } == ["thread-123", "thread-123", "thread-123"])
        let expectedInput = prompts.map { [CodexContinuityLauncher.Input(type: "text", text: $0)] }
        #expect(turnRequests.compactMap { $0.params?.input } == expectedInput)

        let messages = try await fixture.database.loadMessages(forThread: Self.threadID)
        #expect(messages.map(\.role) == ["user", "assistant", "user", "assistant", "user", "assistant"])
        #expect(messages.map(\.content) == zip(prompts, replies).flatMap { [$0.0, $0.1] })
        for message in messages {
            expectNoProviderDetails(message.id)
            expectNoProviderDetails(message.content)
        }
        let visible = try await fixture.chat.recentTranscript(threadId: Self.threadID)
        expectNoProviderDetails(String(reflecting: visible.messages))
    }

    @Test func unconfirmedStartDoesNotSeedContinuity() async throws {
        let launcher = CodexContinuityLauncher(scripts: [
            .init(reply: "First reply", omitWorkspace: true), .init(reply: "New reply", threadID: "fresh-provider-thread")
        ])
        let fixture = try await makeChat(launcher)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        expectCompletion(try await send("First prompt", through: fixture.chat), reply: "First reply")
        expectCompletion(try await send("New prompt", through: fixture.chat), reply: "New reply")
        let requests = await launcher.requests
        #expect(requests.map { $0.map(\.method) } == Array(
            repeating: Self.handshake + ["thread/start", "turn/start"], count: 2
        ))
    }

    @Test func interveningStoredMessageStartsAFreshThread() async throws {
        let launcher = CodexContinuityLauncher(scripts: [
            .init(reply: "First reply"), .init(reply: "Fresh reply", threadID: "fresh-provider-thread")
        ])
        let fixture = try await makeChat(launcher)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        expectCompletion(try await send("First prompt", through: fixture.chat), reply: "First reply")
        try await fixture.database.insertMessage(MessageRecord(
            id: "intervening-message", threadId: Self.threadID, role: "user", content: "An intervening message"
        ))
        expectCompletion(try await send("Next prompt", through: fixture.chat), reply: "Fresh reply")

        let requests = await launcher.requests
        #expect(requests.map { $0.map(\.method) } == Array(
            repeating: Self.handshake + ["thread/start", "turn/start"], count: 2
        ))
        expectReadOnlyAccountChecks(requests)
        let nextTurn = requests.last?.last
        #expect(nextTurn?.params?.threadId == "fresh-provider-thread")
        #expect(nextTurn?.params?.input == [.init(type: "text", text: "Next prompt")])
    }

    enum Refusal: String, CaseIterable, Sendable {
        case changedAccount
        case differentThread
        case differentModel
        case missingModel
        case missingWorkspace
        case conflictingWorkspace
        case differentWorkspace
        case differentTail
        case tailStillWorking
        case lostAccount
    }

    @Test(arguments: Refusal.allCases)
    func refusedContinuityDoesNotStartATurnOrRetry(_ refusal: Refusal) async throws {
        let second = switch refusal {
        case .changedAccount:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", email: "bob@example.invalid")
        case .differentThread:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", threadID: "foreign-provider-thread")
        case .differentModel:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", model: "changed")
        case .differentWorkspace:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", cwd: "/different")
        case .missingModel:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", model: nil)
        case .missingWorkspace:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", omitWorkspace: true)
        case .conflictingWorkspace:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", conflictingWorkspace: true)
        case .differentTail:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", tail: "newer-turn")
        case .tailStillWorking:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", tailStatus: "inProgress")
        case .lostAccount:
            CodexContinuityLauncher.Script(reply: "Unexpected reply", accountChangedDuringRead: true)
        }
        let launcher = CodexContinuityLauncher(scripts: [.init(reply: "First reply"), second])
        let fixture = try await makeChat(launcher)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        expectCompletion(try await send("First prompt", through: fixture.chat), reply: "First reply")
        let frames = try await send("Follow-up prompt", through: fixture.chat)
        #expect(runtimeEvents(in: frames).map(\.type) == ["turn.failed"])
        expectNoProviderDetails(String(reflecting: frames))

        let requests = await launcher.requests
        var followUp = Self.handshake
        if refusal != .changedAccount { followUp.append("thread/resume") }
        if [Refusal.differentTail, .tailStillWorking, .lostAccount].contains(refusal) { followUp.append("thread/turns/list") }
        #expect(requests.map { $0.map(\.method) } == [Self.handshake + ["thread/start", "turn/start"], followUp])
        expectReadOnlyAccountChecks(requests)
        if refusal != .changedAccount {
            #expect(requests.last?.last?.params?.threadId == "thread-123")
        }
        let messages = try await fixture.database.loadMessages(forThread: Self.threadID)
        #expect(messages.filter { $0.role == "user" }.map(\.content) == ["First prompt", "Follow-up prompt"])
        #expect(!messages.contains { $0.content.contains("Unexpected reply") })
        #expect(messages.last?.content == NativeTurnFailureCopy.sentence(code: "codex_resume_unconfirmed", detail: ""))
        for message in messages { expectNoProviderDetails(message.content) }
    }

    private func makeChat(
        _ launcher: CodexContinuityLauncher
    ) async throws -> (chat: NativeDesktopChat, database: DatabaseService, root: URL) {
        let database = try DatabaseService(path: ":memory:")
        let botJSON = """
            {"id":"\(Self.botID)","threadId":"\(Self.threadID)","name":"Fixture","title":"Assistant","description":"",
            "notifications":false,"color":"#3366ff","unread":false,
            "modelSelection":{"instanceId":"codex","model":"fixture"},"createdAt":1}
            """
        try await database.upsertBot(StoredBotRecord(
            id: Self.botID, name: "Fixture", threadId: Self.threadID, createdAt: 1, rawJSON: botJSON
        ))
        try await database.upsertThread(ThreadRecord(id: Self.threadID, title: "Fixture", botId: Self.botID))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "codex-continuity-\(UUID().uuidString)", isDirectory: true
        )
        let runtime = NativeMacCompanionRuntime(
            database: database,
            workspacesRoot: root.appendingPathComponent("workspaces", isDirectory: true),
            credentials: DatabaseCliLoginCredentials(database: database)
        )
        let runner = CodexAppServerRunner(launcher: launcher)
        try await runtime.registerBot(MacBotExecutionProfile(
            id: Self.botID, threadId: Self.threadID, engineId: runner.engineId, modelId: "fixture"
        ), driver: runner)
        let chat = NativeDesktopChat(database: database, runtime: runtime) {
            var report = MacBotRegistrationReport()
            report.registered = [Self.botID]
            return report
        }
        #expect(try await chat.start().nativeBots == [Self.botID])
        return (chat, database, root)
    }

    private func send(_ prompt: String, through chat: NativeDesktopChat) async throws -> [Frame] {
        let frames = try await chat.sendFromMacWindow(
            botId: Self.botID, threadId: Self.threadID, text: prompt, presetQuestions: NativeMacPresetQuestions()
        )
        var received: [Frame] = []
        for await frame in frames { received.append(frame) }
        return received
    }

    private func expectCompletion(_ frames: [Frame], reply: String) {
        let events = runtimeEvents(in: frames)
        #expect(events.map(\.type) == ["content.delta", "turn.completed"])
        #expect(events.compactMap(\.delta) == [reply])
        #expect(events.allSatisfy { $0.threadId == Self.threadID })
    }

    private func runtimeEvents(in frames: [Frame]) -> [RuntimeEvent] {
        frames.compactMap {
            guard case .runtime(let event) = $0 else { return nil }
            return event
        }
    }

    private func expectReadOnlyAccountChecks(_ requests: [[CodexContinuityLauncher.Request]]) {
        let checks = requests.flatMap { $0 }.filter { $0.method == "account/read" }
        #expect(checks.count == requests.count)
        for check in checks { #expect(check.params?.refreshToken == false) }
    }

    private func expectNoProviderDetails(_ text: String) {
        for detail in ["thread-123", "foreign-provider-thread", "unique-turn-", "alice@example.invalid", "bob@example.invalid"] {
            #expect(!text.contains(detail))
        }
    }
}

private actor CodexContinuityLauncher: EngineProcessLauncher {
    struct Script: Sendable {
        let reply: String
        var email = "alice@example.invalid"
        var threadID = "thread-123"
        var model: String? = "fixture"
        var cwd: String?
        var omitWorkspace = false
        var nestedWorkspace = false
        var conflictingWorkspace = false
        var tail: String?
        var tailStatus = "completed"
        var accountChangedDuringRead = false
    }

    struct Input: Decodable, Equatable, Sendable {
        let type: String
        let text: String
    }

    struct Request: Decodable, Sendable {
        struct Params: Decodable, Sendable {
            let threadId: String?
            let input: [Input]?
            let refreshToken: Bool?
            let cwd: String?
            let itemsView: String?
            let sortDirection: String?
            let limit: Int?
        }

        let method: String
        let id: Int?
        let params: Params?
    }

    private enum ScriptError: Error {
        case unexpectedLaunch
        case invalidRequest
    }

    private let scripts: [Script]
    private(set) var requests: [[Request]] = []

    init(scripts: [Script]) { self.scripts = scripts }

    func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) async throws -> EngineProcessSession {
        let launch = requests.count
        requests.append([])
        guard scripts.indices.contains(launch) else { throw ScriptError.unexpectedLaunch }

        let stdout = AsyncStream<String>.makeStream()
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            Issue.record("Scripted Codex process \(launch) did not finish")
            stdout.continuation.finish()
        }
        let finish: @Sendable () -> Void = {
            watchdog.cancel()
            stdout.continuation.finish()
        }
        return EngineProcessSession(
            pid: Int32(123 + launch), stdoutLines: stdout.stream, stderrChunks: AsyncStream { $0.finish() },
            writeStdinLine: { line in
                try await self.respond(to: line, forLaunch: launch, stdout: stdout.continuation)
            },
            closeStdin: { finish() }, cancel: { finish() }, waitForExit: { .exited(code: 0) }
        )
    }

    private func respond(to line: String, forLaunch launch: Int, stdout: AsyncStream<String>.Continuation) throws {
        let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
        requests[launch].append(request)
        if request.method == "initialized", request.id == nil { return }
        guard let id = request.id else { throw ScriptError.invalidRequest }
        let script = scripts[launch]
        switch request.method {
        case "initialize":
            try emit(["id": id, "result": [:]], to: stdout)
        case "account/read":
            try emit(["id": id, "result": [
                "account": ["type": "chatgpt", "email": script.email, "planType": "pro"],
                "requiresOpenaiAuth": true
            ]], to: stdout)
        case "thread/start", "thread/resume":
            var thread = ["id": script.threadID]
            var response: [String: Any] = [:]
            if let model = script.model { response["model"] = model }
            if !script.omitWorkspace {
                guard let cwd = script.cwd ?? request.params?.cwd else { throw ScriptError.invalidRequest }
                if script.nestedWorkspace { thread["cwd"] = cwd } else { response["cwd"] = cwd }
                if script.conflictingWorkspace { thread["cwd"] = "/another-workspace" }
            }
            response["thread"] = thread
            try emit(["id": id, "result": response], to: stdout)
        case "thread/turns/list":
            if script.accountChangedDuringRead { try emit(["method": "account/updated", "params": [:]], to: stdout) }
            let tail = ["id": script.tail ?? "unique-turn-\(launch - 1)", "status": script.tailStatus]
            try emit(["id": id, "result": ["data": [tail]]], to: stdout)
        case "turn/start":
            guard let threadID = request.params?.threadId else { throw ScriptError.invalidRequest }
            let turnID = "unique-turn-\(launch)"
            if launch == 1 {
                // Both an unrelated and a real item can arrive before the acknowledgment.
                for (key, delta) in [("foreign", "old"), (turnID, script.reply)] {
                    try emit(["method": "item/agentMessage/delta", "params": [
                        "threadId": threadID, "turnId": key, "delta": delta
                    ]], to: stdout)
                }
            }
            try emit(["id": id, "result": ["turn": ["id": turnID]]], to: stdout)
            for partial in [[:], ["id": turnID], ["id": "stale", "status": "completed"]] as [[String: String]] {
                try emit(["method": "turn/completed", "params": ["threadId": threadID, "turn": partial]], to: stdout)
            }
            for method in ["item/agentMessage/delta", "item/reasoning/textDelta", "item/completed"] {
                try emit(["method": method, "params": [
                    "threadId": threadID, "turnId": "foreign", "delta": "wrong turn",
                    "item": ["type": "agentMessage", "text": "old reply"]
                ]], to: stdout)
            }
            if launch != 1 {
                try emit(["method": "item/agentMessage/delta", "params": [
                    "threadId": threadID, "turnId": turnID, "itemId": "reply-\(launch)", "delta": script.reply
                ]], to: stdout)
            }
            try emit(["method": "turn/completed", "params": [
                "threadId": threadID, "turn": ["id": turnID, "status": "completed"]
            ]], to: stdout)
        default:
            throw ScriptError.invalidRequest
        }
    }

    private func emit(_ payload: [String: Any], to stdout: AsyncStream<String>.Continuation) throws {
        var message = payload
        message["jsonrpc"] = "2.0"
        let data = try JSONSerialization.data(withJSONObject: message)
        stdout.yield(String(decoding: data, as: UTF8.self))
    }
}
#endif
