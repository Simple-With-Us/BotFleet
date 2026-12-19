import Foundation

/// The Mac app's one native runtime, shared by the chat window and the
/// companion listener (`BF-2705`, slice 2b).
///
/// The store and runtime open on the first `open()`, from whichever of the
/// two asks first, and every later call returns the same graph: one database
/// connection, one engine coordinator and one engine switch.  A chat turn and
/// a phone's wait follow-up are then admitted by the same rules and counted by
/// the same quit-time drain.  The stored bots are registered once, when the
/// runtime opens.  A build that throws opens nothing, and the next call tries
/// again.
///
/// An optional `prepare` step runs on the opened store before that
/// registration (`BF-2710`): the Mac app passes the first-launch import of its
/// legacy Node stores, so imported bots register in the same pass.
public final class NativeMacRuntimeHost: @unchecked Sendable {
    /// The opened graph.
    public struct Opened: Sendable {
        public let database: DatabaseService
        public let runtime: NativeMacCompanionRuntime
        /// The one registration of the stored bots, started when the
        /// runtime opened.  Await its value to know which bots have a
        /// native profile and driver.
        public let registration: Task<MacBotRegistrationReport, Never>
        public let macSendQueue: NativeMacSendQueue
        private let companionChat: NativeCompanionChat

        fileprivate init(
            database: DatabaseService, runtime: NativeMacCompanionRuntime,
            registration: Task<MacBotRegistrationReport, Never>, companionChat: NativeCompanionChat,
            macSendQueue: NativeMacSendQueue
        ) {
            self.database = database
            self.runtime = runtime
            self.registration = registration
            self.companionChat = companionChat
            self.macSendQueue = macSendQueue
        }

        /// Attaches paired chat to this host's existing server without changing its configuration.
        public func attachPairedChat(to server: NativeCompanionServer) async -> Bool {
            await server.bindPairedChat(companionChat, for: database)
        }
    }

    /// Opens the store and builds the runtime over it.  Runs at most once
    /// successfully.
    public typealias Build = @Sendable () throws -> (database: DatabaseService, runtime: NativeMacCompanionRuntime)

    /// Runs once on the opened store, before the stored bots register.
    public typealias Prepare = @Sendable (DatabaseService) async -> Void

    private let lock = NSLock()
    private var opened: Opened?
    private let build: Build
    private let prepare: Prepare?

    public init(prepare: Prepare? = nil, build: @escaping Build) {
        self.prepare = prepare
        self.build = build
    }

    /// The shared graph, opening it on the first call.
    public func open() throws -> Opened {
        lock.lock()
        defer { lock.unlock() }
        if let opened { return opened }
        let built = try build()
        let runtime = built.runtime
        let database = built.database
        let prepare = self.prepare
        let registration = Task {
            await prepare?(database)
            return await runtime.registerStoredBots()
        }
        let chat = NativeDesktopChat(database: database, runtime: runtime, registration: { await registration.value })
        let coordinator = runtime.runtime.engineCoordinator
        let queue = NativeMacSendQueue(
            database: database,
            waitForIdle: { await coordinator.waitForNativeMacQueueIdle(botId: $0) },
            stopDispatch: { await coordinator.cancelTurn(threadId: $0, userMessageId: $1) },
            dispatch: { try await chat.sendQueued($0, authorization: $1) }
        )
        let value = Opened(
            database: database, runtime: runtime, registration: registration,
            companionChat: chat.makeCompanionChat(), macSendQueue: queue
        )
        opened = value
        return value
    }

    /// The opened graph, or nil while nothing has opened it.  An empty host
    /// honestly reads as nothing to drain.
    public var current: Opened? {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }
}

/// A registered bot the chat window could not move onto the native runtime,
/// and why.  It stays fenced: a message to it is refused as
/// `.runtimeNotNative`, never answered by a guess.
public struct NativeDesktopCutoverSkip: Equatable, Sendable {
    public let botId: String
    public let reason: String

    public init(botId: String, reason: String) {
        self.botId = botId
        self.reason = reason
    }
}

/// What opening the chat window on the native engine found.
public struct NativeDesktopChatStart: Sendable {
    /// The fleet the window hydrates from, and the stored bots left out.
    public let snapshot: NativeDesktopFleetSnapshot
    /// Which stored bots registered a native profile and driver.
    public let registration: MacBotRegistrationReport
    /// Bots the native runtime now answers.
    public let nativeBots: [String]
    /// A registered bot that stayed fenced on the Node runtime, with the reason.
    public let cutoverSkipped: [NativeDesktopCutoverSkip]
}

