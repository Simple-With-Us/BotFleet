import Foundation
import Testing
@testable import CompanionCore

#if os(macOS)
@Suite("Native Scoped Provider Stdin", .timeLimit(.minutes(1)))
struct NativeScopedStdinTests {
    private let supervisor = ProcessSupervisorActor(config: .testing)

    enum Interruption: CaseIterable, Sendable {
        case invalidated
        case cancelled
    }

    @Test(arguments: Interruption.allCases)
    func interruptedPartialReplyClosesStdinWithoutCompletingTheJSON(_ interruption: Interruption) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = directory.appendingPathComponent("read-remaining")
        let session = try await launch(arguments: ["-c", """
            /bin/dd bs=1 count=1 of=/dev/null 2>/dev/null
            echo PREFIX_READ
            while [ ! -e "$1" ]; do /bin/sleep 0.01; done
            /usr/bin/wc -c
            """, "fixture", release.path])
        defer { Task { await supervisor.cancel(pid: session.pid) } }

        let validity = NativeCodexQuestionValidity()
        let reply = #"{"id":7,"result":""# + String(repeating: "x", count: 8 * 1024 * 1024) + #""}"#
        let writer = Task {
            try await NativeCodexQuestionWrite.$validity.withValue(validity) {
                try await session.writeStdinLine(reply)
            }
        }
        defer { writer.cancel() }

        var lines = session.stdoutLines.makeAsyncIterator()
        try #require(await lines.next() == "PREFIX_READ")
        switch interruption {
        case .invalidated: validity.invalidate()
        case .cancelled: writer.cancel()
        }
        await #expect(throws: CancellationError.self) { try await writer.value }

        // The serialized writer must refuse any replacement bytes after the
        // partial frame. The child should observe EOF when it drains the pipe.
        await #expect(throws: EngineDriverError.self) {
            try await session.writeStdinLine(#"{"id":8,"result":"replacement"}"#)
        }
        try Data().write(to: release)
        let remaining = try #require(await lines.next())
        let count = try #require(Int(remaining.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(count + 1 < reply.utf8.count)
        #expect(await session.waitForExit() == .exited(code: 0))
    }

    @Test
    func invalidationBeforeAnyBytesKeepsTheNextCompleteWriteAvailable() async throws {
        let session = try await launch(arguments: ["-c", "/bin/cat"])
        defer { Task { await supervisor.cancel(pid: session.pid) } }
        let validity = NativeCodexQuestionValidity()
        validity.invalidate()
        await #expect(throws: CancellationError.self) {
            try await NativeCodexQuestionWrite.$validity.withValue(validity) {
                try await session.writeStdinLine(#"{"id":7,"result":"invalidated"}"#)
            }
        }

        let next = #"{"id":8,"result":"complete"}"#
        try await NativeCodexQuestionWrite.$validity.withValue(NativeCodexQuestionValidity()) {
            try await session.writeStdinLine(next)
        }
        let unscoped = #"{"id":9,"method":"legacy"}"#
        try await session.writeStdinLine(unscoped)
        await session.closeStdin()
        var lines = session.stdoutLines.makeAsyncIterator()
        #expect(await lines.next() == next)
        #expect(await lines.next() == unscoped)
        #expect(await lines.next() == nil)
        #expect(await session.waitForExit() == .exited(code: 0))
    }

    private func launch(arguments: [String]) async throws -> EngineProcessSession {
        return try await NativeCodexQuestionWrite.$requiresNonblockingStdin.withValue(true) {
            try await supervisor.launch(
                spec: EngineSpawnSpec(executable: "/bin/sh", arguments: arguments),
                threadId: "scoped-stdin-\(UUID().uuidString)", engineId: "fixture"
            )
        }
    }
}
#endif
