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

    @Test("The widened PATH lists the same well-known install dirs as the desktop server")
    func augmentedPathIncludesDesktopKnownDirs() {
        let path = MacCliSearchPath.augmented(path: "/usr/bin:/bin", home: "/Users/someone")
        for fragment in [
            "/Users/someone/.minimax-code/bin",
            "/Users/someone/.kimi-code/bin",
            "/Users/someone/.grok/bin",
            "/Users/someone/.opencode/bin",
            "/Users/someone/.claude/local",
            "/Users/someone/apps/clutch-runtime",
            "/Users/someone/apps/dsh-runtime",
            "/Users/someone/.bun/bin",
            "/Users/someone/.asdf/shims",
            "/Users/someone/.deno/bin",
        ] {
            #expect(path.contains(fragment), "missing \(fragment)")
        }
    }

    @Test("Homebrew directories precede volta, bun, asdf, deno and nvm, matching the desktop server")
    func supplementalOrderMatchesDesktopKnownDirs() {
        let dirs = MacCliSearchPath.supplementalDirectories(home: "/Users/someone")
        func index(of dir: String) -> Int {
            dirs.firstIndex(of: dir) ?? Int.max
        }
        #expect(index(of: "/Users/someone/.minimax-code/bin") < index(of: "/opt/homebrew/bin"))
        #expect(index(of: "/opt/homebrew/bin") < index(of: "/Users/someone/.volta/bin"))
        #expect(index(of: "/usr/local/bin") < index(of: "/Users/someone/.bun/bin"))
        #expect(index(of: "/opt/homebrew/bin") < index(of: "/Users/someone/.asdf/shims"))
        #expect(index(of: "/opt/homebrew/bin") < index(of: "/Users/someone/.deno/bin"))
    }

    @Test("A Finder PATH still finds a program in the grok install directory")
    func finderPathFindsGrokBin() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-home-\(UUID().uuidString)", isDirectory: true) // pragma: allowlist secret
        let bin = home.appendingPathComponent(".grok/bin", isDirectory: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true) // pragma: allowlist secret
        defer { try? FileManager.default.removeItem(at: home) }
        let program = bin.appendingPathComponent("grok")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)

        let found = MacCliSearchPath.resolve(
            executable: "grok",
            path: "/usr/bin:/bin:/usr/sbin:/sbin",
            home: home.path,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )
        #expect(found == program.path)
    }

    @Test("A Finder PATH still finds a program in the opencode install directory")
    func finderPathFindsOpencodeBin() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-home-\(UUID().uuidString)", isDirectory: true) // pragma: allowlist secret
        let bin = home.appendingPathComponent(".opencode/bin", isDirectory: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true) // pragma: allowlist secret
        defer { try? FileManager.default.removeItem(at: home) }
        let program = bin.appendingPathComponent("opencode")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)

        let found = MacCliSearchPath.resolve(
            executable: "opencode",
            path: "/usr/bin:/bin:/usr/sbin:/sbin",
            home: home.path,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )
        #expect(found == program.path)
    }

    @Test("nvm version bin directories are newest node first")
    func nvmBinsNewestFirst() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-home-\(UUID().uuidString)", isDirectory: true) // pragma: allowlist secret
        let nvmBase = home.appendingPathComponent(".nvm/versions/node", isDirectory: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(
            at: nvmBase.appendingPathComponent("v9.0.0/bin", isDirectory: true), // pragma: allowlist secret
            withIntermediateDirectories: true // pragma: allowlist secret
        )
        try FileManager.default.createDirectory(
            at: nvmBase.appendingPathComponent("v24.2.0/bin", isDirectory: true), // pragma: allowlist secret
            withIntermediateDirectories: true // pragma: allowlist secret
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let path = MacCliSearchPath.augmented(path: "/usr/bin", home: home.path)
        let v24 = path.range(of: "\(home.path)/.nvm/versions/node/v24.2.0/bin")
        let v9 = path.range(of: "\(home.path)/.nvm/versions/node/v9.0.0/bin")
        #expect(v24 != nil)
        #expect(v9 != nil)
        if let v24, let v9 {
            #expect(v24.lowerBound < v9.lowerBound)
        }
    }

    @Test("The canonical mcode directory wins over a matching symlink in local bin")
    func canonicalMcodeBeatsLocalSymlinkFarm() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-home-\(UUID().uuidString)", isDirectory: true) // pragma: allowlist secret
        let farm = home.appendingPathComponent(".local/bin", isDirectory: true) // pragma: allowlist secret
        let canonical = home.appendingPathComponent(".minimax-code/bin", isDirectory: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(at: farm, withIntermediateDirectories: true) // pragma: allowlist secret
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true) // pragma: allowlist secret
        defer { try? FileManager.default.removeItem(at: home) }
        let farmBinary = farm.appendingPathComponent("mcode")
        let realBinary = canonical.appendingPathComponent("mcode")
        try Data("#!/bin/sh\necho farm\n".utf8).write(to: farmBinary)
        try Data("#!/bin/sh\necho real\n".utf8).write(to: realBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: farmBinary.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realBinary.path)

        let path = MacCliSearchPath.augmented(
            path: "/usr/bin:\(farm.path)",
            home: home.path
        )
        let farmIdx = path.range(of: farm.path)?.lowerBound
        let canonIdx = path.range(of: canonical.path)?.lowerBound
        #expect(farmIdx != nil)
        #expect(canonIdx != nil)
        if let farmIdx, let canonIdx {
            #expect(canonIdx < farmIdx)
        }

        let found = MacCliSearchPath.resolve(
            executable: "mcode",
            path: "/usr/bin:\(farm.path)",
            home: home.path,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )
        #expect(found == realBinary.path)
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
