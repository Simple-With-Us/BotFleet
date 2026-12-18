import Foundation
import os

/// Trusted only within the task that dispatches one Room speaker's turn.
struct NativeRoomLaunchAuthority: Sendable {
    @TaskLocal static var current: NativeRoomLaunchAuthority?

    let roomId: String
    let roomThreadId: String
    let invocationId: String
    let responderBotId: String
    let lifetime = NativeRoomInvocationLifetime()
}

final class NativeRoomInvocationLifetime: Sendable {
    let promptGate = NativeRoomPromptGate()
    private let processes = OSAllocatedUnfairLock(initialState: [UUID: NativeRoomProcess]())
    struct Completion: Sendable {
        let route: NativeEngineRoute
        let timing: NativeReplyTiming?
    }

    private let reply = OSAllocatedUnfairLock<Completion?>(initialState: nil)

    var completion: Completion? { reply.withLock { $0 } }

    func recordCompletedRoute(_ route: NativeEngineRoute, timing: NativeReplyTiming?) {
        reply.withLock { $0 = Completion(route: route, timing: timing) }
    }

    func track(_ session: EngineProcessSession) -> EngineProcessSession {
        let id = UUID()
        let process = NativeRoomProcess(session: session)
        processes.withLock { $0[id] = process }
        return session.ownedByRoom(
            writeStdinLine: { line in
                try self.promptGate.check()
                try await session.writeStdinLine(line)
            },
            cancel: { await process.cancel() },
            waitForExit: {
                let reason = await process.waitForExit()
                self.forget(id)
                return reason
            }
        )
    }

    /// Called after the dispatcher has drained launch, so the exact set of
    /// processes includes any session returned after cancellation began.
    func cancelProcessesAndWait() async {
        let pending = processes.withLock { $0 }
        for (id, process) in pending {
            await process.cancel()
            _ = await process.waitForExit()
            forget(id)
        }
    }

    private func forget(_ id: UUID) {
        processes.withLock { _ = $0.removeValue(forKey: id) }
    }
}

/// The Room cancellation handler must be able to close this synchronously.
/// Callers may hold it only for a nonblocking write.
final class NativeRoomPromptGate: Sendable {
    private let revoked = OSAllocatedUnfairLock(initialState: false)

    func revoke() {
        revoked.withLock { $0 = true }
    }

    func check() throws {
        try whileOpen {}
    }

    func whileOpen<Result>(_ action: () throws -> Result) throws -> Result {
        try revoked.withLock { stopped in
            if stopped { throw CancellationError() }
            return try action()
        }
    }
}

/// A process can receive both outbound requests and replies to incoming RPC.
/// Only one frame may use stdin until its entire line has been written.
actor NativeRoomStdinWriter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let gate: NativeRoomPromptGate
    private var writing = false
    private var interruptedFrame = false
    private var waiters: [Waiter] = []

    init(gate: NativeRoomPromptGate) { self.gate = gate }

    var queuedFrameCount: Int { waiters.count }

    func write(_ data: Data, step: @Sendable (Data, Int) throws -> Int) async throws {
        try gate.check()
        try await acquire()
        var written = 0
        defer {
            // A following line cannot repair an unterminated frame.
            if written > 0 && written < data.count { interruptedFrame = true }
            release()
        }

        try Task.checkCancellation()
        try gate.check()
        guard !interruptedFrame else {
            throw EngineDriverError.stdinWriteFailed("A Room stdin frame was interrupted")
        }
        while written < data.count {
            try Task.checkCancellation()
            let count = try gate.whileOpen { try step(data, written) }
            if count == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            written += count
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        guard writing else {
            writing = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty {
            writing = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }
}

private actor NativeRoomProcess {
    private let session: EngineProcessSession
    private var cancellation: Task<Void, Never>?
    private var exit: Task<ProcessExitReason, Never>?

    init(session: EngineProcessSession) {
        self.session = session
    }

    func cancel() async {
        if cancellation == nil {
            cancellation = Task { await session.cancel() }
        }
        await cancellation?.value
    }

    func waitForExit() async -> ProcessExitReason {
        if let exit { return await exit.value }
        let task = Task { await session.waitForExit() }
        exit = task
        return await task.value
    }
}
