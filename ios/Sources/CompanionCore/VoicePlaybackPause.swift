import Foundation

/// One reply's audio can be held by the listener, iOS, or both. Crossing a
/// clip or utterance boundary uses the same hold as the current audio.
@MainActor
public final class VoicePlaybackPause {
    public enum Reason: Hashable, Sendable {
        case listener, interruption
    }

    private var reasons: Set<Reason> = []
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var stopped = false

    public init() {}

    public var isHeld: Bool { !reasons.isEmpty }
    public var isPausedByListener: Bool { reasons.contains(.listener) }

    public func hold(_ reason: Reason) { reasons.insert(reason) }

    public func release(_ reason: Reason) {
        reasons.remove(reason)
        if !isHeld { wakeAll() }
    }

    public func stop() {
        stopped = true
        wakeAll()
    }

    public func waitUntilPlaying() async throws {
        while true {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            guard isHeld else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting[id] = $0 }
            } onCancel: {
                Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume() }
            }
        }
    }

    private func wakeAll() {
        let current = waiting
        waiting.removeAll()
        for waiter in current.values { waiter.resume() }
    }
}
