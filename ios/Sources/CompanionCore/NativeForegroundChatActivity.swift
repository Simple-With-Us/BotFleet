import Foundation

/// Carries only lifecycle metadata from the Mac turn owners to the paired
/// broker. The owner's generation and exact stop action stay bound together.
final class NativeForegroundChatActivity: @unchecked Sendable {
    typealias Destination = NativeCompanionChat.Destination

    enum Ending: String, Sendable {
        case completed = "turn.completed"
        case failed = "turn.failed"
        case aborted = "turn.aborted"
    }

    enum Event: Sendable {
        case began(Destination)
        case ended(Destination, Ending)
    }

    private struct Turn {
        let destination: Destination
        let generation: UUID
        let stop: @Sendable () async -> Bool
    }

    private let lock = NSLock()
    private var turns: [Data: Turn] = [:]
    private var observers: [UUID: AsyncStream<Event>.Continuation] = [:]

    func begin(_ destination: Destination, generation: UUID, stop: @escaping @Sendable () async -> Bool) {
        let recipients = lock.withLock {
            turns[Data(destination.threadId.utf8)] = Turn(destination: destination, generation: generation, stop: stop)
            return Array(observers.values)
        }
        for recipient in recipients { recipient.yield(.began(destination)) }
    }

    func finish(_ destination: Destination, generation: UUID, ending: Ending) {
        let recipients = lock.withLock { () -> [AsyncStream<Event>.Continuation] in
            let key = Data(destination.threadId.utf8)
            guard let turn = turns[key], turn.generation == generation, turn.destination == destination else { return [] }
            turns.removeValue(forKey: key)
            return Array(observers.values)
        }
        for recipient in recipients { recipient.yield(.ended(destination, ending)) }
    }

    func activeDestinations() -> [Destination] { lock.withLock { turns.values.map(\.destination) } }

    func generation(for destination: Destination) -> UUID? { turn(for: destination)?.generation }

    func interrupt(_ destination: Destination, generation: UUID) async -> Bool {
        guard let turn = turn(for: destination), turn.generation == generation else { return false }
        return await turn.stop()
    }

    private func turn(for destination: Destination) -> Turn? {
        lock.withLock {
            guard let turn = turns[Data(destination.threadId.utf8)], turn.destination == destination else { return nil }
            return turn
        }
    }

    func events() -> AsyncStream<Event> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        lock.withLock { observers[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: id) }
    }
}
