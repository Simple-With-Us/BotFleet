import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Mac turn reply (BF-2737)")
struct NativeMacTurnReplyTests {
    @Test("A Finder PATH still finds an engine installed in the user local bin")
    func finderPathFindsLocalBin() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-home-\(UUID().uuidString)", isDirectory: true) // pragma: allowlist secret
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true) // pragma: allowlist secret
        defer { try? FileManager.default.removeItem(at: home) }
        let program = bin.appendingPathComponent("muse-code-acp")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)

        let found = MacCliSearchPath.resolve(
            executable: "muse-code-acp",
            path: "/usr/bin:/bin:/usr/sbin:/sbin",
            home: home.path,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )

        #expect(found == program.path)
    }

    @Test("An engine already on the given PATH wins over a later supplemental directory")
    func givenPathWins() {
        let found = MacCliSearchPath.resolve(
            executable: "muse",
            path: "/usr/bin:/opt/app/bin",
            home: "/Users/someone",
            isExecutable: { $0 == "/opt/app/bin/muse" || $0 == "/Users/someone/.local/bin/muse" }
        )
        #expect(found == "/opt/app/bin/muse")
    }

    @Test("The widened PATH keeps the caller's entries first")
    func augmentedPathKeepsCallerEntriesFirst() {
        let path = MacCliSearchPath.augmented(path: "/usr/bin:/bin", home: "/Users/someone")
        #expect(path.hasPrefix("/usr/bin:/bin:"))
        #expect(path.contains("/Users/someone/.local/bin"))
        #expect(path.contains("/opt/homebrew/bin"))
    }

    @Test("A missing engine is explained without program names or protocol words")
    func missingProgramCopy() {
        let sentence = NativeTurnFailureCopy.sentence(
            code: "spawn_error",
            detail: "Failed to spawn CLI process: Executable 'muse-code-acp' not found"
        )
        #expect(sentence == "This bot could not start on this Mac.\u{00A0} It could not find what it needs to run.")
        expectPlain(sentence)
    }

    @Test("The other failure sentences stay free of developer words")
    func otherFailureCopy() {
        let stall = NativeTurnFailureCopy.sentence(code: "stall_timeout", detail: "quiet")
        let model = NativeTurnFailureCopy.sentence(code: "unknown_model", detail: "muse-spark")
        let ended = NativeTurnFailureCopy.sentence(code: "eof_before_result", detail: "eof")
        let busy = NativeTurnFailureCopy.sentence(code: "all_routes_held", detail: "held")
        let save = NativeTurnFailureCopy.sentence(code: "persistence_failed", detail: "write")
        let again = NativeTurnFailureCopy.sentence(code: "spawn_error", detail: "posix_spawn failed with status 1")
        #expect(stall == "This bot went quiet before it replied.")
        #expect(model == "The model this bot uses is not available.\u{00A0} Choose another model and try again.")
        #expect(ended == "This bot stopped before it replied.\u{00A0} Try sending the message again.")
        #expect(busy == "This bot is busy right now.\u{00A0} Try again in a moment.")
        #expect(save == "This bot could not save its reply on this Mac.")
        #expect(again == "This bot could not start on this Mac.\u{00A0} Try sending the message again.")
        for sentence in [stall, model, ended, busy, save, again] {
            expectPlain(sentence)
        }
    }

    @Test("A spawn failure status line is the plain sentence")
    func spawnFailureStatusLine() {
        let error = EngineDriverError.spawnFailed("Executable 'muse-code-acp' not found")
        let line = NativeTurnFailureCopy.statusLine(for: error)
        #expect(line == "This bot could not start on this Mac.\u{00A0} It could not find what it needs to run.")
        expectPlain(line)
        #expect(!line.localizedCaseInsensitiveContains("Failed to spawn"))
    }

    @Test("A failed turn event does not carry its raw wording into the window")
    func errorEventBecomesABareEnding() {
        let raw = "Failed to spawn CLI process: Executable 'muse-code-acp' not found"
        let frames = NativeDesktopChatFrames.frames(
            for: .error(code: "spawn_error", message: raw),
            threadId: "thread-a"
        )
        #expect(frames.count == 1)
        guard case .runtime(let event) = frames[0] else {
            Issue.record("expected a runtime ending")
            return
        }
        #expect(event.type == "turn.failed")
        #expect(event.delta == nil)
        let shown = (event.delta ?? "") + (event.streamKind ?? "")
        #expect(!shown.localizedCaseInsensitiveContains("muse-code-acp"))
        #expect(!shown.localizedCaseInsensitiveContains("spawn"))
    }

    private func expectPlain(_ sentence: String) {
        for hidden in ["spawn", "CLI", "ACP", "muse-code-acp", "Executable", "harness", "engine", "turn"] {
            #expect(!sentence.localizedCaseInsensitiveContains(hidden), "\(hidden) leaked into \(sentence)")
        }
    }

    @Test("Removing PATH does not rebuild a search path for a bare program name")
    func unsetPathDoesNotSearch() {
        let bare = MacCliSearchPath.resolve(
            executable: "muse-code-acp",
            path: nil,
            home: "/Users/someone",
            search: .absoluteOnly,
            isExecutable: { _ in "x".count == 1 }
        )
        #expect(bare == nil)
        let relative = MacCliSearchPath.resolve(
            executable: "bin/muse",
            path: nil,
            home: "/Users/someone",
            search: .absoluteOnly,
            isExecutable: { _ in "x".count == 1 }
        )
        #expect(relative == nil)
        let absolute = MacCliSearchPath.resolve(
            executable: "/usr/local/bin/muse",
            path: nil,
            home: "/Users/someone",
            search: .absoluteOnly,
            isExecutable: { $0 == "/usr/local/bin/muse" }
        )
        #expect(absolute == "/usr/local/bin/muse")
    }

    @Test("A stopped turn does not add a line")
    func cancelledCopyIsEmpty() {
        #expect(NativeTurnFailureCopy.sentence(code: "cancelled", detail: "ACP turn was cancelled").isEmpty)
    }
}
