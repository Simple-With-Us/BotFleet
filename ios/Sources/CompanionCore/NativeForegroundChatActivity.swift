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
    private weak var pairedApprovalBroker: NativeCompanionChat?

    func bindApprovalBroker(_ broker: NativeCompanionChat) {
        lock.withLock { pairedApprovalBroker = broker }
    }

    func approvalBroker(for destination: Destination, generation: UUID) -> NativeCompanionChat? {
        lock.withLock {
            guard let turn = turns[Data(destination.threadId.utf8)], turn.destination == destination,
                  turn.generation == generation else { return nil }
            return pairedApprovalBroker
        }
    }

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

/// A durable device link and active listener jointly authorize remote work.
/// A turn snapshots these gates so new links cannot adopt an earlier request.
final class NativeWindowApprovalAccess: @unchecked Sendable {
    struct Audience: Sendable {
        fileprivate let gates: [Data: NativeApprovalAuthorization]

        var isEmpty: Bool { !gates.values.contains(where: \.isAuthorized) }

        func permits(_ gate: NativeApprovalAuthorization?) -> Bool {
            guard let gate, gate.isAuthorized else { return false }
            return gates.values.contains { $0 === gate }
        }

        func permits(deviceID: String) -> Bool {
            gates[Data(deviceID.utf8)]?.isAuthorized == true
        }

        func deliver(to deviceID: String, _ send: () -> Void) -> Bool {
            gates[Data(deviceID.utf8)]?.whileAuthorized(send) ?? false
        }
    }

    private let lock = NSLock()
    private var gates: [Data: NativeApprovalAuthorization] = [:]

    func setLinkedDevices(_ ids: [String]) {
        let keys = Set(ids.map { Data($0.utf8) })
        lock.withLock {
            for key in Array(gates.keys) where !keys.contains(key) || gates[key]?.isAuthorized == false {
                gates.removeValue(forKey: key)?.invalidate()
            }
            for key in keys where gates[key] == nil { gates[key] = NativeApprovalAuthorization() }
        }
    }

    func authorization(for deviceID: String) -> NativeApprovalAuthorization? {
        lock.withLock { gates[Data(deviceID.utf8)] }
    }

    func install(_ authorization: NativeApprovalAuthorization?, for deviceID: String) {
        lock.withLock {
            let key = Data(deviceID.utf8)
            if gates[key] !== authorization {
                gates.removeValue(forKey: key)?.invalidate()
                gates[key] = authorization
            }
        }
    }

    func audience() -> Audience { lock.withLock { Audience(gates: gates) } }
}
