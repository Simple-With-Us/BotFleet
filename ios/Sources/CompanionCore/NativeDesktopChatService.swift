import Foundation

/// Why a desktop chat message could not start a native turn.  Every case is
/// a gate the message stopped at, named so the window can say which one.
public enum NativeDesktopChatError: LocalizedError, Equatable, Sendable {
    /// The message was empty once whitespace was trimmed.
    case emptyMessage
    /// No native execution profile is registered for the bot, so it has no
    /// engine on this Mac yet.
    case botNotRegistered(botId: String)
    /// The thread is missing from the native store or belongs to another bot.
    case threadNotOwned(threadId: String)
    /// The room has no member the native runtime can answer for.
    case roomWithoutMembers
    /// The room is missing from the native store, or the bot is not a
    /// member of it.
    case roomNotOwned(roomId: String)
    /// The execution context held the turn (no credentials or workspace).
    case held(NativeWorkHoldReason)
    /// The bot's runtime owner is still the Node harness, so the native
    /// runtime is fenced from answering it.
    case runtimeNotNative(botId: String)
    /// The bot's runtime owner is changing right now; the message can be
    /// sent again once the switch settles.
    case runtimeSwitchInProgress(botId: String)
    /// A turn is already running on this thread.
    case turnAlreadyActive(threadId: String)

    public var errorDescription: String? {
        switch self {
        case .emptyMessage:
            return "Type a message first."
        case .botNotRegistered(let botId):
            return "Bot \(botId) has no native engine on this Mac yet."
        case .roomWithoutMembers:
            return "Pick at least one bot with an engine on this Mac for the room."
        case .roomNotOwned(let roomId):
            return "Room \(roomId) is not in the native store, or this bot is not a member of it."
        case .threadNotOwned(let threadId):
            return "Thread \(threadId) does not belong to this bot in the native store."
        case .held(.waitingForLogin):
            return "This bot is waiting for its engine login on this Mac."
        case .held(.credentialsUnavailable):
            return "This bot's engine credentials or workspace are not available on this Mac."
        case .runtimeNotNative(let botId):
            return "Bot \(botId) still answers through the Node harness, so this Mac cannot run its turn."
        case .runtimeSwitchInProgress(let botId):
            return "Bot \(botId) is switching runtimes right now.  Send the message again in a moment."
        case .turnAlreadyActive(let threadId):
            return "A turn is already running on thread \(threadId)."
        }
    }
}

