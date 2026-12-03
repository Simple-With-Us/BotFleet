import Foundation
import Testing
@testable import CompanionCore

/// A room's thread carries no bot of its own, so every native runner has to
/// name the answering bot when it launches a process for that thread.
@Suite("Every native runner names the answering bot")
struct NativeRunnerRoomTurnTests {
    /// Records the bot a launch named, then refuses the launch.
    private actor RecordingBotLauncher: EngineProcessLauncher {
        private(set) var capturedBotId: String?

        func launch(spec: EngineSpawnSpec, threadId: String, engineId: String) async throws -> EngineProcessSession {
            throw NativeRunnerRoomTurnError.launchRefused
        }

        func launch(spec: EngineSpawnSpec, threadId: String, engineId: String, botId: String) async throws -> EngineProcessSession {
            capturedBotId = botId
            throw NativeRunnerRoomTurnError.launchRefused
        }

        func recordedBot() -> String? {
            capturedBotId
        }
    }

    private enum NativeRunnerRoomTurnError: Error {
        case launchRefused
    }

    @Test("Claude, Codex and Antigravity name the answering bot for a room's thread")
    func everyRunnerNamesTheAnsweringBot() async throws {
        let input = TurnInput(
            threadId: "thread-room",
            botId: "bot-room-member",
            prompt: "answer in the room"
        )

        let claudeLauncher = RecordingBotLauncher()
        let claude = ClaudeStreamRunner(launcher: claudeLauncher)
        await #expect(throws: NativeRunnerRoomTurnError.self) {
            _ = try await claude.sendTurn(input: input)
        }
        #expect(await claudeLauncher.recordedBot() == "bot-room-member")

        let codexLauncher = RecordingBotLauncher()
        let codex = CodexAppServerRunner(launcher: codexLauncher)
        await #expect(throws: NativeRunnerRoomTurnError.self) {
            _ = try await codex.sendTurn(input: input)
        }
        #expect(await codexLauncher.recordedBot() == "bot-room-member")

        let antigravityLauncher = RecordingBotLauncher()
        let antigravity = AntigravityStreamRunner(launcher: antigravityLauncher)
        await #expect(throws: NativeRunnerRoomTurnError.self) {
            _ = try await antigravity.sendTurn(input: input)
        }
        #expect(await antigravityLauncher.recordedBot() == "bot-room-member")
    }
}
