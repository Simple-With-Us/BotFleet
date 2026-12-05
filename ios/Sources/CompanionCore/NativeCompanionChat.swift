import CryptoKit
import Foundation

/// Runs paired-device turns on the Mac's shared engine and keeps those turns
/// alive across listener and stream reconnects.
public actor NativeCompanionChat {
    public enum Destination: Hashable, Sendable {
        case bot(id: String, threadId: String)
        case room(id: String, threadId: String)

        public var threadId: String {
            switch self {
            case .bot(_, let threadId), .room(_, let threadId): threadId
            }
        }
    }

    public struct Receipt: Encodable, Sendable {
        public let ok = true
        public let threadId: String
        public let messageId: String
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidPrompt
        case invalidRequestID
        case missingConversation
        case unavailable
        case unsupportedRoomResponder
        case busy
        case conflict
    }

    public enum Event: Sendable {
        case busy(Destination, Bool)
        case frame(Frame)
    }

    typealias Send = @Sendable (
        _ botId: String, _ threadId: String, _ text: String, _ roomId: String?, _ userMessageId: String
    ) async throws -> AsyncStream<Frame>

    typealias Stop = @Sendable (_ threadId: String, _ userMessageId: String) async -> Void

    private struct BotAvailability: Decodable {
        var off: Bool?
        var hidden: Bool?
    }

    private enum OwnedDestination {
        case bot(String)
        case legacyRoom(Room)
        case nativeRoom(Room)
    }

    private struct Admission {
        var destination: Destination
        var text: String
        var task: Task<Receipt, Error>
    }

    private struct Turn {
        var id: UUID
        var destination: Destination
        var messageId: String
        var isNativeRoom: Bool
        var reader: Task<Void, Never>?
        var stopTask: Task<Void, Never>?
        var stopRequested = false
    }

    private let database: DatabaseService
    private let desktopChat: NativeDesktopChat?
    private let send: Send
    private let stop: Stop?
    private var admissions: [String: Admission] = [:]
    private var turns: [String: Turn] = [:]
    private var observers: [UUID: AsyncStream<Event>.Continuation] = [:]

    init(database: DatabaseService, chat: NativeDesktopChat) {
        self.init(database: database, desktopChat: chat, stop: { threadId, messageId in
            await chat.cancelCompanionTurn(threadId: threadId, userMessageId: messageId)
        }) { botId, threadId, text, roomId, messageId in
            try await chat.prepareCompanionTurn(botId: botId)
            return try await chat.send(
                botId: botId, threadId: threadId, text: text, roomId: roomId, userMessageId: messageId
            )
        }
    }

    init(database: DatabaseService, desktopChat: NativeDesktopChat? = nil, stop: Stop? = nil, send: @escaping Send) {
        self.database = database
        self.desktopChat = desktopChat
        self.send = send
        self.stop = stop
    }

    public func submit(
        _ destination: Destination, text: String, requestID: String, deviceID: String
    ) async throws -> Receipt {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !prompt.utf8.contains(0) else { throw Failure.invalidPrompt }
        guard !deviceID.isEmpty, Self.isValidRequestID(requestID) else { throw Failure.invalidRequestID }

        // A request ID is local to a paired device, even when two devices
        // submit the same nonce or arrive on different addresses.
        let input = Data("\(deviceID.utf8.count):\(deviceID)\(requestID)".utf8)
        let digest = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        let messageId = "phone-\(digest)"
        if let pending = admissions[messageId] {
            guard pending.destination == destination, pending.text == prompt else { throw Failure.conflict }
            return try await pending.task.value
        }

        // Admission belongs to the runtime. Cancelling one HTTP waiter
        // cannot cancel or create another copy of the accepted turn.
        let task = Task { try await admit(destination, text: prompt, messageId: messageId) }
        admissions[messageId] = Admission(destination: destination, text: prompt, task: task)
        defer { admissions.removeValue(forKey: messageId) }
        return try await task.value
    }

    public func generation(for destination: Destination) -> UUID? {
        guard let turn = turns[destination.threadId], turn.destination == destination else { return nil }
        return turn.id
    }

    public func interrupt(_ destination: Destination, generation: UUID? = nil) async -> Bool {
        let threadId = destination.threadId
        guard var turn = turns[threadId], turn.destination == destination,
              generation == nil || turn.id == generation else { return false }
        turn.stopRequested = true
        turns[threadId] = turn
        if let reader = turn.reader {
            beginStop(threadId: threadId)
            await reader.value
        } else {
            // Stop may arrive while the prompt is still being committed.
            // Admission installs the reader and starts the requested stop.
            _ = try? await admissions[turn.messageId]?.task.value
            if turns[threadId]?.id == turn.id {
                await turns[threadId]?.reader?.value
            }
        }
        return true
    }

    private func beginStop(threadId: String) {
        guard let turn = turns[threadId], let reader = turn.reader, turn.stopTask == nil else { return }
        if turn.isNativeRoom, case .room(let roomId, _) = turn.destination, let desktopChat {
            let messageId = turn.messageId
            turns[threadId]?.stopTask = Task {
                await desktopChat.cancelCompanionRoom(roomId: roomId, threadId: threadId, userMessageId: messageId)
            }
            return
        }
        guard let stop else {
            reader.cancel()
            return
        }
        let messageId = turn.messageId
        turns[threadId]?.stopTask = Task { await stop(threadId, messageId) }
    }

    public func activeDestinations() -> [Destination] {
        turns.values.map(\.destination)
    }

    func foregroundRoomDestinations() async -> [Destination] {
        await desktopChat?.foregroundRoomDestinations() ?? []
    }

    func foregroundRoomGeneration(for destination: Destination) async -> UUID? {
        await desktopChat?.foregroundRoomGeneration(for: destination)
    }

    func stopForegroundRoom(_ destination: Destination, generation: UUID) async -> Bool {
        await desktopChat?.stopForegroundRoom(destination, generation: generation) ?? false
    }

    public func events() -> AsyncStream<Event> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func admit(_ destination: Destination, text: String, messageId: String) async throws -> Receipt {
        let owned = try await validatedDestination(destination)
        let threadId = destination.threadId
        let receipt = Receipt(threadId: threadId, messageId: messageId)
        if let prior = try await acceptedReceipt(receipt, text: text) { return prior }

        let isNativeRoom: Bool
        let dispatch: () async throws -> AsyncStream<Frame>
        let send = self.send
        switch owned {
        case .bot(let id):
            guard try await isAvailable(id, includeHidden: true) else { throw Failure.unavailable }
            isNativeRoom = false
            dispatch = { try await send(id, threadId, text, nil, messageId) }
        case .legacyRoom(let room):
            let botId = try await responder(for: room)
            guard try await isAvailable(botId) else { throw Failure.unavailable }
            isNativeRoom = false
            dispatch = { try await send(botId, threadId, text, room.id, messageId) }
        case .nativeRoom(let room):
            guard let desktopChat else { throw Failure.unavailable }
            isNativeRoom = true
            dispatch = {
                try await desktopChat.sendCompanionRoom(
                    roomId: room.id, threadId: threadId, text: text, userMessageId: messageId
                )
            }
        }
        guard turns[threadId] == nil else { throw Failure.busy }
        let generation = UUID()
        turns[threadId] = Turn(id: generation, destination: destination, messageId: messageId, isNativeRoom: isNativeRoom)

        let knownMessageIDs: Set<String>
        let frames: AsyncStream<Frame>
        do {
            let page = try await database.loadRecentMessages(forThread: threadId, limit: NativeDesktopFleetSource.pageSize)
            knownMessageIDs = Set(page.messages.map(\.id))
            frames = try await dispatch()
        } catch {
            if turns[threadId]?.id == generation {
                turns.removeValue(forKey: threadId)
                // A roster snapshot or earlier turn's refresh may have
                // already observed this reservation before it failed.
                publish(.busy(destination, false))
            }
            if let error = error as? NativeDesktopChatError,
               case .turnAlreadyActive = error { throw Failure.busy }
            if case .protocolError(code: "duplicate_user_message_id", message: _)? = error as? EngineDriverError {
                // The shared writer can commit this ID after our initial lookup.
                if let prior = try await acceptedReceipt(receipt, text: text) { return prior }
                throw Failure.conflict
            }
            throw Failure.unavailable
        }

        guard let active = turns[threadId], active.id == generation else { throw Failure.unavailable }
        publish(.busy(destination, true))
        let reader = Task {
            await consume(
                frames, destination: destination, generation: generation,
                messageId: messageId, knownMessageIDs: knownMessageIDs
            )
        }
        turns[threadId]?.reader = reader
        if active.stopRequested { beginStop(threadId: threadId) }
        return receipt
    }

    private func acceptedReceipt(_ receipt: Receipt, text: String) async throws -> Receipt? {
        guard let prior = try await database.loadMessage(id: receipt.messageId) else { return nil }
        guard prior.threadId.utf8.elementsEqual(receipt.threadId.utf8), prior.role == "user", prior.content == text else {
            throw Failure.conflict
        }
        return receipt
    }

    private func validatedDestination(_ destination: Destination) async throws -> OwnedDestination {
        guard try await database.hasCompanionConversation(destination.threadId),
              let thread = try await database.loadThread(id: destination.threadId) else {
            throw Failure.missingConversation
        }
        switch destination {
        case .bot(let botId, _):
            guard thread.botId?.utf8.elementsEqual(botId.utf8) == true else { throw Failure.missingConversation }
            return .bot(botId)
        case .room(let roomId, let threadId):
            guard thread.botId == nil else { throw Failure.missingConversation }
            if let room = try await database.loadNativeRoom(id: roomId) {
                guard room.threadId.utf8.elementsEqual(threadId.utf8) else { throw Failure.missingConversation }
                return .nativeRoom(room)
            }
            guard let room = try await database.loadLegacyRoom(id: roomId),
                  room.threadId.utf8.elementsEqual(threadId.utf8) else { throw Failure.missingConversation }
            return .legacyRoom(room)
        }
    }

    private func responder(for room: Room) async throws -> String {
        // The standalone paired route runs one engine turn. The hosted
        // mentions/everyone policies cannot be represented by a fallback
        // to an arbitrary member.
        switch room.defaultResponder.kind {
        case "mentions", "everyone":
            throw Failure.unsupportedRoomResponder
        default:
            break
        }
        if let lead = room.defaultResponder.botId, room.memberIds.contains(lead),
           try await isAvailable(lead) {
            return lead
        }
        for member in room.memberIds {
            if try await isAvailable(member) { return member }
        }
        throw Failure.unavailable
    }

    private func isAvailable(_ botId: String, includeHidden: Bool = false) async throws -> Bool {
        guard let bot = try await database.loadBot(id: botId),
              let availability = try? JSONDecoder().decode(BotAvailability.self, from: Data(bot.rawJSON.utf8))
        else { return false }
        return availability.off != true && (includeHidden || availability.hidden != true)
    }

    private func consume(
        _ frames: AsyncStream<Frame>, destination: Destination, generation: UUID,
        messageId: String, knownMessageIDs: Set<String>
    ) async {
        let threadId = destination.threadId
        var seenMessages = knownMessageIDs
        if let prompt = try? await database.loadMessage(id: messageId),
           let message = NativeDesktopFleetSource.message(from: prompt) {
            seenMessages.insert(message.id)
            publish(.frame(.message(threadId: threadId, message: message)))
        }
        var ending: RuntimeEvent?
        for await frame in frames {
            guard turns[threadId]?.id == generation else { return }
            if case .message(_, let message) = frame, !seenMessages.insert(message.id).inserted { continue }
            if case .runtime(let event) = frame,
               ["turn.completed", "turn.failed", "turn.aborted"].contains(event.type) {
                ending = event
            } else {
                publish(.frame(frame))
            }
        }
        // The stream can close before the driver has finished stopping. Keep
        // the turn reserved and busy until the exact cancellation has drained.
        await turns[threadId]?.stopTask?.value
        guard let turn = turns[threadId], turn.id == generation else { return }
        turns.removeValue(forKey: threadId)
        let fallbackType = turn.isNativeRoom && !turn.stopRequested ? "turn.completed" : "turn.aborted"
        publish(.frame(.runtime(ending ?? RuntimeEvent(type: fallbackType, threadId: threadId))))
        publish(.busy(destination, false))
    }

    private func publish(_ event: Event) {
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    static func isValidRequestID(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
    }
}
