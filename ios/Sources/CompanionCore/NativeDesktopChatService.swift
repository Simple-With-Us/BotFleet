import Foundation

enum NativeDesktopThreadArchiveError: LocalizedError, Equatable, Sendable {
    case unavailable
    case changed
    case working

    var errorDescription: String? {
        switch self {
        case .unavailable: return "This conversation is not available for this bot."
        case .changed: return "This conversation changed.\u{00A0} Try again."
        case .working: return "Finish active or waiting work before archiving this conversation."
        }
    }
}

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
    case threadArchived(threadId: String)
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
        case .botNotRegistered:
            return "This bot is not ready to reply on this Mac yet."
        case .roomWithoutMembers:
            return "Pick at least one bot that can reply on this Mac."
        case .roomNotOwned:
            return "This room is not available on this Mac."
        case .threadNotOwned:
            return "This conversation is not available for this bot."
        case .threadArchived:
            return "Restore this conversation before sending."
        case .held(.waitingForLogin):
            return "This bot needs to be signed in on this Mac before it can reply."
        case .held(.credentialsUnavailable):
            return "This bot is not set up to reply on this Mac yet."
        case .runtimeNotNative:
            return "This bot cannot reply on this Mac yet."
        case .runtimeSwitchInProgress:
            return "This bot is getting ready.\u{00A0} Send the message again in a moment."
        case .turnAlreadyActive:
            return "This conversation is already working on a reply."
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

    func updateProfile(
        botId: String, patch: BotProfilePatch, backupEdit: NativeCodexBackupEdit? = nil
    ) async throws {
        // Imported bots can have readable profiles and histories even when their
        // engine has no native driver.  A registered bot keeps its runtime fence.
        guard await executionContext.registeredProfile(forBotId: botId) != nil else {
            guard patch.modelSelection == nil, backupEdit == nil else {
                throw NativeDesktopBotManagementError.invalidModelSelection
            }
            try await database.updateDesktopBotProfile(id: botId, patch: patch)
            return
        }
        let work = try await beginNativeWork(botId: botId)
        do {
            if let backupEdit {
                guard let current = await executionContext.registeredProfile(forBotId: botId),
                      backupEdit.matches(current), backupEdit.selection == patch.modelSelection else {
                    throw NativeDesktopBotManagementError.invalidModelSelection
                }
            }
            if let selection = patch.modelSelection {
                guard let engine = MacBotProfileDerivation.matrixEngine(forInstanceId: selection.instanceId) else {
                    throw NativeDesktopBotManagementError.invalidModelSelection
                }
                try await executionContext.changeModel(
                    for: botId, engineID: engine.rawValue, to: selection.model
                ) { [database] in
                    try await database.updateDesktopBotProfile(id: botId, patch: patch, backupEdit: backupEdit)
                }
            } else {
                try await database.updateDesktopBotProfile(id: botId, patch: patch)
            }
        } catch {
            await engineSwitch.endTurn(botId: botId, turnId: work)
            throw error
        }
        await engineSwitch.endTurn(botId: botId, turnId: work)
    }

    func setReaction(_ request: NativeDesktopReactionRequest) async throws -> Message {
        try await database.setNativeDesktopReaction(request)
    }

    func createThread(botId: String, afterConversation sourceID: String? = nil) async throws -> BotTask {
        guard let registered = await executionContext.registeredProfile(forBotId: botId),
              registered.id.utf8.elementsEqual(botId.utf8) else {
            throw NativeDesktopChatError.botNotRegistered(botId: botId)
        }
        let threadId = "thread-\(UUID().uuidString.lowercased())"
        let now = Date().timeIntervalSince1970
        let thread = ThreadRecord(id: threadId, title: "New Thread", botId: botId, createdAt: now, updatedAt: now)
        if let sourceID {
            let coordinator = engineCoordinator
            let database = database
            // Use the same exclusive idle window as Archive, across the final store checks.
            do {
                try await engineSwitch.updateDesktopThreadArchive(botId: botId, archiving: true) { owner in
                    guard owner == .nativeSwift else { throw NativeDesktopChatError.runtimeNotNative(botId: botId) }
                    guard await !coordinator.isNativeMacQueueBotBusy(botId: botId) else {
                        throw NativeDesktopBotManagementError.botBusy
                    }
                    try await database.insertAfterIdleConversation(thread, sourceID: sourceID)
                }
            } catch NativeDesktopThreadArchiveError.working {
                throw NativeDesktopBotManagementError.botBusy
            }
            return NativeDesktopFleetSource.task(from: thread)
        }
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

    func setThreadArchived(botId: String, threadId: String, expectedArchivedAt: Double?, archived: Bool) async throws -> BotTask {
        // An imported conversation may be readable even when its engine has
        // no native driver.  Registered bots still obey the runtime fence.
        let context = executionContext
        let database = database
        let coordinator = engineCoordinator
        return try await engineSwitch.updateDesktopThreadArchive(botId: botId, archiving: archived) { owner in
            if owner != .nativeSwift, await context.registeredProfile(forBotId: botId) != nil {
                throw NativeDesktopChatError.runtimeNotNative(botId: botId)
            }
            if archived, await coordinator.isBotActive(botId: botId) {
                throw NativeDesktopThreadArchiveError.working
            }
            try Task.checkCancellation()
            return try await database.setDesktopThreadArchived(
                botId: botId, threadId: threadId, expectedArchivedAt: expectedArchivedAt, archived: archived
            )
        }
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
        try await send(botId: botId, threadId: threadId, text: text, roomId: roomId, origin: .unscoped)
    }

    /// Lets the paired broker supply a validated, durable prompt identity.
    func send(
        botId: String, threadId: String, text: String, roomId: String? = nil, userMessageId: String
    ) async throws -> AsyncStream<TurnEvent> {
        try await send(botId: botId, threadId: threadId, text: text, roomId: roomId,
                       origin: .companion(userMessageId: userMessageId, roomId: roomId))
    }

    func sendFromMacWindow(
        botId: String, threadId: String, text: String, foreground: NativeForegroundChatActivity,
        backup: NativeMacModelBackup? = nil
    ) async throws -> AsyncStream<TurnEvent> {
        try await send(botId: botId, threadId: threadId, text: text, roomId: nil, origin: .macWindow,
                       foreground: foreground, backup: backup)
    }

    func sendFromMacWindow(
        reply request: NativeMacReplyRequest, foreground: NativeForegroundChatActivity
    ) async throws -> AsyncStream<TurnEvent> {
        let authorization = NativeMacQueueAuthorization()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await send(
                botId: request.reply.botID, threadId: request.reply.threadID, text: request.prompt, roomId: nil,
                origin: .macReply(request, authorization: authorization), foreground: foreground
            )
        } onCancel: {
            authorization.invalidate()
        }
    }

    func sendFromMacQueue(
        _ record: NativeMacQueueRecord, authorization: NativeMacQueueAuthorization
    ) async throws -> AsyncStream<TurnEvent> {
        try await send(
            botId: record.entry.botId, threadId: record.entry.threadId, text: record.prompt, roomId: nil,
            origin: .queuedMac(userMessageId: record.entry.id, authorization: authorization)
        )
    }

    private func send(
        botId: String, threadId: String, text: String, roomId: String?, origin: NativeTurnOrigin,
        foreground: NativeForegroundChatActivity? = nil, backup: NativeMacModelBackup? = nil
    ) async throws -> AsyncStream<TurnEvent> {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw NativeDesktopChatError.emptyMessage }
        func refuseSend(_ error: NativeDesktopChatError) async throws -> Never {
            if origin.isQueuedMac || origin.isMacReply { throw error }
            try await refuse(error, on: threadId, botId: botId, roomId: roomId)
        }
        guard let profile = await executionContext.registeredProfile(forBotId: botId) else {
            try await refuseSend(.botNotRegistered(botId: botId))
        }
        guard let thread = try await database.loadThread(id: threadId) else {
            try await refuseSend(.threadNotOwned(threadId: threadId))
        }
        if let roomId {
            // A room's thread belongs to the room, and only a member of
            // that room may answer in it.
            guard let room = try await loadRoom(id: roomId),
                  room.threadId == threadId,
                  room.memberIds.contains(botId) else {
                try await refuseSend(.roomNotOwned(roomId: roomId))
            }
        } else if thread.botId != botId {
            try await refuseSend(.threadNotOwned(threadId: threadId))
        }
        if roomId == nil { try await database.requireWritableDesktopThread(botId: botId, threadId: threadId) }

        var resolvedOrigin = origin
        if origin.isMacWindow || origin.isQueuedMac {
            guard profile.id.utf8.elementsEqual(botId.utf8), thread.id.utf8.elementsEqual(threadId.utf8),
                  thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
                throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
            }
            if origin.isMacWindow {
                let storedMain = await storedMainThreadMatches(threadId, botId: botId)
                if !profile.threadId.utf8.elementsEqual(threadId.utf8) || !storedMain {
                    guard !origin.isMacReply else { throw NativeDesktopChatError.threadNotOwned(threadId: threadId) }
                    resolvedOrigin = .unscoped
                }
            }
        }

        let input: TurnInput
        switch try await executionContext.resolveDesktopTurn(botId: botId, thread: thread, prompt: prompt) {
        case .held(let reason):
            try await refuseSend(.held(reason))
        case .ready(let prepared):
            guard prepared.botId.utf8.elementsEqual(botId.utf8), prepared.threadId.utf8.elementsEqual(threadId.utf8) else {
                try await refuseSend(.held(.credentialsUnavailable))
            }
            if let backup {
                let split = ChatAttachments.split(prompt)
                guard case .macWindow = resolvedOrigin, roomId == nil, foreground != nil,
                      profile.engineId == "codex", prepared.resumeSessionId == nil,
                      split.images.isEmpty, split.files.isEmpty, backup.matches(prepared)
                else { throw NativeDesktopBotManagementError.invalidModelSelection }
                try await database.requireCurrentBackup(backup)
                input = prepared.choosingMacBackup(backup)
            } else {
                input = prepared
            }
        }

        let turnId: String
        do {
            turnId = try await beginNativeWork(botId: botId)
        } catch let error as NativeDesktopChatError {
            try await refuseSend(error)
        }

        let upstream: AsyncStream<TurnEvent>
        do {
            if roomId == nil { try await database.requireWritableDesktopThread(botId: botId, threadId: threadId) }
            if let backup { try await database.requireCurrentBackup(backup) }
            upstream = try await engineCoordinator.sendTurn(input: input, origin: resolvedOrigin, foreground: foreground)
        } catch EngineDriverError.turnAlreadyActive {
            await engineSwitch.endTurn(botId: botId, turnId: turnId)
            let error = NativeDesktopChatError.turnAlreadyActive(threadId: threadId)
            if origin.isMacWindow { throw error }
            try await refuseSend(error)
        } catch {
            await engineSwitch.endTurn(botId: botId, turnId: turnId)
            if origin.isQueuedMac || origin.isMacReply { throw error }
            // A refused receipt cannot add a notice to a conversation that changed owners.
            if case .threadNotOwned? = error as? NativeDesktopChatError { throw error }
            if case .threadArchived? = error as? NativeDesktopChatError { throw error }
            if case .protocolError(code: "duplicate_user_message_id", message: _)? = error as? EngineDriverError {
                throw error
            }
            let (code, detail) = Self.failureParts(error)
            let text = NativeTurnFailureCopy.sentence(code: code, detail: detail)
            if !text.isEmpty {
                await recordExplanation(text, on: threadId, botId: botId, roomId: roomId)
            }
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

    private func storedMainThreadMatches(_ threadId: String, botId: String) async -> Bool {
        guard let record = try? await database.loadBot(id: botId), record.id.utf8.elementsEqual(botId.utf8),
              let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              bot.id.utf8.elementsEqual(botId.utf8) else { return false }
        return bot.threadId.utf8.elementsEqual(threadId.utf8)
            && (record.threadId?.utf8.elementsEqual(threadId.utf8) ?? true)
    }

    /// Stores the plain explanation, then throws.  The window reads the
    /// thread after a refused send and shows the line in the conversation.
    /// A thread this bot does not own is left untouched.
    private func refuse(
        _ error: NativeDesktopChatError,
        on threadId: String,
        botId: String,
        roomId: String?
    ) async throws -> Never {
        switch error {
        case .emptyMessage:
            break
        default:
            if let text = error.errorDescription {
                await recordExplanation(text, on: threadId, botId: botId, roomId: roomId)
            }
        }
        throw error
    }

    /// Writes the sentence only into a conversation this bot may answer:
    /// its own thread, or a room thread it belongs to.
    private func recordExplanation(_ text: String, on threadId: String, botId: String, roomId: String?) async {
        guard let thread = try? await database.loadThread(id: threadId) else { return }
        if let roomId {
            guard let room = try? await loadRoom(id: roomId),
                  room.threadId == threadId,
                  room.memberIds.contains(botId) else { return }
        } else if thread.botId != botId {
            return
        }
        let existing = (try? await database.loadMessages(forThread: threadId)) ?? []
        let createdAt = max(Date().timeIntervalSince1970, (existing.map(\.createdAt).max() ?? 0) + 0.001)
        NSLog("%@", text)
        try? await database.insertMessage(
            MessageRecord(
                id: "notice-\(UUID().uuidString)",
                threadId: threadId,
                role: "assistant",
                kind: "text",
                content: text,
                createdAt: createdAt
            )
        )
    }

    private static func failureParts(_ error: Error) -> (code: String, detail: String) {
        guard let driver = error as? EngineDriverError else {
            return ("engine_error", "")
        }
        switch driver {
        case .spawnFailed(let message):
            return ("spawn_error", message)
        case .stdinWriteFailed(let message):
            return ("spawn_error", message)
        case .noEnginesConfigured:
            return ("no_engines", "")
        case .turnAlreadyActive:
            return ("turn_already_active", "")
        case .cancelled:
            return ("cancelled", "")
        case .protocolError(let code, let message):
            return (code, message)
        case .stallTimedOut:
            return ("stall_timeout", "")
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