/// Runs one message from the Mac app's chat window as a native engine turn
/// (`BF-2705`, slice 1), without the retired Node harness.
///
/// It follows the same sequence a satisfied wait follows in
/// `NativeCoordinatorEventWaitQueue`: the execution context prepares the
/// `TurnInput`, the engine switch admits the native runtime, the coordinator
/// runs the turn, and the switch is released when the stream ends.  The
/// coordinator's dispatcher already persists the user prompt and the
/// assistant reply in the native store.
///
/// It never changes a bot's runtime owner: a bot the Node harness still owns
/// is refused with `.runtimeNotNative`, not switched.
public actor NativeDesktopChatService {
    private let database: DatabaseService
    private let executionContext: MacExecutionContext
    private let engineCoordinator: EngineCoordinatorActor
    private let engineSwitch: BotNativeEngineSwitchActor

    public init(
        database: DatabaseService,
        executionContext: MacExecutionContext,
        engineCoordinator: EngineCoordinatorActor,
        engineSwitch: BotNativeEngineSwitchActor
    ) {
        self.database = database
        self.executionContext = executionContext
        self.engineCoordinator = engineCoordinator
        self.engineSwitch = engineSwitch
    }

    func updateProfile(botId: String, patch: BotProfilePatch) async throws {
        // Imported bots can have readable profiles and histories even when their
        // engine has no native driver.  A registered bot keeps its runtime fence.
        guard await executionContext.registeredProfile(forBotId: botId) != nil else {
            try await database.updateDesktopBotProfile(id: botId, patch: patch)
            return
        }
        let work = try await beginNativeWork(botId: botId)
        do {
            try await database.updateDesktopBotProfile(id: botId, patch: patch)
        } catch {
            await engineSwitch.endTurn(botId: botId, turnId: work)
            throw error
        }
        await engineSwitch.endTurn(botId: botId, turnId: work)
    }

    func createThread(botId: String) async throws -> BotTask {
        guard await executionContext.registeredProfile(forBotId: botId) != nil else {
            throw NativeDesktopChatError.botNotRegistered(botId: botId)
        }
        let threadId = "thread-\(UUID().uuidString.lowercased())"
        let now = Date().timeIntervalSince1970
        let thread = ThreadRecord(id: threadId, title: "New Thread", botId: botId, createdAt: now, updatedAt: now)
        let operationId = try await beginNativeWork(botId: botId)
        do {
            guard try await database.insertThreadForExistingBot(thread) else {
                throw NativeDesktopChatError.botNotRegistered(botId: botId)
            }
        } catch {
            await engineSwitch.endTurn(botId: botId, turnId: operationId)
            throw error
        }
        await engineSwitch.endTurn(botId: botId, turnId: operationId)
        return NativeDesktopFleetSource.task(from: thread)
    }

    /// Makes a room in the native store: several bots sharing one
    /// conversation, with the thread the room's turns run in.
    ///
    /// Only bots the native runtime has a profile for can join, because a
    /// member is who answers the room.
    func createRoom(
        name: String?,
        memberIds: [String],
        bulletin: String? = nil,
        defaultResponder: GroupResponder? = nil
    ) async throws -> Room {
        var members: [String] = []
        for memberId in memberIds where await executionContext.registeredProfile(forBotId: memberId) != nil {
            if !members.contains(memberId) { members.append(memberId) }
        }
        guard !members.isEmpty else { throw NativeDesktopChatError.roomWithoutMembers }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let roomId = "room-\(UUID().uuidString.lowercased())"
        let threadId = "thread-\(UUID().uuidString.lowercased())"
        let now = Date().timeIntervalSince1970
        let responder = defaultResponder.flatMap { candidate -> GroupResponder? in
            guard let botId = candidate.botId, members.contains(botId) else { return nil }
            return candidate
        } ?? GroupResponder(kind: "agent", botId: members[0])
        let room = Room(
            id: roomId,
            threadId: threadId,
            name: trimmedName.isEmpty ? "Room" : trimmedName,
            memberIds: members,
            defaultResponder: responder,
            bulletin: bulletin?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            unread: false,
            createdAt: now * 1000,
            dm: false
        )
        try await database.upsertThread(ThreadRecord(
            id: threadId, title: room.name, botId: nil, createdAt: now, updatedAt: now
        ))
        let raw = try JSONEncoder().encode(room)
        try await database.upsertRoom(StoredRoomRecord(
            id: roomId, name: room.name, threadId: threadId, createdAt: now,
            rawJSON: String(decoding: raw, as: UTF8.self)
        ))
        return room
    }

    /// The stored room with that id, or nil when there is none.
    func loadRoom(id: String) async throws -> Room? {
        guard let record = try await database.loadRooms().first(where: { $0.id == id }) else { return nil }
        guard let data = record.rawJSON.data(using: .utf8) else { return nil }
        return try JSONDecoder().decode(Room.self, from: data)
    }

    /// Starts a native turn for `text` on the bot's thread and returns its
    /// events.  Throws `NativeDesktopChatError` when a gate refuses the
    /// message before any engine runs.  Cancelling the returned stream
    /// cancels the turn.
    public func send(
        botId: String,
        threadId: String,
        text: String,
        roomId: String? = nil
    ) async throws -> AsyncStream<TurnEvent> {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw NativeDesktopChatError.emptyMessage }
        guard await executionContext.registeredProfile(forBotId: botId) != nil else {
            throw NativeDesktopChatError.botNotRegistered(botId: botId)
        }
        guard let thread = try await database.loadThread(id: threadId) else {
            throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
        }
        if let roomId {
            // A room's thread belongs to the room, and only a member of
            // that room may answer in it.
            guard let room = try await loadRoom(id: roomId),
                  room.threadId == threadId,
                  room.memberIds.contains(botId) else {
                throw NativeDesktopChatError.roomNotOwned(roomId: roomId)
            }
        } else if thread.botId != botId {
            throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
        }

        let input: TurnInput
        switch try await executionContext.resolveDesktopTurn(botId: botId, thread: thread, prompt: prompt) {
        case .held(let reason):
            throw NativeDesktopChatError.held(reason)
        case .ready(let prepared):
            guard prepared.botId == botId, prepared.threadId == threadId else {
                throw NativeDesktopChatError.held(.credentialsUnavailable)
            }
            input = prepared
        }

        let turnId = try await beginNativeWork(botId: botId)

        let upstream: AsyncStream<TurnEvent>
        do {
            upstream = try await engineCoordinator.sendTurn(input: input)
        } catch EngineDriverError.turnAlreadyActive {
            await engineSwitch.endTurn(botId: botId, turnId: turnId)
            throw NativeDesktopChatError.turnAlreadyActive(threadId: threadId)
        } catch {
            await engineSwitch.endTurn(botId: botId, turnId: turnId)
            throw error
        }

        let engineSwitch = self.engineSwitch
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let relay = Task {
                for await event in upstream {
                    continuation.yield(event)
                }
                await engineSwitch.endTurn(botId: botId, turnId: turnId)
                continuation.finish()
            }
            // Cancelling this reader terminates its upstream iterator.  The
            // dispatcher binds that cancellation to this turn's generation.
            // A separate thread-ID cancellation could stop a replacement turn.
            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                relay.cancel()
            }
        }
    }

    private func beginNativeWork(botId: String) async throws -> String {
        let turnId = "desktop_\(UUID().uuidString.lowercased())"
        do {
            try await engineSwitch.beginTurn(botId: botId, callerRuntime: .nativeSwift, turnId: turnId)
        } catch BotEngineSwitchError.runtimeFenced {
            throw NativeDesktopChatError.runtimeNotNative(botId: botId)
        } catch BotEngineSwitchError.transitionInProgress {
            throw NativeDesktopChatError.runtimeSwitchInProgress(botId: botId)
        }
        return turnId
    }
}
