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
        #expect(sentence == "This bot could not start on this Mac.\u{00A0} Its engine program was not found.")
        for hidden in ["spawn", "CLI", "ACP", "muse-code-acp", "Executable", "harness"] {
            #expect(!sentence.localizedCaseInsensitiveContains(hidden))
        }
    }

    @Test("A stopped turn does not add a line")
    func cancelledCopyIsEmpty() {
        #expect(NativeTurnFailureCopy.sentence(code: "cancelled", detail: "ACP turn was cancelled").isEmpty)
    }
}