/// Errors raised when creating a native bot for a standalone desktop install
/// without the Node harness (`BF-2689`).
public enum NativeDesktopCreateBotError: LocalizedError, Equatable, Sendable {
    case unsupportedEngine(String)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .unsupportedEngine(let engineId):
            return "Engine '\(engineId)' has no native driver on this Mac yet."
        case .encodingFailed:
            return "The new bot record could not be encoded."
        }
    }
}

public enum NativeDesktopBotManagementError: LocalizedError, Equatable, Sendable {
    case unsupportedProfileFields, invalidName, profileTooLong, invalidModelSelection, botBusy

    public var errorDescription: String? {
        switch self {
        case .unsupportedProfileFields: return "This Mac can edit the bot’s name, title, description, notifications, model, and built-in avatar."
        case .invalidName: return "Enter a bot name of up to 100 characters."
        case .profileTooLong: return "Keep the title within 200 characters and the description within 4,000 characters."
        case .invalidModelSelection: return "Choose a model for the bot’s current engine."
        case .botBusy: return "The bot is busy.\u{00A0} Try again when it finishes."
        }
    }
}

/// The Mac app's chat window on the native engine (`BF-2705`, slice 2b), for
/// a Mac whose Node harness is no longer installed.
///
/// `start()` moves every registered bot onto the native runtime and reads
/// the fleet from the native store.  `send` runs one message as a native turn
/// and returns the frames the window folds into `CompanionState`, the same
/// fold the harness's event stream feeds.
///
/// Moving a bot onto the native runtime lifts the fence that keeps two
/// runtimes from answering one bot.  That is only right when the Node harness
/// cannot answer it, so the caller starts this only when the harness's
/// LaunchAgent is not installed, never beside a running harness.  Bots are
/// moved with their main thread only: the history is already in the native
/// store, and the switch's parity check confirms the thread is there.
public struct NativeDesktopChat: Sendable {
    private let database: DatabaseService
    private let runtime: NativeMacCompanionRuntime
    private let registration: @Sendable () async -> MacBotRegistrationReport
    private let service: NativeDesktopChatService
    private let source: NativeDesktopFleetSource

    public init(opened: NativeMacRuntimeHost.Opened) {
        let task = opened.registration
        self.init(database: opened.database, runtime: opened.runtime, registration: { await task.value })
    }

    init(
        database: DatabaseService,
        runtime: NativeMacCompanionRuntime,
        registration: @escaping @Sendable () async -> MacBotRegistrationReport
    ) {
        self.database = database
        self.runtime = runtime
        self.registration = registration
        self.service = runtime.makeDesktopChatService()
        self.source = NativeDesktopFleetSource(database: database, includeMainTask: true)
    }

    /// One stored conversation's newest messages, in the window's shape, for
    /// the Mac window's list of a bot's other conversations (BF-2727).  The
    /// same read the fleet snapshot gives each bot's active conversation.
    public func recentTranscript(threadId: String) async throws -> (messages: [Message], hasMore: Bool) {
        try await source.recentTranscript(threadId: threadId)
    }

    /// One page immediately before a stored message in the same thread.
    public func olderTranscript(threadId: String, before messageId: String) async throws -> ThreadPage {
        try await source.olderTranscript(threadId: threadId, before: messageId)
    }

    /// Search only the specified native conversation.
    public func search(_ query: String, inThread threadId: String, limit: Int = 40) async throws -> [SearchHit] {
        try await source.search(query, inThread: threadId, limit: limit)
    }

    /// Read a bounded window around an exact stored message, oldest first.
    public func transcript(threadId: String, around messageId: String, limit: Int = 50) async throws -> ThreadPage {
        try await source.transcript(threadId: threadId, around: messageId, limit: limit)
    }

    /// Waits for the stored bots to register, moves each registered bot onto
    /// the native runtime, then reads the fleet.  A bot that cannot move is
    /// named in `cutoverSkipped` and costs no other bot its move.  Throws only
    /// when the store's bot table cannot be read at all.
    public func start() async throws -> NativeDesktopChatStart {
        let report = await registration()
        var nativeBots: [String] = []
        var skipped: [NativeDesktopCutoverSkip] = []
        for botId in report.registered {
            if let reason = await establishNativeOwner(botId: botId) {
                skipped.append(reason)
            } else {
                nativeBots.append(botId)
            }
        }
        let snapshot = try await source.snapshot()
        return NativeDesktopChatStart(
            snapshot: snapshot,
            registration: report,
            nativeBots: nativeBots,
            cutoverSkipped: skipped
        )
    }

