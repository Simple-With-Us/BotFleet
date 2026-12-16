import CryptoKit
import Foundation

/// Owns paired turns independently of any event-stream subscriber.
actor NativeCompanionChat {
    enum Destination: Equatable, Sendable {
        case bot(id: String, threadId: String)
        case room(id: String, threadId: String)

        init(botId: String, threadId: String) { self = .bot(id: botId, threadId: threadId) }

        var threadId: String {
            switch self {
            case .bot(_, let threadId), .room(_, let threadId): threadId
            }
        }

        static func == (left: Self, right: Self) -> Bool {
            switch (left, right) {
            case (.bot(let leftID, let leftThread), .bot(let rightID, let rightThread)),
                 (.room(let leftID, let leftThread), .room(let rightID, let rightThread)):
                leftID.utf8.elementsEqual(rightID.utf8) && leftThread.utf8.elementsEqual(rightThread.utf8)
            default: false
            }
        }
    }

    struct Receipt: Equatable, Sendable {
        let threadId: String
        let messageId: String
    }

    enum Failure: Error, Equatable, Sendable {
        case invalidPrompt, invalidRequestID, missingConversation, unavailable, busy, conflict
    }

    enum Event: Sendable {
        case busy(Destination, Bool)
        case foregroundTerminal(Destination, NativeForegroundChatActivity.Ending)
        case profile(NativeBotProfile)
        case frame(Frame)
    }

    enum StopTarget: Equatable, Sendable {
        case paired(UUID)
        case foreground(UUID)
    }

    /// Returns frames after the caller's durable prompt ID has been committed.
    typealias Send = @Sendable (_ botId: String, _ threadId: String, _ text: String, _ messageId: String)
        async throws -> AsyncStream<Frame>
    typealias Stop = @Sendable (_ threadId: String, _ messageId: String) async -> Void

    struct RoomTurns: Sendable {
        let send: @Sendable (_ roomId: String, _ threadId: String, _ text: String, _ messageId: String)
            async throws -> AsyncStream<Frame>
        let stop: @Sendable (_ roomId: String, _ threadId: String, _ messageId: String) async -> Void
    }

    private enum OwnedDestination {
        case bot(StoredBotRecord)
        case nativeRoom
    }

    private struct BotAvailability: Decodable {
        var off: Bool?
    }

    private struct Admission {
        let destination: Destination
        let text: String
        let task: Task<Receipt, Error>
    }

    private struct Turn {
        let generation: UUID
        let destination: Destination
        let messageId: String
        let admissionKey: String
        var reader: Task<Void, Never>?
        var stopTask: Task<Void, Never>?
        var stopRequested = false
    }

    private let database: DatabaseService
    private let send: Send
    private let stop: Stop
    private let roomTurns: RoomTurns?
    private let foreground: NativeForegroundChatActivity?
    private var foregroundObserver: Task<Void, Never>?
    private var profileObserver: Task<Void, Never>?
    private var admissions: [String: Admission] = [:]
    private var turns: [Data: Turn] = [:]
    private var observers: [UUID: AsyncStream<Event>.Continuation] = [:]

    init(
        database: DatabaseService, roomTurns: RoomTurns? = nil, foreground: NativeForegroundChatActivity? = nil,
        stop: @escaping Stop, send: @escaping Send
    ) {
        self.database = database
        self.roomTurns = roomTurns
        self.foreground = foreground
        self.stop = stop
        self.send = send
    }

    func submit(_ destination: Destination, text: String, requestID: String, deviceID: String) async throws -> Receipt {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !prompt.utf8.contains(0) else { throw Failure.invalidPrompt }
        guard !deviceID.isEmpty, !deviceID.utf8.contains(0), Self.isValidRequestID(requestID) else {
            throw Failure.invalidRequestID
        }

        // The durable prompt carries the client's own validated idempotency
        // key, so the phone's pending row (keyed on the same key) matches the
        // echoed prompt, and a retry with the same key replays this receipt
        // instead of minting a second prompt.  Concurrent admissions of the
        // same key from different devices stay separate in the admission
        // table, which is keyed by the device-scoped digest.
        let key = Data("\(deviceID.utf8.count):\(deviceID)\(requestID)".utf8)
        let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        let admissionKey = "phone-\(digest)"
        let messageId = requestID
        if let pending = admissions[admissionKey] {
            guard pending.destination == destination, pending.text.utf8.elementsEqual(prompt.utf8) else {
                throw Failure.conflict
            }
            return try await pending.task.value
        }

        // A cancelled waiter cannot cancel or duplicate the durable turn.
        let task = Task { try await admit(destination, text: prompt, messageId: messageId, admissionKey: admissionKey) }
        admissions[admissionKey] = Admission(destination: destination, text: prompt, task: task)
        defer { admissions.removeValue(forKey: admissionKey) }
        return try await task.value
    }

    func generation(for destination: Destination) -> UUID? {
        guard let turn = turns[Data(destination.threadId.utf8)], turn.destination == destination else { return nil }
        return turn.generation
    }

    func stopTarget(for destination: Destination) -> StopTarget? {
        switch (generation(for: destination), foreground?.generation(for: destination)) {
        case (.some(let generation), nil): .paired(generation)
        case (nil, .some(let generation)): .foreground(generation)
        // A phone admission can briefly overlap a Mac turn before the
        // dispatcher refuses it. The request cannot choose between owners.
        default: nil
        }
    }

    func interrupt(_ destination: Destination, target: StopTarget) async -> Bool {
        guard stopTarget(for: destination) == target else { return false }
        switch target {
        case .paired(let generation): return await interrupt(destination, generation: generation)
        case .foreground(let generation):
            return await foreground?.interrupt(destination, generation: generation) == true
        }
    }

    func interrupt(_ destination: Destination, generation: UUID) async -> Bool {
        let key = Data(destination.threadId.utf8)
        guard var turn = turns[key], turn.destination == destination, turn.generation == generation else { return false }
        turn.stopRequested = true
        turns[key] = turn
        if let reader = turn.reader {
            beginStop(key)
            await reader.value
        } else {
            // Admission starts the requested stop if it installs a reader.
            _ = try? await admissions[turn.admissionKey]?.task.value
            if turns[key]?.generation == generation {
                await turns[key]?.reader?.value
            }
        }
        return true
    }

    private func beginStop(_ key: Data) {
        guard let turn = turns[key], turn.reader != nil, turn.stopTask == nil else { return }
        turns[key]?.stopTask = Task {
            switch turn.destination {
            case .bot(_, let threadId): await stop(threadId, turn.messageId)
            case .room(let roomId, let threadId): await roomTurns?.stop(roomId, threadId, turn.messageId)
            }
        }
    }

    func activeDestinations() -> [Destination] {
        turns.values.map(\.destination) + (foreground?.activeDestinations() ?? [])
    }

    func events() async -> AsyncStream<Event> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        if foregroundObserver == nil, let events = foreground?.events() {
            foregroundObserver = Task { [weak self] in
                for await event in events {
                    guard let self, !Task.isCancelled else { return }
                    await self.publishForeground(event)
                }
            }
        }
        if profileObserver == nil {
            let changes = await database.nativeBotProfileChanges()
            if profileObserver == nil {
                profileObserver = Task { [weak self] in
                    for await profile in changes {
                        guard let self, !Task.isCancelled else { return }
                        await self.publish(.profile(profile))
                    }
                }
            }
        }
        return stream
    }

    deinit {
        foregroundObserver?.cancel()
        profileObserver?.cancel()
    }

    private func publishForeground(_ event: NativeForegroundChatActivity.Event) {
        switch event {
        case .began(let destination): publish(.busy(destination, true))
        case .ended(let destination, let ending):
            publish(.foregroundTerminal(destination, ending))
            publish(.busy(destination, false))
        }
    }

    private func admit(_ destination: Destination, text: String, messageId: String, admissionKey: String) async throws -> Receipt {
        let threadId = destination.threadId
        let owned = try await validate(destination)
        let receipt = Receipt(threadId: threadId, messageId: messageId)
        if let prior = try await acceptedReceipt(receipt, text: text) { return prior }

        let dispatch: () async throws -> AsyncStream<Frame>
        switch owned {
        case .bot(let bot):
            guard let availability = try? JSONDecoder().decode(BotAvailability.self, from: Data(bot.rawJSON.utf8)),
                  availability.off != true else { throw Failure.unavailable }
            dispatch = { try await self.send(bot.id, threadId, text, messageId) }
        case .nativeRoom:
            guard case .room(let roomId, _) = destination, let roomTurns else { throw Failure.unavailable }
            dispatch = { try await roomTurns.send(roomId, threadId, text, messageId) }
        }

        let key = Data(threadId.utf8)
        guard turns[key] == nil else { throw Failure.busy }
        let generation = UUID()
        turns[key] = Turn(generation: generation, destination: destination, messageId: messageId, admissionKey: admissionKey)

        let knownMessageIDs: Set<String>
        let frames: AsyncStream<Frame>
        do {
            let page = try await database.loadRecentMessages(forThread: threadId, limit: NativeDesktopFleetSource.pageSize)
            knownMessageIDs = Set(page.messages.map(\.id))
            frames = try await dispatch()
        } catch {
            if turns[key]?.generation == generation {
                turns.removeValue(forKey: key)
                publish(.busy(destination, false))
            }
            if let error = error as? NativeDesktopChatError, case .turnAlreadyActive = error { throw Failure.busy }
            if case .protocolError(code: "duplicate_user_message_id", message: _)? = error as? EngineDriverError {
                if let prior = try await acceptedReceipt(receipt, text: text) { return prior }
                throw Failure.conflict
            }
            throw Failure.unavailable
        }

        guard let turn = turns[key], turn.generation == generation else { throw Failure.unavailable }
        publish(.busy(destination, true))
        turns[key]?.reader = Task { await consume(frames, turn: turn, key: key, knownMessageIDs: knownMessageIDs) }
        if turn.stopRequested { beginStop(key) }
        return receipt
    }

    private func validate(_ destination: Destination) async throws -> OwnedDestination {
        let threadId = destination.threadId
        guard !threadId.isEmpty, !threadId.utf8.contains(0),
              let thread = try await database.loadThread(id: threadId),
              thread.id.utf8.elementsEqual(threadId.utf8) else { throw Failure.missingConversation }
        switch destination {
        case .bot(let botId, _):
            guard thread.botId?.utf8.elementsEqual(botId.utf8) == true,
                  let bot = try await database.loadBot(id: botId) else { throw Failure.missingConversation }
            return .bot(bot)
        case .room(let roomId, _):
            guard thread.botId == nil else { throw Failure.missingConversation }
            if let room = try await database.loadNativeRoom(id: roomId) {
                guard room.threadId.utf8.elementsEqual(threadId.utf8) else { throw Failure.missingConversation }
                return .nativeRoom
            }
            if let legacy = try await database.loadLegacyRoom(id: roomId),
               legacy.threadId.utf8.elementsEqual(threadId.utf8) {
                throw Failure.unavailable
            }
            throw Failure.missingConversation
        }
    }

    private func acceptedReceipt(_ receipt: Receipt, text: String) async throws -> Receipt? {
        guard let prior = try await database.loadMessage(id: receipt.messageId) else { return nil }
        guard prior.threadId.utf8.elementsEqual(receipt.threadId.utf8), prior.role == "user", prior.kind == "text",
              prior.content.utf8.elementsEqual(text.utf8) else { throw Failure.conflict }
        return receipt
    }

    private func consume(_ frames: AsyncStream<Frame>, turn: Turn, key: Data, knownMessageIDs: Set<String>) async {
        let destination = turn.destination
        let threadId = destination.threadId
        var seenMessages = knownMessageIDs
        let prompt = try? await database.loadMessage(id: turn.messageId)
        guard turns[key]?.generation == turn.generation else { return }
        if let prompt, prompt.threadId.utf8.elementsEqual(threadId.utf8), prompt.role == "user", prompt.kind == "text",
           let message = NativeDesktopFleetSource.message(from: prompt) {
            seenMessages.insert(message.id)
            publish(.frame(.message(threadId: threadId, message: message)))
        }

        var ending: RuntimeEvent?
        for await frame in frames {
            guard turns[key]?.generation == turn.generation else { return }
            switch frame {
            case .message(let frameThread, let message):
                guard frameThread.utf8.elementsEqual(threadId.utf8), seenMessages.insert(message.id).inserted else { continue }
            case .messagePatch(let frameThread, _):
                guard frameThread.utf8.elementsEqual(threadId.utf8) else { continue }
            case .room(let room):
                guard destination == .room(id: room.id, threadId: room.threadId) else { continue }
            case .runtime(let event):
                guard event.threadId.utf8.elementsEqual(threadId.utf8) else { continue }
                if ["turn.completed", "turn.failed", "turn.aborted"].contains(event.type) {
                    ending = event
                    continue
                }
            default:
                continue
            }
            publish(.frame(frame))
        }

        // A closed frame stream alone does not release a driver in teardown.
        await turns[key]?.stopTask?.value
        guard let settled = turns[key], settled.generation == turn.generation else { return }
        turns.removeValue(forKey: key)
        let fallback: String
        if case .room = destination, !settled.stopRequested { fallback = "turn.completed" }
        else { fallback = "turn.aborted" }
        publish(.frame(.runtime(ending ?? RuntimeEvent(type: fallback, threadId: threadId))))
        publish(.busy(destination, false))
    }

    private func publish(_ event: Event) {
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private static func isValidRequestID(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
    }
}