    private func establishNativeOwner(botId: String) async -> NativeDesktopCutoverSkip? {
        let engineSwitch = runtime.runtime.engineSwitch
        if await engineSwitch.owner(for: botId) == .nativeSwift { return nil }
        guard let profile = await runtime.macExecutionContext.registeredProfile(forBotId: botId) else {
            return NativeDesktopCutoverSkip(botId: botId, reason: "no native profile is registered for it")
        }
        do {
            guard let thread = try await database.loadThread(id: profile.threadId),
                  thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
                return NativeDesktopCutoverSkip(botId: botId, reason: "its thread is not in the native store")
            }
            try await engineSwitch.switchToNativeSwift(
                botId: botId,
                historySnapshot: BotHistoryImportSnapshot(botId: botId, threads: [thread], messagesByThread: [:]),
                requiresStoredBot: true
            )
            return nil
        } catch {
            return NativeDesktopCutoverSkip(botId: botId, reason: String(describing: error))
        }
    }

    func makeCompanionChat() -> NativeCompanionChat {
        #if os(macOS)
        let rooms: NativeCompanionChat.RoomTurns? = .init(
            send: { room, text, messageId in
                try await sendCompanionRoom(room: room, text: text, messageId: messageId)
            },
            stop: { roomId, threadId, messageId in
                await runtime.desktopRoomService.stopCompanion(
                    roomId: roomId, threadId: threadId, userMessageId: messageId
                )
            }
        )
        #else
        let rooms: NativeCompanionChat.RoomTurns? = nil
        #endif
        let broker = NativeCompanionChat(database: database, roomTurns: rooms, foreground: runtime.foregroundChat, stop: { threadId, messageId in
            await runtime.runtime.engineCoordinator.cancelTurn(threadId: threadId, userMessageId: messageId)
        }, send: { botId, threadId, text, messageId in
            _ = await registration()
            guard await establishNativeOwner(botId: botId) == nil else {
                throw NativeDesktopChatError.runtimeNotNative(botId: botId)
            }
            let events = try await service.send(
                botId: botId, threadId: threadId, text: text, userMessageId: messageId
            )
            return windowFrames(from: events, threadId: threadId)
        })
        runtime.foregroundChat.bindApprovalBroker(broker)
        return broker
    }

    #if os(macOS)
    private func sendCompanionRoom(
        room: Room, text: String, messageId: String
    ) async throws -> AsyncStream<Frame> {
        _ = await registration()
        guard try await database.loadNativeRoom(id: room.id)?.hasSameNativeAudience(as: room) == true else {
            throw NativeCompanionChat.Failure.missingConversation
        }
        var members: [Bot] = []
        for id in room.memberIds {
            if let record = try await database.loadBot(id: id),
               let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
               bot.id.utf8.elementsEqual(id.utf8) {
                members.append(bot)
            }
        }
        // Prepare only the speakers selected by the Room's normal routing policy.
        let responders = NativeRoomRouting.responders(to: text, members: members, policy: room.defaultResponder)
        var hasNativeResponder = false
        for bot in responders {
            if await establishNativeOwner(botId: bot.id) == nil {
                hasNativeResponder = true
            }
        }
        guard hasNativeResponder else { throw NativeCompanionChat.Failure.unavailable }
        return try await runtime.desktopRoomService.send(
            roomId: room.id, threadId: room.threadId, text: text, userMessageId: messageId, expectedRoom: room
        ).frames
    }
    #endif

    /// Archive affects the roster only.  Never interrupt active work to archive a bot.
    public func organizeBot(_ bot: Bot, patch: BotOrganizePatch) async throws {
        guard patch.hidden == true else {
            _ = try await database.changeNativeBotOrganization(bot, patch: patch)
            return
        }
        let context = runtime.macExecutionContext
        let coordinator = runtime.runtime.engineCoordinator
        let database = database
        try await runtime.runtime.engineSwitch.updateDesktopThreadArchive(botId: bot.id, archiving: true) { owner in
            if owner != .nativeSwift, await context.registeredProfile(forBotId: bot.id) != nil {
                throw NativeDesktopChatError.runtimeNotNative(botId: bot.id)
            }
            guard await !coordinator.isBotActive(botId: bot.id) else {
                throw NativeDesktopThreadArchiveError.working
            }
            try Task.checkCancellation()
            _ = try await database.changeNativeBotOrganization(bot, patch: patch)
        }
    }

    public func checkNativeRecordingEdit(
        _ edit: MacRecordingEdit, legacyImport: NativeLegacyStoreImport
    ) async throws {
        try await database.checkNativeRecordingEdit(edit, legacyImport: legacyImport)
    }

    /// A legacy import can replace message metadata until its marker is
    /// durable. Keep an editor draft available through that interval.
    public func saveNativeRecordingReview(
        _ edit: MacRecordingEdit, correction: String, comment: String, legacyImport: NativeLegacyStoreImport
    ) async throws -> RecordingReview {
        try await database.saveNativeRecordingReview(
            edit, correction: correction, comment: comment, legacyImport: legacyImport
        )
    }

    /// Set a reaction on an existing local message without starting a turn.
    public func setReaction(_ request: NativeDesktopReactionRequest) async throws -> Message {
        try await service.setReaction(request)
    }

    public func canEditModel(botId: String, instanceID: String) async -> Bool {
        guard MacModelSettings.canEditNativeModel(instanceID: instanceID),
              let engine = MacBotProfileDerivation.matrixEngine(forInstanceId: instanceID) else { return false }
        _ = await registration()
        guard let profile = await runtime.macExecutionContext.registeredProfile(forBotId: botId) else { return false }
        return profile.id.utf8.elementsEqual(botId.utf8) && profile.engineId.utf8.elementsEqual(engine.rawValue.utf8)
    }

    /// Model edits wait for startup registration before updating the active profile.
    public func updateProfile(
        botId: String, patch: BotProfilePatch, backupEdit: NativeCodexBackupEdit? = nil
    ) async throws -> Bot {
        if patch.modelSelection != nil || backupEdit != nil { _ = await registration() }
        try await service.updateProfile(botId: botId, patch: patch, backupEdit: backupEdit)
        guard var bot = try await source.snapshot().fleet.bots.first(where: { $0.id == botId }) else {
            throw DatabaseError.notFound
        }
        // The window already owns the live transcript and may be receiving deltas.
        // An ordinary profile frame returns the reconciled tasks without replacing
        // messages or clearing a turn which is still streaming.
        bot.messages = nil
        return bot
    }

    public func deleteBot(id: String) async throws {
        // The startup task may still be installing a profile from an earlier roster.
        _ = await registration()
        let context = runtime.macExecutionContext
        let coordinator = runtime.runtime.engineCoordinator
        let waits = runtime.runtime.waitRegistry
        try await runtime.runtime.engineSwitch.deleteDesktopBot(botId: id) { owner in
            if owner != .nativeSwift, await context.registeredProfile(forBotId: id) != nil {
                throw NativeDesktopChatError.runtimeNotNative(botId: id)
            }
            guard await !coordinator.isBotActive(botId: id) else { throw NativeDesktopBotManagementError.botBusy }
            try await database.deleteDesktopBot(id: id)
            await waits.forgetDeletedBot(id)
            await context.unregister(botId: id)
            await coordinator.setFallbackChain(forBot: id, engineIds: [])
        }
    }

    /// Creates a conversation in the native store without changing the bot's main thread.
    public func createThread(botId: String) async throws -> BotTask {
        try await service.createThread(botId: botId)
    }

    /// Check the same stored source as the final transaction, even before its transcript loads.
    public func hasNewConversationHistory(botId: String, threadId: String) async throws -> Bool {
        try await requireWritableThread(botId: botId, threadId: threadId)
        return try await !database.loadMessages(forThread: threadId, limit: 1).isEmpty
    }

    /// A typed /new starts only from the caller’s idle conversation.
    public func createThread(botId: String, afterConversation sourceThreadId: String) async throws -> BotTask {
        try await service.createThread(botId: botId, afterConversation: sourceThreadId)
    }

    /// Updates the locally owned conversation without activating it.
    public func setThreadArchived(botId: String, threadId: String, expectedArchivedAt: Double?, archived: Bool) async throws -> BotTask {
        _ = await registration()
        return try await service.setThreadArchived(
            botId: botId, threadId: threadId, expectedArchivedAt: expectedArchivedAt, archived: archived
        )
    }

    /// Runs `text` on the bot's thread as a native turn and returns the
    /// window's frames: the live reply as it streams, then the stored
    /// transcript, then the turn's end.  Throws `NativeDesktopChatError` when
    /// a gate refuses the message before any engine runs.  Cancelling the
    /// returned stream cancels the turn; the window then clears its own live
    /// bubble with `CompanionState.clearStream`.
    public func send(
        botId: String,
        threadId: String,
        text: String,
        roomId: String? = nil
    ) async throws -> AsyncStream<Frame> {
        let events = try await service.send(botId: botId, threadId: threadId, text: text, roomId: roomId)
        return windowFrames(from: events, threadId: threadId)
    }

    /// Makes an admitted main-bot turn visible to this Mac's paired clients.
    public func sendFromMacWindow(botId: String, threadId: String, text: String) async throws -> AsyncStream<Frame> {
        let events = try await service.sendFromMacWindow(
            botId: botId, threadId: threadId, text: text, foreground: runtime.foregroundChat
        )
        return windowFrames(from: events, threadId: threadId)
    }

    public func isBusy(botId: String) async -> Bool {
        await runtime.runtime.engineCoordinator.isNativeMacQueueBotBusy(botId: botId)
    }

    fileprivate func sendQueued(
        _ record: NativeMacQueueRecord, authorization: NativeMacQueueAuthorization
    ) async throws -> AsyncStream<Frame> {
        let events = try await service.sendFromMacQueue(record, authorization: authorization)
        return windowFrames(from: events, threadId: record.entry.threadId)
    }

    private func windowFrames(
        from events: AsyncStream<TurnEvent>, threadId: String, includeInitialTranscript: Bool = false
    ) -> AsyncStream<Frame> {
        let source = self.source
        return NativeDesktopChatFrames.frames(
            from: events,
            threadId: threadId,
            includeInitialTranscript: includeInitialTranscript,
            settled: { await source.settledFrames(threadId: threadId) }
        )
    }

    #if os(macOS)
    /// Runs a direct local Mac conversation that can answer transient Codex presets.
    public func send(
        botId: String, threadId: String, text: String, presetQuestions: NativeMacPresetQuestions
    ) async throws -> AsyncStream<Frame> {
        guard !threadId.utf8.contains(0), !botId.utf8.contains(0),
              let thread = try await database.loadThread(id: threadId),
              thread.id.utf8.elementsEqual(threadId.utf8),
              thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
            throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
        }
        let scope = NativeCodexPresetScope(questions: presetQuestions, threadId: threadId, botId: botId)
        let events = try await NativeCodexPresetScope.$current.withValue(scope) {
            try await service.send(botId: botId, threadId: threadId, text: text)
        }
        return windowFrames(from: events, threadId: threadId, includeInitialTranscript: true)
    }

    /// Runs a Mac-window turn that stays visible to paired clients and can
    /// answer transient Codex presets, combining the preset scope with the
    /// foreground activity the paired clients mirror.
    public func sendFromMacWindow(
        botId: String, threadId: String, text: String, presetQuestions: NativeMacPresetQuestions,
        backup: NativeMacModelBackup? = nil
    ) async throws -> AsyncStream<Frame> {
        guard !threadId.utf8.contains(0), !botId.utf8.contains(0),
              let thread = try await database.loadThread(id: threadId),
              thread.id.utf8.elementsEqual(threadId.utf8),
              thread.botId?.utf8.elementsEqual(botId.utf8) == true else {
            throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
        }
        let scope = NativeCodexPresetScope(questions: presetQuestions, threadId: threadId, botId: botId)
        let events = try await NativeCodexPresetScope.$current.withValue(scope) {
            try await service.sendFromMacWindow(
                botId: botId, threadId: threadId, text: text, foreground: runtime.foregroundChat, backup: backup
            )
        }
        return windowFrames(from: events, threadId: threadId, includeInitialTranscript: true)
    }

    public func hasStoredNativeMacReply(_ request: NativeMacReplyRequest) async throws -> Bool {
        try await database.hasStoredNativeMacReply(request)
    }

    /// Keep a reply in the foreground Mac conversation throughout admission,
    /// including the preset and paired approval lifetime for this generation.
    public func sendFromMacWindow(
        reply request: NativeMacReplyRequest, presetQuestions: NativeMacPresetQuestions
    ) async throws -> AsyncStream<Frame> {
        let threadId = request.reply.threadID
        guard request.reply.roomID == nil else { throw NativeDesktopChatError.threadNotOwned(threadId: threadId) }
        let scope = NativeCodexPresetScope(questions: presetQuestions, threadId: threadId, botId: request.reply.botID)
        let events: AsyncStream<TurnEvent>
        do {
            events = try await NativeCodexPresetScope.$current.withValue(scope) {
                try await service.sendFromMacWindow(reply: request, foreground: runtime.foregroundChat)
            }
        } catch EngineDriverError.protocolError(code: "invalid_user_message_id", message: _) {
            throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
        } catch EngineDriverError.protocolError(code: "duplicate_user_message_id", message: _) {
            // A second caller may reach the insert after the first one finished.
            // Acknowledge only the same durable receipt and never run it again.
            guard try await hasStoredNativeMacReply(request) else {
                throw NativeDesktopChatError.threadNotOwned(threadId: threadId)
            }
            await presetQuestions.close()
            return AsyncStream { $0.finish() }
        }
        return windowFrames(from: events, threadId: threadId, includeInitialTranscript: true)
    }

    /// Creates a room on the Mac's shared native runtime.
    public func createRoom(_ request: MacNewRoomForm.Submission) async throws -> Room {
        try await runtime.desktopRoomService.createRoom(request)
    }

    /// Starts a room round and streams its messages, speakers and activity.
    public func send(roomId: String, threadId: String, text: String) async throws -> NativeDesktopRoomTurn {
        try await runtime.desktopRoomService.send(roomId: roomId, threadId: threadId, text: text)
    }

    public func availableRoomMembers(_ bots: [Bot]) async -> [Bot] {
        await runtime.desktopRoomService.availableMembers(bots)
    }

    public func changeRoomMembers(
        _ room: Room, members: [Bot], responder: GroupResponder, bulletin: String
    ) async throws -> Room {
        try await runtime.desktopRoomService.changeMembers(
            room, members: members, responder: responder, bulletin: bulletin
        )
    }

    /// A matching retry acknowledges the existing row without starting a second round.
    public func sendFromMacWindow(
        roomReply request: NativeMacReplyRequest, expectedRoom room: Room
    ) async throws -> NativeDesktopRoomTurn? {
        guard let audience = request.reply.roomAudience, NativeMessageReply.audience(of: room) == audience else {
            throw NativeDesktopChatError.threadNotOwned(threadId: request.reply.threadID)
        }
        try Task.checkCancellation()
        if try await hasStoredNativeMacReply(request) { return nil }
        do {
            return try await runtime.desktopRoomService.sendFromMacWindow(
                roomReply: request, expectedRoom: room, foreground: runtime.foregroundChat
            )
        } catch NativeRoomOrganizationError.membershipChanged, NativeDesktopRoomError.wrongThread {
            throw NativeDesktopChatError.threadNotOwned(threadId: request.reply.threadID)
        } catch EngineDriverError.protocolError(code: "duplicate_user_message_id", message: _) {
            guard try await hasStoredNativeMacReply(request) else {
                throw NativeDesktopChatError.threadNotOwned(threadId: request.reply.threadID)
            }
            return nil
        }
    }

    /// Makes this typed Room round visible to the paired iPhone.
    public func sendFromMacWindow(
        roomId: String, threadId: String, text: String, expectedRoom: Room? = nil
    ) async throws -> NativeDesktopRoomTurn {
        try await runtime.desktopRoomService.sendFromMacWindow(
            roomId: roomId, threadId: threadId, text: text, foreground: runtime.foregroundChat, expectedRoom: expectedRoom
        )
    }
    #endif

    /// The thread's newest stored messages as frames, for showing the
    /// person's own message as soon as the turn has stored it.
    public func settledFrames(threadId: String) async -> [Frame] {
        await source.settledFrames(threadId: threadId)
    }

    public func requireWritableThread(botId: String, threadId: String) async throws {
        try await database.requireWritableDesktopThread(botId: botId, threadId: threadId)
    }

    /// A window edits only the displayed Room.  All connected windows and
    /// paired clients receive the authoritative settings after commit.
    public func changeRoomOrganization(_ room: Room, change: NativeRoomOrganizationChange) async throws {
        try await database.changeNativeRoomOrganization(room, change: change)
    }

    public func setRoomMessagePin(roomId: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?) async throws {
        try await database.setNativeRoomMessagePin(
            roomId: roomId, threadId: threadId, pinnedMessageId: pinnedMessageId, expectedPinnedMessageId: expectedPinnedMessageId
        )
    }

    public func setBotMessagePin(
        botId: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?
    ) async throws {
        try await database.setNativeBotMessagePin(
            botId: botId, threadId: threadId, pinnedMessageId: pinnedMessageId, expectedPinnedMessageId: expectedPinnedMessageId
        )
    }

    public func botMessagePinCandidates(botId: String, threadId: String, messageIds: [String]) async throws -> Set<Data> {
        try await database.nativeBotMessagePinCandidates(botId: botId, threadId: threadId, messageIds: messageIds)
    }

    public func supportsBotMessagePins(botId: String, threadId: String) async throws -> Bool {
        guard let bot = try await source.botSummary(id: botId),
              bot.id.utf8.elementsEqual(botId.utf8), bot.threadId.utf8.elementsEqual(threadId.utf8) else { return false }
        return bot.supportsScopedMessagePins == true
    }

    public func botMessagePinContext(
        botId: String, threadId: String, messageId: String, limit: Int
    ) async throws -> ThreadPage {
        try await database.requireNativeBotMessagePin(botId: botId, threadId: threadId, messageId: messageId)
        let page = try await transcript(threadId: threadId, around: messageId, limit: limit)
        try await database.requireNativeBotMessagePin(botId: botId, threadId: threadId, messageId: messageId)
        return page
    }

    /// Reads an inert attachment of the exact saved message in this host.
    public func messageAttachment(
        threadId: String, messageId: String, filename: String,
        progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> (data: Data, mime: String)? {
        try await database.messageAttachment(
            threadId: threadId, messageId: messageId, filename: filename, progress: progress
        )
    }

    /// Read only a text document from this exact saved prompt. The database
    /// and file store check ownership and identity again after the read.
    public func messageDocument(
        _ document: DocumentFeedbackAttachment, threadId: String, messageId: String, prompt: String
    ) async throws -> String {
        guard document.isReferenced(in: prompt),
              let stored = try await database.messageAttachment(
                  threadId: threadId, messageId: messageId, filename: document.name, documentPrompt: prompt
              ), document.acceptsContentType(stored.mime) else { throw ConversationAttachmentError.unavailable }
        return try DocumentFeedbackAttachment.decodeText(stored.data)
    }

    /// A locally submitted room can store the user row before teardown
    /// interrupts its reply. The generated attachment paths make the prompt
    /// an exact receipt for that draft.
    public func hasStoredAttachmentPrompt(_ prompt: String, threadId: String) async throws -> Bool {
        var page = try await database.loadRecentMessages(forThread: threadId)
        while true {
            if page.messages.contains(where: {
                $0.role == "user" && $0.threadId.utf8.elementsEqual(threadId.utf8) && $0.content.utf8.elementsEqual(prompt.utf8)
            }) { return true }
            guard page.hasMore, let oldest = page.messages.first else { return false }
            page = try await database.loadOlderMessages(forThread: threadId, before: oldest.id)
        }
    }

    /// Makes a room in the native store, so File > New Room... works on a
    /// Mac that runs the app's own engine.
    public func createRoom(
        name: String?,
        memberIds: [String],
        bulletin: String? = nil,
        defaultResponder: GroupResponder? = nil
    ) async throws -> Room {
        try await service.createRoom(
            name: name, memberIds: memberIds, bulletin: bulletin, defaultResponder: defaultResponder
        )
    }

    /// Creates a new bot directly in the native store, registers its native
    /// execution profile/driver, and moves it onto `.nativeSwift` (`BF-2689`),
    /// so a fresh standalone Mac install with no Node harness can create its
    /// first bot and send a turn immediately without `CompanionClient`.
    public func createBot(
        name: String? = nil,
        engineInstanceId: String = "claude",
        model: String = ""
    ) async throws -> Bot {
        try await createBot(name: name, engineInstanceId: engineInstanceId, model: model, driver: nil)
    }

    func createBot(
        name: String? = nil,
        engineInstanceId: String = "claude",
        model: String = "",
        driver: (any EngineDriver)?
    ) async throws -> Bot {
        let normalizedInstanceId = engineInstanceId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let engine = MacBotProfileDerivation.matrixEngine(forInstanceId: normalizedInstanceId),
              NativeEngineDriverFactory.supports(engine) else {
            throw NativeDesktopCreateBotError.unsupportedEngine(engineInstanceId)
        }
        let existingBots = try await database.loadBots()
        let resolvedName = Self.resolveBotName(requested: name, existing: existingBots)
        guard resolvedName.utf16.count <= 100, !resolvedName.contains("\0") else {
            throw NativeDesktopBotManagementError.invalidName
        }
        let palette = ["#4f46e5", "#0ea5e9", "#10b981", "#f59e0b", "#ef4444", "#8b5cf6"]
        let resolvedColor = palette[existingBots.count % palette.count]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty
            ? EngineMatrixRegistry.descriptor(for: engine).defaultModel
            : trimmedModel

        let botId = "bot-\(UUID().uuidString.lowercased())"
        let threadId = "thread-\(UUID().uuidString.lowercased())"
        let nowSeconds = Date().timeIntervalSince1970
        let bot = Bot(
            id: botId,
            threadId: threadId,
            name: resolvedName,
            title: "",
            description: "",
            notifications: true,
            color: resolvedColor,
            avatarUrl: nil,
            avatarCrop: nil,
            unread: false,
            modelSelection: ModelSelection(instanceId: normalizedInstanceId, model: resolvedModel),
            activeModelSelection: nil,
            maxToolRounds: nil,
            createdAt: nowSeconds * 1000,
            busy: false,
            pinned: false,
            hidden: false,
            off: false,
            chiefOfStaff: nil,
            approvePeerComms: nil,
            section: nil,
            autoApprove: nil,
            autoReview: nil,
            bypassPermissions: nil,
            bypassLocalComputer: nil,
            alwaysAllow: nil,
            composio: nil,
            computers: nil,
            cloudBackend: nil,
            effectiveCloudBackend: nil,
            autoStartVps: nil,
            cwd: nil,
            extraCwds: nil,
            userNotes: nil,
            speakReplies: nil,
            speechDevices: nil,
            voice: nil,
            voices: nil,
            mascotExpression: nil,
            tasks: nil,
            roomUsageByInstance: nil,
            messages: [],
            activeLeafId: nil,
            hasMore: false,
            pinnedMessageId: nil
        )
        let rawData = try JSONEncoder().encode(bot)
        guard let rawJSON = String(data: rawData, encoding: .utf8) else {
            throw NativeDesktopCreateBotError.encodingFailed
        }
        let botRecord = StoredBotRecord(
            id: botId,
            name: resolvedName,
            threadId: threadId,
            createdAt: nowSeconds,
            snoozedUntil: nil,
            rawJSON: rawJSON
        )
        let threadRecord = ThreadRecord(
            id: threadId,
            title: resolvedName,
            botId: botId,
            createdAt: nowSeconds,
            updatedAt: nowSeconds
        )

        let derivedProfile = MacBotProfileDerivation.derive(from: botRecord)?.profile
            ?? MacBotExecutionProfile(id: botId, threadId: threadId, engineId: engine.rawValue, modelId: resolvedModel)
        // Register the profile and driver before persisting rows so a runtime or
        // driver failure never leaves an unregistered bot stranded in SQLite.
        if let driver {
            let profile = MacBotExecutionProfile(
                id: derivedProfile.id,
                threadId: derivedProfile.threadId,
                engineId: driver.engineId,
                modelId: derivedProfile.modelId
            )
            try await runtime.registerBot(profile, driver: driver)
        } else {
            try await runtime.registerBot(derivedProfile, matrixEngine: engine)
        }

        do {
            try await database.upsertThread(threadRecord)
            try await database.upsertBot(botRecord)
            await runtime.macExecutionContext.invalidateCredentialsCache()
            try await runtime.runtime.engineSwitch.switchToNativeSwift(
                botId: botId,
                historySnapshot: BotHistoryImportSnapshot(botId: botId, threads: [threadRecord], messagesByThread: [:]),
                requiresStoredBot: true
            )
        } catch {
            try? await database.deleteBot(id: botId)
            try? await database.deleteThread(id: threadId)
            await runtime.macExecutionContext.unregister(botId: botId)
            throw error
        }
        return bot
    }

    private static func resolveBotName(requested: String?, existing: [StoredBotRecord]) -> String {
        let trimmed = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        let taken = Set(existing.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var index = 1
        while taken.contains("bot \(index)") {
            index += 1
        }
        return "Bot \(index)"
    }
}
